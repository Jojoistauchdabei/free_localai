import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/cluster_service.dart';
import 'package:privatelm/services/localmaxxer_engine.dart';

LocalGpuDevice _gpu(int index, String name, int gb, String pci,
        {bool selected = true, bool integrated = false}) =>
    LocalGpuDevice(
        index: index,
        name: name,
        freeMemoryBytes: gb << 30,
        totalMemoryBytes: gb << 30,
        memorySpeedGbps: 0,
        selected: selected,
        isIntegrated: integrated,
        pciId: pci);

void main() {
  const ids = {'amd': '1002:731f', 'amd2': '1002:731f', 'nv': '10de:1c30'};
  Future<LocalMaxxerHardware> resolve(List<LocalGpuDevice> devices) =>
      LocalMaxxerHardware.resolve(devices, vulkanId: (pci) async => ids[pci]!);
  LocalGpuDevice igpu({bool selected = true}) =>
      _gpu(0, 'Ryzen', 32, 'igpu', integrated: true, selected: selected);

  test('uses the selected dedicated card with the most memory', () async {
    final h = await resolve(
        [igpu(), _gpu(1, 'RX 5700 XT', 8, 'amd'), _gpu(2, 'P2000', 5, 'nv')]);
    expect(h.gpu?.name, 'RX 5700 XT');
    expect(h.environment, contains('MESA_VK_DEVICE_SELECT=1002:731f!'));
  });

  test('a card that is turned off stays hidden from the engine', () async {
    final h = await resolve([
      igpu(selected: false),
      _gpu(1, 'RX 5700 XT', 8, 'amd', selected: false),
      _gpu(2, 'P2000', 5, 'nv')
    ]);
    expect(h.gpu?.name, 'P2000');
    expect(h.environment, [
      'MESA_VK_DEVICE_SELECT=10de:1c30!',
      'VK_DRIVER_FILES=/usr/share/vulkan/icd.d/nvidia_icd.json'
    ]);
  });

  test('no card selected means CPU only', () async {
    final h = await resolve([_gpu(1, 'P2000', 5, 'nv', selected: false)]);
    expect(h.cpuOnly, isTrue);
    expect(h.gpu, isNull);
  });

  test('refuses when the selection cannot be honoured', () async {
    final refused = throwsA(predicate(
        (e) => '$e'.contains(LocalMaxxerHardware.errorPrefix)));
    await expectLater(resolve([igpu()]), refused);
    // Same model twice, one reserved: the engine could take the wrong one.
    await expectLater(
        resolve([
          _gpu(1, 'RX', 8, 'amd'),
          _gpu(2, 'RX', 8, 'amd2', selected: false)
        ]),
        refused);
    // Unknown PCI address.
    await expectLater(resolve([_gpu(1, 'RX', 8, '')]), refused);
  });
}
