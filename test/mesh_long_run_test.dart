import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:llama_flutter_android/llama_flutter_android.dart'
    show ClusterWorker;
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/app_log_service.dart';
import 'package:privatelm/services/cluster_service.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/services/mesh/mesh_logic.dart';
import 'package:privatelm/services/mesh/mesh_security.dart';
import 'package:privatelm/services/mesh_service.dart';

class _Store extends HiveService {
  final values = <String, dynamic>{};
  final writes = <String, int>{};
  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      (values[key] ?? defaultValue) as T?;
  @override
  Future<void> setSetting(String key, dynamic value) async {
    values[key] = value;
    writes[key] = (writes[key] ?? 0) + 1;
  }
}

class _Inference extends InferenceService {
  int loads = 0;
  String? runtime;
  @override
  Future<String> reloadModel() async {
    loads++;
    return 'ok';
  }

  @override
  Future<String> loadModel(
    String modelPath, {
    String? modelName,
    String? modelRuntime,
    bool enableLiteRtVision = false,
    String? mmprojPath,
    String? extraShardPath,
  }) async {
    loads++;
    runtime = modelRuntime;
    return 'ok';
  }
}

class _Cluster extends ClusterService {
  Set<String> endpoints = {};
  @override
  Set<String> get splitEndpoints => endpoints;
  @override
  // ignore: must_call_super
  void onInit() {}
  @override
  Future<void> startWorker() async {}
}

class _Settings extends SettingsController {
  String? stops;
  @override
  // ignore: must_call_super
  void onInit() {}
  @override
  Future<void> setStopSequences(String text, {bool quiet = false}) async =>
      stops = text;
}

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
  late _Store store;
  late _Cluster cluster;
  late _Inference inference;

  setUp(() async {
    HttpOverrides.global = _RealHttp();
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    store = Get.put<HiveService>(_Store()) as _Store;
    store.values['mesh_passcode_key'] =
        MeshSecurity.hex(MeshSecurity.deriveKey('geheim'));
    Get.put(AppLogService());
    inference = Get.put<InferenceService>(_Inference()) as _Inference;
    cluster = Get.put<ClusterService>(_Cluster()) as _Cluster;
    mesh = Get.put<MeshClusterService>(_Mesh(port)) as _Mesh;
    await mesh.startControlServer();
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });
  tearDown(() async {
    mesh.onClose();
    Get.reset();
    HttpOverrides.global = null;
  });

  Future<int> post(String path, Map<String, dynamic> data) async {
    final client = HttpClient();
    try {
      final request =
          await client.postUrl(Uri.parse('http://127.0.0.1:${mesh.port}$path'));
      final body = utf8.encode(jsonEncode(data));
      final ts = DateTime.now().millisecondsSinceEpoch;
      final nonce = MeshSecurity.newNonce();
      request.headers
        ..set('x-plm-node', 'phone')
        ..set('x-plm-ts', '$ts')
        ..set('x-plm-nonce', nonce)
        ..set(
            'x-plm-sig',
            MeshSecurity.sign(
                key: MeshSecurity.deriveKey('geheim'),
                nodeId: 'phone',
                tsMs: ts,
                nonce: nonce,
                method: 'POST',
                path: path,
                body: body));
      request.add(body);
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    } finally {
      client.close(force: true);
    }
  }

  test('repeated announcements neither fill the log nor rewrite settings',
      () async {
    for (var i = 0; i < 20; i++) {
      expect(
          await post('/mesh/announce',
              {'id': 'phone', 'name': 'Phone', 'sinceMs': 5}),
          200);
    }
    expect(mesh.netEvents.where((e) => e.message.contains('announced itself')),
        hasLength(1));
    expect(store.writes['mesh_announced'], 1);
    expect(store.writes['mesh_netlog'] ?? 0, 0);
    mesh.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(store.values['mesh_netlog'], isNotEmpty);
  });

  test('metrics of a peer: signed, and a peer that stalls is let go', () async {
    final signed = Completer<bool>();
    final hungUp = Completer<void>();
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((socket) {
      socket.listen((data) {
        if (!signed.isCompleted) {
          signed.complete(utf8.decode(data).contains('x-plm-sig'));
        }
        // Headers and half an answer, then nothing more.
        socket.write('HTTP/1.1 200 OK\r\ncontent-length: 500\r\n\r\n{');
      }, onError: (_) {
        if (!hungUp.isCompleted) hungUp.complete();
      }, onDone: () {
        if (!hungUp.isCompleted) hungUp.complete();
      });
    });
    final watch = Stopwatch()..start();
    expect(await mesh.fetchPeerMetrics('127.0.0.1:${server.port}'), isNull);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    expect(await signed.future, isTrue);
    await hungUp.future.timeout(const Duration(seconds: 2));
  });

  test('only a lost device that carries the model causes a reload', () async {
    store.values[AppConstants.keyLocalModelPath] =
        File('pubspec.yaml').absolute.path;
    inference.isModelLoaded.value = true;
    mesh.clusterEnabled.value = true;
    mesh.masterId.value = mesh.nodeId;
    cluster.workers.add(const ClusterWorker(name: 'alt', host: '127.0.0.1', port: 1));
    mesh.nodes.add(MeshNodeInfo(
      id: 'alt',
      name: 'Alt',
      rpcEndpoint: '127.0.0.1:1',
      state: NodeState.offline,
      sinceMs: 1,
      pairedAtMs: 1,
    ));
    cluster.endpoints = {'127.0.0.1:2'};
    await mesh.maintainModelForTest();
    expect(inference.loads, 0);
    cluster.endpoints = {'127.0.0.1:1', '127.0.0.1:2'};
    mesh.nodes.add(MeshNodeInfo(
      id: 'alt',
      name: 'Alt',
      rpcEndpoint: '127.0.0.1:1',
      state: NodeState.offline,
      sinceMs: 1,
      pairedAtMs: 1,
    ));
    await mesh.maintainModelForTest();
    expect(inference.loads, 1);
  });

  test('taking over as master keeps the chosen engine', () async {
    store.values[AppConstants.keyLocalModelPath] =
        File('pubspec.yaml').absolute.path;
    store.values[AppConstants.keyLocalModelRuntime] = 'localmaxxer';
    mesh.clusterEnabled.value = true;
    mesh.localPolicy.value =
        const LocalPolicy(contribution: Contribution.full, reason: '');
    mesh.masterId.value = 'weg';
    await mesh.maintainModelForTest();
    expect(mesh.masterId.value, mesh.nodeId);
    expect(inference.loads, 1);
    expect(inference.runtime, 'localmaxxer');
  });

  test('stop sequences with line breaks stay in one piece', () async {
    final settings = Get.put<SettingsController>(_Settings()) as _Settings;
    expect(
        await post('/mesh/settings', {
          'settings': {
            'stopSequences': ['a\nb', 'c'],
          },
        }),
        200);
    expect(settings.stops, 'a\\nb\nc');
  });
}
