import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:llama_flutter_android/llama_flutter_android.dart';
import 'package:privatelm/services/cluster_service.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/resources/metrics_collector.dart';

class _Hive extends HiveService {
  final saved = <String, dynamic>{};

  @override
  T? getSetting<T>(String key, {T? defaultValue}) =>
      (saved[key] ?? defaultValue) as T?;

  @override
  Future<void> setSetting(String key, dynamic value) async =>
      saved[key] = value;
}

class _Cluster extends ClusterService {
  @override
  // ignore: must_call_super
  void onInit() {}
}

void main() {
  late _Hive hive;
  late _Cluster cluster;
  setUp(() {
    hive = _Hive();
    Get.put<HiveService>(hive);
    cluster = _Cluster();
  });
  tearDown(Get.reset);

  group('saved GPU choice', () {
    Future<bool> isChoice(List<int> indices, List<String> names) async {
      hive.saved['cluster_gpu_selection'] = indices;
      hive.saved['cluster_gpu_names'] = names;
      return await cluster.savedGpuChoice() != null;
    }

    test('the automatic "all" of older versions is not a choice', () async {
      expect(await isChoice([0, 1, 2], ['a', 'b', 'c']), isFalse);
      expect(hive.saved['cluster_gpu_chosen'], isFalse);
    });

    test('a subset is one', () async {
      expect(await isChoice([1], ['a', 'b']), isTrue);
    });

    test('CPU only is one, also with a single card', () async {
      expect(await isChoice([-1], ['a']), isTrue);
    });

    test('"all" picked by the user after the update stays', () async {
      hive.saved['cluster_gpu_chosen'] = true;
      expect(await isChoice([0, 1], ['a', 'b']), isTrue);
    });
  });

  group('workers', () {
    late ServerSocket server;
    setUp(() async {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((socket) => socket.destroy());
    });
    tearDown(() => server.close());

    test('a worker leaving during the check does not fail the load', () async {
      cluster.workers.assignAll([
        for (var i = 0; i < 3; i++)
          ClusterWorker(name: 'w$i', host: '127.0.0.1', port: server.port),
      ]);
      final check = cluster.relocateWorkers();
      cluster.workers.removeAt(2);
      expect(await check, isEmpty);
    }, skip: !Platform.isLinux);
  });

  test('a hanging command returns in time and does not pile up', () async {
    final watch = Stopwatch()..start();
    Future<String?> run() => runMetricTool('sleep', ['30'],
        timeout: const Duration(milliseconds: 200));
    expect(await Future.wait([run(), run()]), [null, null]);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    // The killed run is gone, so the command works again.
    expect(await runMetricTool('echo', ['ok']), 'ok\n');
  }, skip: Platform.isWindows);
}
