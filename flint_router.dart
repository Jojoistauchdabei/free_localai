// Replica router. Configure identical models on all FLINT_NODES.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

final env = Platform.environment;
int positive(String key, int fallback) {
  final value = int.parse(env[key] ?? '$fallback');
  if (value < 1) throw ArgumentError(key);
  return value;
}

final limit = positive('FLINT_QUEUE_SIZE', 32);
final wait = Duration(seconds: positive('FLINT_QUEUE_SECONDS', 120));
// Without streaming nothing arrives until the whole answer is finished.
final answerWait = Duration(seconds: positive('FLINT_ANSWER_SECONDS', 600));
const idle = Duration(seconds: 120);
const maxBytes = 8 * 1024 * 1024;
final nodes = (env['FLINT_NODES'] ?? 'http://127.0.0.1:8081')
    .split(',')
    .map((s) => s.trim().replaceFirst(RegExp(r'/+$'), ''))
    .where((s) => s.isNotEmpty)
    .toSet()
    .map(Node.new)
    .toList();
final pending = <Job>[];
int cursor = 0;
HttpClient client() => HttpClient()
  ..connectionTimeout = const Duration(seconds: 3)
  ..autoUncompress = false;

class Node {
  Node(this.base);
  final String base;
  bool up = false, busy = false, checking = false;
  int failures = 0, successes = 0;

  Future<void> probe() async {
    if (checking || busy) return;
    checking = true;
    final http = client();
    try {
      final status = await readHealth(http).timeout(const Duration(seconds: 3));
      if (!busy) up = status;
    } catch (_) {
      if (!busy) up = false;
    } finally {
      http.close(force: true);
      checking = false;
      dispatch();
    }
  }

  Future<bool> readHealth(HttpClient http) async {
    final request = await http.getUrl(Uri.parse('$base/health'));
    request.followRedirects = false;
    final response = await request.close();
    if (response.statusCode != 200) return false;
    final data = jsonDecode(await utf8.decoder.bind(response).join());
    return data['status'] == 'ok' && data['loaded'] != false;
  }
}

/// The node is alive but could not answer this request.
class UpstreamError implements Exception {}

class Job {
  Job(this.req, this.body);
  final HttpRequest req;
  final Uint8List body;
  final tried = <Node>{};
  Timer? timer;
  HttpClient? active;
  bool done = false;

  void cancel() {
    done = true;
    pending.remove(this);
    timer?.cancel();
    active?.close(force: true);
  }

  void enqueue() {
    if (done) return;
    if (!nodes.any((n) => n.up && !tried.contains(n))) {
      fail(503, 'No ready replica');
      return;
    }
    if (pending.length >= limit) {
      fail(429, 'Inference queue full');
      return;
    }
    pending.add(this);
    timer = Timer(wait, () => fail(503, 'Queue timeout'));
    dispatch();
  }

  void fail(int code, String message) {
    cancel();
    reply(req, code, {'error': message});
  }

  Future<void> run(Node node) async {
    final http = active = client();
    tried.add(node);
    var committed = false;
    var retry = false;
    try {
      final out =
          await http.openUrl(req.method, Uri.parse('${node.base}${req.uri}'));
      out.followRedirects = false;
      out.headers.contentType = req.headers.contentType;
      final auth = req.headers[HttpHeaders.authorizationHeader];
      if (env['FLINT_FORWARD_AUTH'] == '1' && auth != null) {
        out.headers.set(HttpHeaders.authorizationHeader, auth);
      }
      final accept = req.headers['accept'];
      if (accept != null) out.headers.set('accept', accept);
      out.add(body);
      final result = await out.close().timeout(answerWait);
      if (result.statusCode == HttpStatus.gatewayTimeout) {
        throw TimeoutException('The node gave up on the answer');
      }
      if (result.statusCode >= 500) {
        throw UpstreamError();
      }
      final response = req.response;
      response.statusCode = result.statusCode;
      response.headers.contentType =
          result.headers.contentType ?? ContentType.json;
      response.headers.set('x-flint-node', nodes.indexOf(node));
      response.headers.set('x-flint-attempts', tried.length);
      response.bufferOutput = false;
      committed = true;
      await response.addStream(result.timeout(idle));
      await response.close();
      node.successes++;
    } catch (e) {
      if (!done) {
        node.failures++;
        // Only a broken connection means the node is gone. One bad or slow
        // request must not take every replica down.
        if (e is SocketException || e is HttpException) node.up = false;
        if (committed) {
          // A second response could duplicate already delivered tokens.
          try {
            await req.response.close();
          } catch (_) {}
        } else if (e is TimeoutException) {
          // Another node would need just as long.
          fail(504, 'Answer took too long');
        } else {
          retry = req.uri.path == '/v1/chat/completions' || req.method == 'GET';
          if (!retry) fail(502, 'Upstream failed');
        }
      }
    } finally {
      http.close(force: true);
      active = null;
      node.busy = false;
      if (retry) enqueue();
      dispatch();
    }
  }
}

void dispatch() {
  for (final job in pending.toList()) {
    for (var i = 0; i < nodes.length; i++) {
      final index = (cursor + i) % nodes.length;
      final node = nodes[index];
      if (!node.up || node.busy || job.tried.contains(node)) continue;
      cursor = (index + 1) % nodes.length;
      node.busy = true;
      pending.remove(job);
      job.timer?.cancel();
      unawaited(job.run(node));
      break;
    }
  }
}

void reply(HttpRequest req, int status, Object data) {
  req.response.statusCode = status;
  req.response.headers.contentType = ContentType.json;
  req.response.write(jsonEncode(data));
  unawaited(req.response.close().catchError((_) {}));
}

int reading = 0;
Future<void> route(HttpRequest req) async {
  final path = req.uri.path;
  if (path == '/health') {
    final up = nodes.where((n) => n.up).length;
    reply(req, up > 0 ? 200 : 503, {
      'status': up > 0 ? 'ok' : 'no-nodes',
      'nodes_total': nodes.length,
      'nodes_up': up,
      'queued': pending.length,
      'queue_limit': limit,
      'nodes': [
        for (final n in nodes)
          {
            'base': n.base,
            'up': n.up,
            'busy': n.busy,
            'successes': n.successes,
            'failures': n.failures,
          }
      ],
    });
    return;
  }
  if (!path.startsWith('/v1/') || req.uri.hasAuthority) {
    reply(req, 404, {'error': 'Expected /v1/'});
    return;
  }
  if (reading + pending.length >= limit) {
    reply(req, 429, {'error': 'Inference queue full'});
    return;
  }
  reading++;
  final body = BytesBuilder(copy: false);
  try {
    await for (final bytes in req.timeout(const Duration(seconds: 15))) {
      if (body.length + bytes.length > maxBytes) {
        reply(req, 413, {'error': 'Request exceeds 8 MiB'});
        return;
      }
      body.add(bytes);
    }
  } catch (_) {
    reply(req, 400, {'error': 'Incomplete request'});
    return;
  } finally {
    reading--;
  }
  final job = Job(req, body.takeBytes());
  unawaited(req.response.done
      .then<void>((_) => job.cancel(), onError: (Object _) => job.cancel()));
  job.enqueue();
}

Future<void> main() async {
  if (nodes.isEmpty) throw ArgumentError('Empty FLINT_NODES');
  await Future.wait(nodes.map((n) => n.probe()));
  Timer.periodic(const Duration(seconds: 3), (_) {
    for (final n in nodes) {
      unawaited(n.probe());
    }
  });
  final server = await HttpServer.bind(env['FLINT_ROUTER_HOST'] ?? '127.0.0.1',
      positive('FLINT_ROUTER_PORT', 8090));
  stdout.writeln(
      '[router] ${nodes.length} nodes, ${server.address.address}:${server.port}');
  server.listen(route);
}
