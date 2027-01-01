import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/device_info_service.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_android.dart';
import 'package:privatelm/services/inference_linux_engine.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/openai_tools.dart';
import 'package:privatelm/services/tps_optimizer_service.dart';

/// Stands in for libplm_bridge.so: loads for 0.4 s, frees for 0.4 s and
/// answers "hello" in max_tokens tokens.
const _stub = r'''
#include <string.h>
#include <time.h>
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec+t.tv_nsec/1e9;}
static double t0;static int state,loaded,done,tokens;
static char req[65536],mm[4096],rec[256];static int nb,tb,full,stall,wait,msgs;
const char*stub_request(void){return req;} int stub_batch(void){return nb;} int stub_threads_batch(void){return tb;}
int stub_messages(void){return msgs;}
int plm_version(void){return 1;} const char*plm_last_error(void){return "busy";} void plm_set_quiet(int q){}
void plm_set_parallel(int n){} int plm_parallel(void){return loaded?4:0;} int plm_kv_type_from_name(const char*n){return 1;}
void plm_set_mmproj(const char*p){strncpy(mm,p,4095);} int plm_vision_loaded(void){return loaded&&mm[0];}
const char*plm_vision_error(void){return "";} int plm_supports_json_schema(void){return 1;}
int plm_load_start_ex(const char*p,int ctx,int th,int thb,int g,int b,int ub,int fa,int k,int v,int mmap,int ml,void*cb){
 if(loaded||state==1)return -1;t0=now();state=1;nb=b;tb=thb;return 0;}
int plm_load_state(void){if(state==1&&now()-t0>0.4){state=2;loaded=1;}return state;}
float plm_load_progress(void){double p=(now()-t0)/0.4;return p>1?1:p;}
const char*plm_load_error(void){return "";} int plm_is_loaded(void){return loaded;} void plm_stop(void){}
int plm_gen_json_start(const char*r,double a,double b,int c,double d,double e,int f,int mt,int s){strncpy(req,r,65535);done=0;full=0;tokens=mt;return 1;}
int plm_gen_start(void*r,void*c,int n,double t,double tp,int tk,double mp,double rp,int rl,int mt){done=0;tokens=mt;full=strcmp(((char**)c)[n-1],"overflow")==0;
 stall=strcmp(((char**)c)[n-1],"stall")==0;wait=strcmp(((char**)c)[n-1],"wait")==0;msgs=n;return 1;}
int plm_gen_state(int i){return done?(full?3:2):1;} int plm_gen_waiting(int i){return wait;} int plm_gen_progress(int i){return 1;}
int plm_gen_take(int i,char*o,int c){if(wait||(done&&stall))return 0;if(done)return -1;done=1;strcpy(o,"hello");return 5;}
int plm_gen_error(int i,char*o,int c){strcpy(o,"Decode failed: context full");return strlen(o);} void plm_gen_release(int i){}
int plm_gen_tokens(int i){return tokens;} int plm_gen_prompt_tokens(int i){return 7;}
int plm_gen_tool_calls(int i,char*o,int c){const char*s="[{\"broken\":1}]";int n=strlen(s);if(o&&c>n)strcpy(o,s);return n;}
int plm_tokens_used(void){return 9;} int plm_context_size(void){return loaded?4096:0;} void plm_reset_conversation(void){}
/* usleep ends early on the Dart VM's signals. */
void plm_free(void){double t=now();while(now()-t<0.4);state=0;loaded=0;}
''';

class _Store extends HiveService {
  final m = <String, dynamic>{};
  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      (m[key] ?? defaultValue) as T?;
  @override
  Future<void> setSetting(String key, dynamic value) async => m[key] = value;
}

void main() {
  final hasCompiler =
      Platform.isLinux && Process.runSync('which', ['cc']).exitCode == 0;
  late Directory dir;
  late _Store store;
  late InferenceService inference;

  setUpAll(() async {
    if (!hasCompiler) return;
    dir = await Directory.systemTemp.createTemp('plm_stub');
    await File('${dir.path}/stub.c').writeAsString(_stub);
    final built = await Process.run('cc',
        ['-shared', '-fPIC', '-o', '${dir.path}/stub.so', '${dir.path}/stub.c']);
    expect(built.exitCode, 0, reason: '${built.stderr}');
    bridgeLibraryPath = '${dir.path}/stub.so';
  });
  tearDownAll(() async {
    if (hasCompiler) await dir.delete(recursive: true);
  });
  setUp(() {
    store = _Store();
    Get.put<HiveService>(store);
    Get.put(AppLogService());
    inference = Get.put(InferenceService());
  });
  tearDown(() async {
    await inference.unloadModel();
    Get.reset();
  });

  group('desktop bridge', skip: hasCompiler ? null : 'needs cc', () {
    int stubInt(String name) => DynamicLibrary.open(bridgeLibraryPath)
        .lookupFunction<Int32 Function(), int Function()>(name)();
    Map<String, dynamic> stubRequest() => jsonDecode(
        DynamicLibrary.open(bridgeLibraryPath)
            .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
                'stub_request')()
            .toDartString()) as Map<String, dynamic>;

    test('unload during a load ends it, and the next load works', () async {
      final first = inference.loadModel('/x/a.gguf');
      expect(await inference.loadModel('/x/b.gguf'), contains('already'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await inference.unloadModel();
      expect(await first.timeout(const Duration(seconds: 2)),
          contains('cancelled'));
      expect(inference.isLoadingModel.value, isFalse);
      expect(inference.isModelLoaded.value, isFalse);
      await inference.loadModel('/x/b.gguf');
      expect(inference.isModelLoaded.value, isTrue);
      expect(inference.loadedModelName.value, 'b.gguf');
    });

    test('unloading does not block the UI isolate', () async {
      await inference.loadModel('/x/a.gguf');
      var ticks = 0;
      final timer =
          Timer.periodic(const Duration(milliseconds: 20), (_) => ticks++);
      await inference.unloadModel();
      timer.cancel();
      expect(ticks, greaterThan(5));
    });

    test('a CPU load reports progress and reads in small batches', () async {
      final seen = <double>[];
      final sub = inference.modelLoadProgress.listen(seen.add);
      await inference.loadModel('/x/a.gguf');
      await sub.cancel();
      expect(seen.where((p) => p > 0 && p < 1), isNotEmpty);
      expect(stubInt('stub_batch'), 512);
      expect(stubInt('stub_threads_batch'),
          greaterThanOrEqualTo(Platform.numberOfProcessors ~/ 2));
      expect(inference.contextTokensTotal.value, 4096);
      expect(inference.loadedBackend.value, 'cpu');
    });

    test('token counts and truncation reach the caller', () async {
      await inference.loadModel('/x/a.gguf');
      final handle = GenerationHandle();
      expect(
          await inference.generate(prompt: 'x', maxTokens: 16, handle: handle),
          'hello');
      expect((handle.promptTokens, handle.completionTokens, handle.truncated),
          (7, 16, true));

      final turnHandle = GenerationHandle();
      final turn = await inference.generateToolTurn(
          ToolRequest({
            'messages': [
              {'role': 'user', 'content': 'x'}
            ],
            'tools': [
              {
                'type': 'function',
                'function': {
                  'name': 'add',
                  'parameters': {'type': 'object', 'properties': <String, dynamic>{}}
                }
              }
            ],
          }),
          16,
          handle: turnHandle);
      expect(turn.content, 'hello');
      expect(turn.calls, isEmpty, reason: 'cut off calls are not trusted');
      expect(turnHandle.truncated, isTrue);
    });

    test('only API requests may exceed the reply setting', () async {
      store.m[AppConstants.keyMaxTokens] = 100;
      await inference.loadModel('/x/a.gguf');
      Future<int?> ask(String source) async {
        final handle = GenerationHandle();
        await inference.generate(
            prompt: 'x',
            systemPrompt: '',
            source: source,
            maxTokens: 900,
            handle: handle);
        return handle.completionTokens; // the stub uses all it may
      }

      expect(await ask('chat'), 100);
      expect(await ask('server'), 900);
    });

    test('a full context keeps the text written so far', () async {
      await inference.loadModel('/x/a.gguf');
      final handle = GenerationHandle();
      expect(
          await inference.generate(
              prompt: 'overflow', maxTokens: 16, handle: handle),
          'hello');
      expect(handle.truncated, isTrue);
    });

    test('an engine that gets stuck is not reported as a full answer',
        () async {
      final (stall, queue) = (
        InferenceEngine.tokenStallTimeout,
        InferenceEngine.queueStallTimeout
      );
      addTearDown(() {
        InferenceEngine.tokenStallTimeout = stall;
        InferenceEngine.queueStallTimeout = queue;
      });
      InferenceEngine.tokenStallTimeout = const Duration(milliseconds: 500);
      InferenceEngine.queueStallTimeout = const Duration(milliseconds: 500);
      await inference.loadModel('/x/a.gguf');
      final handle = GenerationHandle();
      final cut = await inference
          .generate(prompt: 'stall', handle: handle)
          .timeout(const Duration(seconds: 5));
      expect(cut, startsWith('hello\n\n⚠️'));
      expect(handle.truncated, isTrue);
      final queued = await inference
          .generate(prompt: 'wait')
          .timeout(const Duration(seconds: 5));
      expect(queued, startsWith('ERROR: The model is stuck'));
    });

    test('API clients get their whole history, the chat its last 16', () async {
      await inference.loadModel('/x/a.gguf');
      final history = [
        for (var i = 0; i < 20; i++)
          {'role': i.isEven ? 'user' : 'assistant', 'content': '$i'},
      ];
      Future<int> sent(String source) async {
        await inference.generate(
            prompt: 'x', conversationHistory: history, source: source);
        return stubInt('stub_messages') - 2; // system prompt and question
      }

      expect(await sent('server'), 20);
      expect(await sent('chat'), 16);
    });

    test('images and schemas go to the bridge', () async {
      await inference.loadModel('/x/a.gguf');
      expect(inference.isVisionLoaded.value, isFalse);
      expect(await inference.generate(prompt: 'x', imagePath: '/x/a.png'),
          startsWith('ERROR'));
      await inference.loadModel('/x/a.gguf', mmprojPath: '/x/mm.gguf');
      expect(inference.isVisionLoaded.value, isTrue);
      expect(inference.supportsJsonSchema, isTrue);
      expect(
          await inference.generate(
              prompt: 'look',
              imagePath: '/x/my shot.png',
              jsonSchema: {'type': 'object'}),
          'hello');
      final request = stubRequest();
      expect(request['json_schema'], {'type': 'object'});
      expect(request['local_files'], isTrue);
      final parts = (request['messages'] as List).last['content'] as List;
      expect(parts.first['image_url']['url'], 'file:///x/my%20shot.png');
      expect(parts.last['text'], 'look');
    });

    test('LocalMaxxer never falls back silently', () async {
      final result = await inference.loadModel('/x/a.gguf',
          modelRuntime: 'localmaxxer');
      expect(result, contains('LocalMaxxer'));
      expect(inference.isModelLoaded.value, isFalse);
    });
  });

  test('a LiteRT conversation only goes on with the history it knows', () {
    Map<String, String> turn(String role, String text) =>
        {'role': role, 'content': text};
    final a = turn('user', 'a'), b = turn('user', 'b');
    final reply = turn('assistant', 'r'), other = turn('assistant', 'o');
    bool goesOn(List<Map<String, String>> turns,
            List<Map<String, String>> history) =>
        InferenceEngine.continuesConversation(turns, history);
    expect(goesOn([a], [a, reply]), isTrue);
    expect(goesOn([a, reply, b], [a, reply, b, other]), isTrue);
    // The last or the first answer is generated anew.
    expect(goesOn([a, reply, b], [a, reply]), isFalse);
    expect(goesOn([a], []), isFalse);
    // An earlier message changed.
    expect(goesOn([a, reply, b], [a, other, b, reply]), isFalse);
    expect(goesOn([a, reply, b], [b, reply, b, reply]), isFalse);
    expect(goesOn([a], [a, b]), isFalse);
  });

  test('the optimizer leaves the chosen context alone', () async {
    store.m[AppConstants.keyContextSize] = 8192;
    Get.put(DeviceInfoService()).availableRamGB.value = 40;
    final optimizer = Get.put(TpsOptimizerService());
    await optimizer.init();
    optimizer.optimizeNow();
    expect(optimizer.lastProfile.value, isNotNull);
    expect(store.m[AppConstants.keyContextSize], 8192);
  });

  test('API clients may ask for more than the app setting', () {
    int limit(int? requested, {int prompt = 3000, int context = 32768}) =>
        InferenceService.apiTokenLimit(
            requested: requested,
            setting: 8192,
            contextTokens: context,
            promptBytes: prompt);
    expect(limit(20000), 20000);
    expect(limit(100), 100);
    expect(limit(null), 8192);
    expect(limit(100000), 32768 - 1000 - 64);
    expect(limit(null, context: 4096), 4096 - 1000 - 64);
    expect(limit(null, prompt: 90000, context: 4096), 256);
    expect(limit(50, context: 0), 50);
  });

  test('reading a prompt uses at least half of the logical cores', () {
    expect(TpsOptimizerService.batchThreadsFor(24, 9), 12);
    expect(TpsOptimizerService.batchThreadsFor(8, 6), 6);
  });
}
