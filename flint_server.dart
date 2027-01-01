// Standalone OpenAI-compatible Flint server on the PrivateLM bridge
// (libplm_bridge.so). Runs single-node OR as a self-recovering decentralized
// llama.cpp-RPC cluster member. Any node down -> keep running + self-recover;
// re-initialize + re-register only currently-reachable workers and retry.
//
//   LD_LIBRARY_PATH=<libdir> dart run flint_server.dart
//
// Run with --help for CLI flags. Set FLINT_MODEL or --model.
// Environment:
//   FLINT_MODEL, FLINT_MODEL_ID, FLINT_BRIDGE
//   FLINT_HOST (default 127.0.0.1; 0.0.0.0 for LAN), FLINT_PORT (8081)
//   FLINT_N_THREADS (9; 0=auto), FLINT_N_CTX (8192), FLINT_N_GPU_LAYERS (0; <=0 => -1 when GPU present)
//   FLINT_CLUSTER=ip:port,ip:port   (llama.cpp RPC workers, port 50052)
//   FLINT_CLUSTER_WEIGHTS=w1,w2     (per-worker tensor split weights)
//   FLINT_LOCAL_WEIGHT=1.0          (local share multiplier; bridge-patched)
//   FLINT_REQUIRE_CLUSTER=1         ("works only decentralized": require >=1 reachable worker)
//   FLINT_GENERATION_SECONDS (120), FLINT_RELOAD_SECONDS (30; retry after a failed load)
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'lib/services/think_filter.dart';
import 'tool/flint_cli.dart';

typedef NativeProgress = NativeFunction<Void Function(Float)>;
typedef GenStartC = Int32 Function(
    Pointer<Pointer<Utf8>>,
    Pointer<Pointer<Utf8>>,
    Int32,
    Double,
    Double,
    Int32,
    Double,
    Double,
    Int32,
    Int32);
typedef GenStartD = int Function(Pointer<Pointer<Utf8>>, Pointer<Pointer<Utf8>>,
    int, double, double, int, double, double, int, int);
typedef GenTakeC = Int32 Function(Pointer<Utf8>, Int32);
typedef GenTakeD = int Function(Pointer<Utf8>, int);

String s(Pointer<Utf8> p) => p.toDartString();

class Bridge {
  final DynamicLibrary dylib;
  final int Function(
          Pointer<Utf8>, Pointer<Utf8>, int, int, int, Pointer<NativeProgress>)
      loadStart;
  final int Function() loadState;
  final Pointer<Utf8> Function() loadError;
  final int Function() contextSize;
  final GenStartD genStart;
  final int Function() genState;
  final GenTakeD genTake;
  final int Function() genTokens;
  final Pointer<Utf8> Function() genError;
  final void Function(int) setQuiet;
  final void Function(Pointer<Pointer<Utf8>>, Pointer<Float>, int, double)
      setCluster;
  final void Function() plmStop;
  final void Function() plmFree;
  final int Function() tokensUsed;
  final int Function() bridgeVersion;

  Bridge(this.dylib)
      : loadStart = dylib.lookupFunction<
            Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Int32, Int32, Int32,
                Pointer<NativeProgress>),
            int Function(Pointer<Utf8>, Pointer<Utf8>, int, int, int,
                Pointer<NativeProgress>)>('plm_load_start'),
        loadState = dylib
            .lookupFunction<Int32 Function(), int Function()>('plm_load_state'),
        loadError = dylib.lookupFunction<Pointer<Utf8> Function(),
            Pointer<Utf8> Function()>('plm_load_error'),
        contextSize = dylib.lookupFunction<Int32 Function(), int Function()>(
            'plm_context_size'),
        genStart = dylib
            .lookupFunction<GenStartC, GenStartD>('plm_generate_chat_start'),
        genState = dylib.lookupFunction<Int32 Function(), int Function()>(
            'plm_generate_state'),
        genTake = dylib.lookupFunction<GenTakeC, GenTakeD>('plm_generate_take'),
        genTokens = dylib.lookupFunction<Int32 Function(), int Function()>(
            'plm_generate_tokens'),
        genError = dylib.lookupFunction<Pointer<Utf8> Function(),
            Pointer<Utf8> Function()>('plm_generate_error'),
        setQuiet =
            dylib.lookupFunction<Void Function(Int32), void Function(int)>(
                'plm_set_quiet'),
        setCluster = dylib.lookupFunction<
            Void Function(Pointer<Pointer<Utf8>>, Pointer<Float>, Int32, Float),
            void Function(Pointer<Pointer<Utf8>>, Pointer<Float>, int,
                double)>('plm_set_cluster'),
        plmStop =
            dylib.lookupFunction<Void Function(), void Function()>('plm_stop'),
        plmFree =
            dylib.lookupFunction<Void Function(), void Function()>('plm_free'),
        tokensUsed = dylib.lookupFunction<Int32 Function(), int Function()>(
            'plm_tokens_used'),
        bridgeVersion = dylib
            .lookupFunction<Int32 Function(), int Function()>('plm_version');
}

// ── configuration ──────────────────────────────────────────────────────────
late final FlintConfig config;
final generationLimit = _seconds('FLINT_GENERATION_SECONDS', 120);
final reloadInterval = _seconds('FLINT_RELOAD_SECONDS', 30);

/// How long a stopped generation may take to really end: the engine checks
/// for a stop between batches.
const _stopGrace = Duration(seconds: 30);
bool generating = false;
late final Bridge bridge;
bool loaded = false;
bool recovering = false;
List<String> activeWorkers = []; // currently-reachable workers
int recoveries = 0;
final _generationQueue = _GenerationQueue(maxPending: 32);

Duration _seconds(String key, int fallback) {
  final value = int.tryParse(Platform.environment[key] ?? '$fallback');
  if (value == null || value < 1) {
    throw FormatException('$key must be a positive number of seconds');
  }
  return Duration(seconds: value);
}

// ── cluster helpers ────────────────────────────────────────────────────────
Future<bool> reachable(String endpoint,
    {Duration timeout = const Duration(milliseconds: 400)}) async {
  final hp = endpoint.split(':');
  final h = hp[0];
  final p = hp.length > 1 ? (int.tryParse(hp[1]) ?? 50052) : 50052;
  try {
    final sock = await Socket.connect(h, p, timeout: timeout);
    await sock.close();
    return true;
  } catch (_) {
    return false;
  }
}

/// Re-register ONLY currently-reachable workers. Returns active list.
Future<List<String>> applyCluster() async {
  final reachableWorkers = <String>[];
  final weights = <double>[];
  for (var i = 0; i < config.clusterEndpoints.length; i++) {
    if (await reachable(config.clusterEndpoints[i])) {
      reachableWorkers.add(config.clusterEndpoints[i]);
      weights.add(
          i < config.clusterWeights.length ? config.clusterWeights[i] : 1.0);
    }
  }
  final n = reachableWorkers.length;
  Pointer<Pointer<Utf8>> epPtr = nullptr;
  Pointer<Float> wPtr = nullptr;
  final native = <Pointer<Utf8>>[];
  if (n > 0) {
    epPtr = calloc<Pointer<Utf8>>(n);
    wPtr = calloc<Float>(n);
    for (var i = 0; i < n; i++) {
      final p = reachableWorkers[i].toNativeUtf8();
      native.add(p);
      epPtr[i] = p;
      wPtr[i] = weights[i];
    }
  }
  bridge.setCluster(epPtr, wPtr, n, config.localWeight);
  for (final p in native) {
    calloc.free(p);
  }
  if (epPtr != nullptr) calloc.free(epPtr);
  if (wPtr != nullptr) calloc.free(wPtr);
  activeWorkers = reachableWorkers;
  return reachableWorkers;
}

Future<bool> loadModel() async {
  final ok = await applyCluster();
  if (config.requireCluster &&
      config.clusterEndpoints.isNotEmpty &&
      ok.isEmpty) {
    // "works only decentralized": no reachable worker -> don't claim loaded
    loaded = false;
    return false;
  }
  final pathPtr = config.modelPath.toNativeUtf8();
  final rc = bridge.loadStart(pathPtr, nullptr, config.nCtx, config.nThreads,
      config.nGpuLayers, nullptr);
  calloc.free(pathPtr);
  if (rc != 0) {
    loaded = false;
    return false;
  }
  final sw = Stopwatch()..start();
  var st = bridge.loadState();
  while (st == 1 && sw.elapsed.inSeconds < 240) {
    await Future.delayed(const Duration(milliseconds: 100));
    st = bridge.loadState();
  }
  loaded = st == 2;
  if (!loaded) {
    stderr.writeln(
        '[flint-server] load failed state=$st: ${s(bridge.loadError())}');
  }
  return loaded;
}

/// THE RECOVER FUNCTION. Stop + free + re-init + re-register reachable
/// workers + reload model. Safe to call anytime; idempotent.
Future<bool> recover() async {
  if (recovering) return loaded;
  recovering = true;
  recoveries++;
  try {
    bridge.plmStop();
    bridge.plmFree();
    loaded = false;
    return await loadModel();
  } catch (e) {
    stderr.writeln('[flint-server] recover error: $e');
    loaded = false;
    return false;
  } finally {
    recovering = false;
  }
}

/// Keeps trying while no model is loaded (a worker or disk was missing). No
/// request would do it: the router sends none to a node that is not ready.
Future<void> reloadIfNeeded() async {
  if (loaded || recovering || generating || bridge.genState() == 1) return;
  final state = bridge.loadState();
  if (state == 1) return; // a slow load is still running; don't restart it
  if (state == 2) {
    loaded = true;
    return;
  }
  await recover();
}

// ── generation ──────────────────────────────────────────────────────────────
class GenResult {
  final bool ok;
  final String text;
  final int promptTokens;
  final int completionTokens;
  final String error;
  final bool timedOut;
  GenResult(
      this.ok, this.text, this.promptTokens, this.completionTokens, this.error,
      {this.timedOut = false});
}

Future<GenResult> generate(List<Map<String, String>> msgs, int maxTokens,
    {double temperature = 0.7,
    double topP = 0.95,
    int topK = 40,
    double minP = 0.05,
    double repeatPenalty = 1.1}) async {
  if (!loaded) return GenResult(false, '', 0, 0, 'no model loaded');
  final n = msgs.length;
  final rolesPtr = calloc<Pointer<Utf8>>(n);
  final contentsPtr = calloc<Pointer<Utf8>>(n);
  final native = <Pointer<Utf8>>[];
  for (var i = 0; i < n; i++) {
    final r = (msgs[i]['role'] ?? 'user').toNativeUtf8();
    final c = (msgs[i]['content'] ?? '').toNativeUtf8();
    native.add(r);
    native.add(c);
    rolesPtr[i] = r;
    contentsPtr[i] = c;
  }
  final rc = bridge.genStart(rolesPtr, contentsPtr, n, temperature, topP, topK,
      minP, repeatPenalty, 64, maxTokens);
  for (final p in native) {
    calloc.free(p);
  }
  calloc.free(rolesPtr);
  calloc.free(contentsPtr);
  if (rc != 0) {
    return GenResult(false, '', 0, 0, s(bridge.genError()));
  }
  final out = calloc<Uint8>(8192);
  // One character can be split across tokens, so decode only the whole answer.
  final pieces = BytesBuilder();
  // Never spin forever if the native generation stalls.
  final sw = Stopwatch()..start();
  Duration? stoppedAt;
  while (true) {
    // Only -1 means finished and drained. The state can change after an empty
    // take, when the last piece has just arrived.
    final len = bridge.genTake(out.cast<Utf8>(), 8192);
    if (len < 0) break;
    if (stoppedAt == null && sw.elapsed > generationLimit) {
      bridge.plmStop();
      stoppedAt = sw.elapsed;
    }
    if (len > 0) {
      pieces.add(out.asTypedList(len));
      continue;
    }
    // Stopping is asynchronous: wait, so the next request finds a free engine.
    if (stoppedAt != null && sw.elapsed - stoppedAt > _stopGrace) break;
    await Future.delayed(const Duration(milliseconds: 10));
  }
  calloc.free(out);
  final text =
      ThinkFilter.split(utf8.decode(pieces.takeBytes(), allowMalformed: true))
          .answer;
  final genTokens = bridge.genTokens();
  final st = bridge.genState();
  final err = s(bridge.genError());
  final used = bridge.tokensUsed();
  final prompt = used - genTokens;
  if (stoppedAt != null) {
    return GenResult(false, text, 0, genTokens,
        'timed out after ${generationLimit.inSeconds} s',
        timedOut: true);
  }
  if (st == 3) {
    return GenResult(false, text, 0, genTokens, err);
  }
  return GenResult(true, text, prompt < 0 ? 0 : prompt, genTokens, '');
}

/// generate + on failure: recover() once + retry. Self-healing.
Future<GenResult> generateWithRecovery(
    List<Map<String, String>> msgs, int maxTokens,
    {double temperature = 0.7,
    double topP = 0.95,
    int topK = 40,
    double minP = 0.05,
    double repeatPenalty = 1.1}) async {
  var r = await generate(msgs, maxTokens,
      temperature: temperature,
      topP: topP,
      topK: topK,
      minP: minP,
      repeatPenalty: repeatPenalty);
  // Reloading can't make a prompt fit that is too long, or a slow answer fast.
  if (!r.ok && !r.timedOut && !r.error.contains('context full')) {
    stderr
        .writeln('[flint-server] generation failed (${r.error}); recovering…');
    final ok = await recover();
    if (ok) {
      r = await generate(msgs, maxTokens,
          temperature: temperature,
          topP: topP,
          topK: topK,
          minP: minP,
          repeatPenalty: repeatPenalty);
    }
  }
  return r;
}

// ── HTTP ────────────────────────────────────────────────────────────────────
Future<void> main(List<String> arguments) async {
  try {
    config = FlintConfig.parse(arguments, Platform.environment);
    if (config.command == 'help') {
      stdout.writeln(usage);
      return;
    }
    if (config.command == 'status') {
      if (!await config.status()) exitCode = 1;
      return;
    }
    config.checkModel();
    stdout.writeln(
        '[flint-server] limits: answer ${generationLimit.inSeconds} s, '
        'reload every ${reloadInterval.inSeconds} s');
    await _start();
  } on FormatException catch (error) {
    stderr.writeln('flint-server: ${error.message}. See --help');
    exitCode = 64;
  } catch (error) {
    stderr.writeln('flint-server: $error');
    exitCode = 1;
  }
}

Future<void> _start() async {
  bridge = Bridge(DynamicLibrary.open(config.bridgePath));
  bridge.setQuiet(1);
  stdout.writeln('[flint-server] bridge version: ${bridge.bridgeVersion()}');
  if (config.command == 'check') {
    stdout.writeln('Configuration, GGUF header and bridge symbols OK');
    return;
  }
  stdout.writeln('[flint-server] model=${config.modelPath}');
  stdout.writeln(
      '[flint-server] cluster=${config.clusterEndpoints.isEmpty ? "off" : config.clusterEndpoints} '
      'requireCluster=${config.requireCluster} localWeight=${config.localWeight}');
  await recover(); // initial load (+cluster), through same recover path

  Timer.periodic(reloadInterval, (_) => unawaited(reloadIfNeeded()));
  final server = await HttpServer.bind(config.host, config.port);
  stdout.writeln(
      '[flint-server] listening on ${Uri(scheme: 'http', host: config.host, port: config.port, path: '/v1')} '
      'loaded=$loaded workers=$activeWorkers');
  await for (final req in server) {
    unawaited(_handle(req).catchError((Object error) {
      // A client may close while a response is still being flushed.
      stderr.writeln('[flint-server] request closed: ${error.runtimeType}');
    }));
  }
}

Future<void> _handle(HttpRequest req) async {
  final path = req.uri.path;
  try {
    final credentials = req.headers[HttpHeaders.authorizationHeader];
    final authorized = config.apiKey.isEmpty ||
        (credentials?.length == 1 &&
            credentials!.single == 'Bearer ${config.apiKey}');
    if (!authorized) {
      if (path == '/health') {
        await _json(req, 200,
            {'status': loaded ? 'ok' : 'recovering', 'loaded': loaded});
      } else {
        req.response.headers.set(HttpHeaders.wwwAuthenticateHeader, 'Bearer');
        await _json(req, 401, {'error': 'Unauthorized'});
      }
      return;
    }
    if (path == '/health') {
      await _json(req, 200, {
        'status': loaded ? 'ok' : 'recovering',
        'model': config.modelId,
        'loaded': loaded,
        'cluster': config.clusterEndpoints,
        'active_workers': activeWorkers,
        'require_cluster': config.requireCluster,
        'recoveries': recoveries,
      });
      return;
    }
    if (path == '/v1/cluster') {
      await _json(req, 200, {
        'cluster': config.clusterEndpoints,
        'active_workers': activeWorkers,
        'require_cluster': config.requireCluster,
        'local_weight': config.localWeight,
        'weights': config.clusterWeights,
        'loaded': loaded,
        'recoveries': recoveries,
        'n_ctx': bridge.contextSize(),
      });
      return;
    }
    // explicit recover trigger (recover function over HTTP)
    if ((path == '/v1/recover' || path == '/recover') && req.method == 'POST') {
      if (generating || recovering || bridge.genState() == 1) {
        await _json(req, 503, {'error': 'busy'});
        return;
      }
      final ok = await recover();
      await _json(req, ok ? 200 : 503, {
        'recovered': ok,
        'loaded': loaded,
        'active_workers': activeWorkers,
        'recoveries': recoveries
      });
      return;
    }
    if (path == '/v1/models') {
      await _json(req, 200, {
        'object': 'list',
        'data': [
          {
            'id': config.modelId,
            'object': 'model',
            'owned_by': 'flint',
            'created': 0,
            'context_window': config.nCtx,
            'max_completion_tokens': 2048,
          }
        ],
      });
      return;
    }
    if (path == '/v1/chat/completions' && req.method == 'POST') {
      const limit = 8 * 1024 * 1024;
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in req.timeout(const Duration(seconds: 30))) {
        if (bytes.length + chunk.length > limit) {
          req.response.persistentConnection = false;
          await _json(req, 413, {'error': 'Request too large'});
          return;
        }
        bytes.add(chunk);
      }
      final body =
          jsonDecode(utf8.decode(bytes.takeBytes())) as Map<String, dynamic>;
      final rawMsgs = (body['messages'] as List? ?? []);
      final msgs = rawMsgs
          .map((m) => {
                'role': '${(m as Map)['role'] ?? 'user'}',
                'content': _textContent(m['content']),
              })
          .toList();
      final maxTokens =
          ((body['max_completion_tokens'] ?? body['max_tokens']) as int?) ??
              512;
      final stream = (body['stream'] as bool?) ?? false;
      final temperature = ((body['temperature'] as num?)?.toDouble()) ?? 0.7;
      final topP = ((body['top_p'] as num?)?.toDouble()) ?? 0.95;
      final topK = (body['top_k'] as int?) ?? 40;

      if (msgs.isEmpty) {
        await _json(req, 400, {'error': 'messages must not be empty'});
        return;
      }
      // Recovery mutates the bridge and cannot overlap a live inference. Text
      // requests, however, are serialized through a bounded queue so OpenCode
      // agent calls don't fail merely because another answer is still running.
      if (recovering) {
        await _json(req, 503, {'error': 'busy: another generation is running'});
        return;
      }

      if (maxTokens < 1 ||
          maxTokens > 2048 ||
          temperature < 0 ||
          temperature > 2 ||
          topP < 0 ||
          topP > 1 ||
          topK < 0 ||
          topK > 2147483647) {
        await _json(req, 400, {'error': 'Invalid generation parameters'});
        return;
      }
      final GenResult r;
      try {
        r = await _generationQueue.run(() async {
          if (recovering || bridge.genState() == 1) {
            // A manual recovery or legacy caller owns the native bridge.
            throw const _GenerationUnavailable();
          }
          generating = true;
          try {
            return await generateWithRecovery(msgs, maxTokens,
                temperature: temperature, topP: topP, topK: topK);
          } finally {
            generating = false;
          }
        });
      } on _GenerationQueueFull {
        await _json(req, 429, {'error': 'Inference queue full'});
        return;
      } on _GenerationUnavailable {
        await _json(req, 503, {'error': 'Engine is recovering'});
        return;
      }

      if (r.timedOut) {
        await _json(req, 504, {'error': 'generation ${r.error}'});
        return;
      }
      if (!r.ok) {
        await _json(req, 503, {'error': 'generation failed: ${r.error}'});
        return;
      }

      // Some small reasoning GGUFs emit an empty/incomplete <think> block.
      // OpenCode treats a reasoning-only completion as an empty assistant turn
      // and fails the whole session after its continuation limit. Remove the
      // wrapper when it leaks into content and return a visible diagnostic if
      // nothing remains, so the session stays usable and the model issue is
      // clear to the user.
      final visibleText = _assistantVisibleText(r.text);
      final assistantText = visibleText.isEmpty
          ? 'This model returned no visible answer. Please retry or choose another model.'
          : visibleText;

      final usage = {
        'prompt_tokens': r.promptTokens,
        'completion_tokens': r.completionTokens,
        'total_tokens': r.promptTokens + r.completionTokens,
      };
      if (stream) {
        req.response.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        req.response.write('data: ${jsonEncode({
              'id': 'chatcmpl-flint',
              'object': 'chat.completion.chunk',
              'model': config.modelId,
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': assistantText},
                  'finish_reason': null
                }
              ],
            })}\n\n');
        req.response.write('data: ${jsonEncode({
              'id': 'chatcmpl-flint',
              'object': 'chat.completion.chunk',
              'model': config.modelId,
              'choices': [
                {'index': 0, 'delta': {}, 'finish_reason': 'stop'}
              ],
              'usage': usage,
            })}\n\n');
        req.response.write('data: [DONE]\n\n');
        await req.response.close();
      } else {
        await _json(req, 200, {
          'id': 'chatcmpl-flint',
          'object': 'chat.completion',
          'model': config.modelId,
          'choices': [
            {
              'index': 0,
              'message': {'role': 'assistant', 'content': assistantText},
              'finish_reason': 'stop',
            }
          ],
          'usage': usage,
        });
      }
      return;
    }
    await _json(req, 404, {'error': 'not found'});
  } on TimeoutException {
    await _json(req, 408, {'error': 'Request timed out'});
  } on _UnsupportedContent catch (e) {
    await _json(req, 400, {'error': 'Unsupported content part: ${e.type}'});
  } on FormatException {
    await _json(req, 400, {'error': 'Invalid JSON'});
  } on TypeError {
    await _json(req, 400, {'error': 'Invalid request fields'});
  } catch (e) {
    stderr.writeln('[flint-server] request failed: ${e.runtimeType}');
    await _json(req, 500, {'error': 'Internal server error'});
  }
}

Future<void> _json(
    HttpRequest req, int status, Map<String, dynamic> body) async {
  req.response.statusCode = status;
  req.response.headers.contentType = ContentType.json;
  req.response.write(jsonEncode(body));
  await req.response.close(); // FIX: await close so response is flushed
}

/// Message content is a string or a list of parts. Only text can be passed on.
String _textContent(Object? content) {
  if (content == null) return '';
  if (content is String) return content;
  return [
    for (final part in content as List)
      if (part is Map && part['type'] == 'text')
        part['text'] as String
      else
        throw _UnsupportedContent('${part is Map ? part['type'] : part}'),
  ].join('\n');
}

class _UnsupportedContent implements Exception {
  const _UnsupportedContent(this.type);
  final String type;
}

const _wrapperTags = 'analysis|answer|assistant';
final _onlyMarkup = RegExp(
    '</?(?:think|message|channel|$_wrapperTags)(?:>|\$)|<\\|[^|\\s]*\\|>',
    caseSensitive: false);
final _leadingWrapper = RegExp('^</?(?:$_wrapperTags)>');
final _trailingClose = RegExp('</(think|$_wrapperTags)>?\$');
final _trailingTokens = RegExp(r'(?:<\|[\w.-]+\|>\s*)+$');
final _controlMarks = RegExp(r'</?think>|<\|[\w.-]+\|>');
final _wrapperMarks = RegExp('</?(?:$_wrapperTags)>');
final _code = RegExp(r'```[\s\S]*?(?:```|$)|`[^`\n]+`');

/// Removes control marks a model leaked into its answer. Code and ordinary
/// tags such as `List<Message>` or `<summary>` belong to the answer.
String _assistantVisibleText(String text) {
  if (text.replaceAll(_onlyMarkup, '').trim().isEmpty) return '';
  var visible = text.trim().replaceFirst(_trailingTokens, '').trim();
  // The opening tag may have been part of the prompt.
  final close = _trailingClose.firstMatch(visible);
  if (close != null && !visible.contains('<${close[1]}')) {
    visible = visible.substring(0, close.start);
  }
  final wrapped =
      _leadingWrapper.hasMatch(visible.replaceAll(_controlMarks, '').trim());
  return visible.splitMapJoin(_code, onNonMatch: (prose) {
    final cleaned = prose.replaceAll(_controlMarks, '');
    return wrapped ? cleaned.replaceAll(_wrapperMarks, '') : cleaned;
  }).trim();
}

/// Serializes calls to the legacy single-generation bridge API. A bounded
/// waiting list absorbs ordinary agent overlap while protecting the process
/// from unbounded request accumulation.
class _GenerationQueue {
  _GenerationQueue({required this.maxPending});

  final int maxPending;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();
  bool _active = false;

  Future<T> run<T>(Future<T> Function() operation) async {
    if (_active) {
      if (_waiters.length >= maxPending) throw const _GenerationQueueFull();
      final turn = Completer<void>();
      _waiters.addLast(turn);
      await turn.future;
    } else {
      _active = true;
    }

    try {
      return await operation();
    } finally {
      if (_waiters.isEmpty) {
        _active = false;
      } else {
        _waiters.removeFirst().complete();
      }
    }
  }
}

class _GenerationQueueFull implements Exception {
  const _GenerationQueueFull();
}

class _GenerationUnavailable implements Exception {
  const _GenerationUnavailable();
}
