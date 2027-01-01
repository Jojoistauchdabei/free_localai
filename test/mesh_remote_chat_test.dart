import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/cluster_service.dart';
import 'package:privatelm/services/generation_handle.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/mesh/mesh_logic.dart';
import 'package:privatelm/services/mesh_service.dart';

class _Store extends HiveService {
  final values = <String, dynamic>{};
  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      (values[key] ?? defaultValue) as T?;
  @override
  Future<void> setSetting(String key, dynamic value) async =>
      values[key] = value;
}

class _Host extends InferenceService {
  final handles = <String, GenerationHandle>{};
  final release = <String, Completer<void>>{};
  int busy = 0;
  @override
  int get pendingRequests => busy;

  @override
  Future<String> generate({
    required String prompt,
    String? systemPrompt,
    List<Map<String, String>>? conversationHistory,
    String source = 'chat',
    String? conversationId,
    String? imagePath,
    String? audioPath,
    int? maxTokens,
    double? temperature,
    List<String> stopSequences = const [],
    void Function(String token)? onToken,
    GenerationHandle? handle,
    Map<String, dynamic>? jsonSchema,
  }) async {
    handles[prompt] = handle!;
    final wait = release[prompt] = Completer<void>();
    onToken?.call('$prompt ');
    await wait.future;
    onToken?.call('ende');
    return '$prompt ende';
  }
}

/// Without the native library, which plain test runs don't have.
class _Cluster extends ClusterService {
  @override
  // ignore: must_call_super
  void onInit() {}
  @override
  Future<void> startWorker() async {}
}

/// Serves on a free port, so a running app on this machine is not disturbed.
class _Mesh extends MeshClusterService {
  _Mesh(this.port);
  final int port;
  @override
  int get controlPort => port;
}

class _RealHttp extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Mesh mesh;
  late _Host host;

  setUp(() async {
    HttpOverrides.global = _RealHttp();
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    Get.put<HiveService>(_Store());
    Get.put(AppLogService());
    host = Get.put<InferenceService>(_Host()) as _Host;
    host.isModelLoaded.value = true;
    host.loadedModelName.value = 'modell.gguf';
    Get.put<ClusterService>(_Cluster());
    mesh = Get.put<MeshClusterService>(_Mesh(port)) as _Mesh;
    await mesh.startControlServer();
    // Let the interface scan of onInit finish before a short test ends.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // The same process plays the other device, reached over real HTTP.
    mesh.nodes.add(MeshNodeInfo(
      id: 'peer',
      name: 'Peer',
      controlEndpoint: '127.0.0.1:$port',
      state: NodeState.online,
      modelLoaded: true,
      modelName: 'modell.gguf',
      sinceMs: 1,
      pairedAtMs: 1,
    ));
  });
  tearDown(() async {
    mesh.onClose();
    Get.reset();
    HttpOverrides.global = null;
  });

  Future<String> ask(String prompt, List<String> tokens,
          [GenerationHandle? handle]) =>
      mesh.generateRemoteTo(
        nodeId: 'peer',
        systemMode: false,
        modelName: 'modell.gguf',
        prompt: prompt,
        onToken: tokens.add,
        handle: handle,
      );

  Future<void> until(bool Function() ok) async {
    for (var i = 0; i < 100 && !ok(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(ok(), isTrue);
  }

  test('a remote model answers two chats at once, token by token', () async {
    final a = <String>[], b = <String>[];
    final first = ask('eins', a);
    final second = ask('zwei', b);
    // Both first tokens arrive while both answers are still being written.
    await until(() => a.isNotEmpty && b.isNotEmpty);
    expect([a.single, b.single], ['eins ', 'zwei ']);
    host.release['zwei']!.complete();
    expect(await second, 'zwei ende');
    host.release['eins']!.complete();
    expect(await first, 'eins ende');
  });

  test('stopping a chat frees the model on the other device', () async {
    final tokens = <String>[];
    final handle = GenerationHandle();
    final other = <String>[];
    final stopped = expectLater(ask('eins', tokens, handle), throwsA(anything));
    final second = ask('zwei', other);
    await until(() => tokens.isNotEmpty && other.isNotEmpty);
    handle.cancel();
    await stopped;
    await until(() => host.handles['eins']!.isCancelled);
    expect(host.handles['zwei']!.isCancelled, isFalse);
    host.release['zwei']!.complete();
    expect(await second, 'zwei ende');
    expect(host.handles, hasLength(2), reason: 'a stopped chat is not retried');
  });

  test('a device that vanished during an answer is noticed', () async {
    final gone = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final open = <Socket>[];
    gone.listen((socket) {
      open.add(socket);
      socket.listen((_) {}, onError: (_) {});
      // The question arrived; from now on nothing answers any more.
      gone.close();
    });
    addTearDown(() {
      for (final socket in open) {
        socket.destroy();
      }
    });
    mesh.hostCheckInterval = const Duration(milliseconds: 100);
    mesh.nodes.assignAll([
      MeshNodeInfo(
        id: 'peer',
        name: 'Peer',
        controlEndpoint: '127.0.0.1:${gone.port}',
        state: NodeState.online,
        modelLoaded: true,
        modelName: 'modell.gguf',
        sinceMs: 1,
        pairedAtMs: 1,
      ),
    ]);
    await expectLater(
        ask('eins', []).timeout(const Duration(seconds: 15)),
        throwsA(isA<Exception>().having(
            (e) => '$e', 'text', contains('stopped answering'))));
  });

  test('a slow answer of a reachable device is waited for', () async {
    mesh.hostCheckInterval = const Duration(milliseconds: 50);
    final answer = ask('eins', []);
    await until(() => host.release.containsKey('eins'));
    await Future<void>.delayed(const Duration(seconds: 1));
    host.release['eins']!.complete();
    expect(await answer, 'eins ende');
  });

  test('a device is remembered under the address that reached us', () async {
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client
        .postUrl(Uri.parse('http://127.0.0.1:${mesh.port}/mesh/announce'));
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode({
      'id': 'laptop',
      'name': 'Laptop',
      'modelLoaded': true,
      'modelName': 'anderes.gguf',
      // A Docker/VPN address this device can't reach.
      'controlEndpoint': '172.17.0.1:50061',
    }));
    final response = await request.close();
    await response.drain<void>();
    expect(response.statusCode, 200);
    final node = mesh.nodes.firstWhere((n) => n.id == 'laptop');
    expect(node.controlEndpoint, '127.0.0.1:50061');
    expect(mesh.hostedModels.map((m) => m.modelName), contains('anderes.gguf'));
  });

  test('chats fall back to a remote model only without a local one', () {
    mesh.clusterEnabled.value = true;
    expect(mesh.chatHost, isNull);
    host.isModelLoaded.value = false;
    expect(mesh.chatHost?.id, 'peer');
    mesh.clusterEnabled.value = false;
    expect(mesh.chatHost, isNull);
  });

  test('chats spread over all hosts of the same model', () async {
    mesh.clusterEnabled.value = true;
    // The same server, seen as a second device.
    mesh.nodes.add(MeshNodeInfo(
      id: 'peer2',
      name: 'Peer 2',
      controlEndpoint: 'localhost:${mesh.port}',
      state: NodeState.online,
      modelLoaded: true,
      modelName: 'modell.gguf',
      sinceMs: 1,
      pairedAtMs: 1,
    ));
    // This device has the model, too, and is free: it answers itself.
    expect(mesh.betterHostFor('modell.gguf'), isNull);
    mesh.peerLoadForTest('peer', chats: 0, slots: 4);
    expect(mesh.betterHostFor('modell.gguf'), isNull,
        reason: 'more slots elsewhere do not matter while idle');
    mesh.peerLoadForTest('peer', chats: 0, slots: 1);
    host.busy = 1;
    expect(mesh.betterHostFor('modell.gguf'), 'peer');
    final first = ask('eins', []);
    expect(mesh.betterHostFor('modell.gguf'), 'peer2');
    final second = ask('zwei', []);
    // Everyone has one chat now, so nobody else is better.
    expect(mesh.betterHostFor('modell.gguf'), isNull);
    host.busy = 0;
    expect(mesh.shouldAnswerLocally('modell.gguf'), isTrue);
    expect(mesh.shouldAnswerLocally('anderes.gguf'), isFalse);

    await until(() => host.release.length == 2);
    expect(host.release.keys, {'eins', 'zwei'});
    for (final r in host.release.values) {
      r.complete();
    }
    await Future.wait([first, second]);
    host.busy = 1;
    expect(mesh.betterHostFor('modell.gguf'), 'peer', reason: 'free again');
  });

  test('chat sync needs a passcode and the switch', () async {
    Future<int> post() async {
      final client = HttpClient();
      final request = await client
          .postUrl(Uri.parse('http://127.0.0.1:${mesh.port}/mesh/sync'));
      request.add([1, 2, 3]);
      final response = await request.close();
      await response.drain<void>();
      client.close(force: true);
      return response.statusCode;
    }

    expect(await post(), HttpStatus.forbidden);
    mesh.chatSyncEnabled.value = true;
    expect(await post(), HttpStatus.forbidden, reason: 'open mesh');
    await mesh.setPasscode('geheim');
    expect(await post(), HttpStatus.unauthorized, reason: 'unsigned');
  });
}
