import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/controllers/agent_controller.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/inference_service.dart';

class _HiveStore extends HiveService {
  @override
  Future<void> setSetting(String key, dynamic value) async {}
}

class _Inference extends InferenceService {
  @override
  Future<void> stopGeneration() async {}
}

void main() {
  test('stopping an agent clears the busy state and keeps partial output', () {
    Get.put<HiveService>(_HiveStore());
    Get.put<InferenceService>(_Inference());
    addTearDown(Get.reset);

    final controller = AgentController();
    controller.onInit();
    addTearDown(controller.onClose);
    controller.isRunning.value = true;
    controller.streamingResponse.value = '42';

    controller.stop();

    expect(controller.isRunning.value, isFalse);
    expect(controller.streamingResponse.value, isEmpty);
    expect(controller.messages, hasLength(1));
    expect(controller.messages.single.content, '42');
  });
}
