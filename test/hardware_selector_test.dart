import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/services/cluster_service.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';
import 'package:privatelm/widgets/hardware_selector.dart';

class _Cluster extends ClusterService {
  @override
  // ignore: must_call_super
  void onInit() {}

  @override
  Future<void> refreshLocalGpuDevices({bool benchmark = true}) async {
    expect(benchmark, isFalse, reason: 'must not put load on the cards');
  }

  @override
  void setLocalGpuSelected(int index, bool selected) {
    final i = localGpuDevices.indexWhere((d) => d.index == index);
    localGpuDevices[i] = localGpuDevices[i].copyWith(selected: selected);
  }
}

class _Inference extends InferenceService {
  @override
  // ignore: must_call_super
  void onInit() {}
}

void main() {
  tearDown(Get.reset);

  testWidgets('switching a card off updates it and offers a reload',
      (tester) async {
    Get.put(HiveService());
    final cluster = Get.put<ClusterService>(_Cluster());
    final inference = Get.put<InferenceService>(_Inference());
    cluster.localGpuDevices.assignAll(const [
      LocalGpuDevice(
          index: 0,
          name: 'AMD Radeon RX 5700 XT',
          freeMemoryBytes: 2 << 30,
          totalMemoryBytes: 8 << 30,
          memorySpeedGbps: 0),
      LocalGpuDevice(
          index: 1,
          name: 'Quadro P2000',
          freeMemoryBytes: 5 << 30,
          totalMemoryBytes: 5 << 30,
          memorySpeedGbps: 0),
    ]);
    cluster.loadedGpuIndices.assignAll([0, 1]);
    inference.isModelLoaded.value = true;

    await tester.pumpWidget(const GetMaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(child: HardwareSelector()))));
    await tester.pump();
    expect(find.text('Reload model'), findsNothing);
    expect(HardwareSelector.summary(), '2 GPUs');

    await tester.tap(find.byType(Switch).first);
    await tester.pumpAndSettle();
    expect(HardwareSelector.summary(), 'Quadro P2000');
    expect(find.text('Reload model'), findsOneWidget);

    await tester.tap(find.text('Quadro P2000'));
    await tester.pumpAndSettle();
    expect(HardwareSelector.summary(), 'CPU only');
    expect(find.textContaining('run on the CPU only'), findsOneWidget);
  });
}
