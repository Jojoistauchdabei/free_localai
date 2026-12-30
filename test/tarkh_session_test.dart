import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/controllers/settings_controller.dart';
import 'package:privatelm/core/constants.dart';
import 'package:privatelm/services/hive_service.dart';
import 'package:privatelm/services/runtimes/engines/tarkh_engine.dart';

class _SettingsStore extends HiveService {
  final values = <String, dynamic>{};
  @override
  Future<void> setSetting(String key, dynamic value) async {
    values[key] = value;
  }
}

void main() {
  test('embedded Tarkh cannot resume against the saved remote endpoint',
      () async {
    final store = Get.put<HiveService>(_SettingsStore()) as _SettingsStore;
    final settings = SettingsController();
    addTearDown(() {
      TarkhEngine.localServerUrl.value = '';
      settings.onClose();
      Get.reset();
    });
    TarkhEngine.localServerUrl.value = 'http://127.0.0.1:8080';
    await settings.setInferenceMode('tarkh');
    expect(settings.inferenceMode.value, 'tarkh');
    expect(store.values[AppConstants.keyInferenceMode], 'local');
    TarkhEngine.localServerUrl.value = '';
    await settings.setInferenceMode('tarkh');
    expect(store.values[AppConstants.keyInferenceMode], 'tarkh');
  });
}
