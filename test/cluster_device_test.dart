import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/cluster_service.dart';

void main() {
  group('LocalCpuDevice', () {
    const cpu = LocalCpuDevice(
      name: 'AMD Ryzen 9 9900X',
      freeMemoryBytes: 53 * 1024 * 1024 * 1024,
      totalMemoryBytes: 60.4 ~/ 1 * 1024 * 1024 * 1024,
      integratedGpuMemoryBytes: 32 * 1024 * 1024 * 1024,
      logicalCores: 24,
      allocatedCores: 0,
    );

    test('subtracts the iGPU pool from free RAM', () {
      expect(cpu.usableMemoryBytes,
          (53 - 32) * 1024 * 1024 * 1024);
    });

    test('subtracts the iGPU pool from total RAM', () {
      expect(cpu.totalUsableMemoryBytes,
          cpu.totalMemoryBytes - 32 * 1024 * 1024 * 1024);
    });

    test('never goes below zero when the iGPU pool exceeds free RAM', () {
      const tiny = LocalCpuDevice(
        name: 'tiny',
        freeMemoryBytes: 2 * 1024 * 1024 * 1024,
        totalMemoryBytes: 8 * 1024 * 1024 * 1024,
        integratedGpuMemoryBytes: 4 * 1024 * 1024 * 1024,
        logicalCores: 8,
      );
      expect(tiny.usableMemoryBytes, 0);
      expect(tiny.totalUsableMemoryBytes, 4 * 1024 * 1024 * 1024);
    });

    test('without an iGPU the full RAM is usable', () {
      const plain = LocalCpuDevice(
        name: 'plain',
        freeMemoryBytes: 10 * 1024 * 1024 * 1024,
        totalMemoryBytes: 16 * 1024 * 1024 * 1024,
        logicalCores: 8,
      );
      expect(plain.integratedGpuMemoryBytes, 0);
      expect(plain.usableMemoryBytes, plain.freeMemoryBytes);
      expect(plain.totalUsableMemoryBytes, plain.totalMemoryBytes);
    });

    test('a model can use the RAM and the selected graphics cards', () {
      const gib = 1024 * 1024 * 1024;
      LocalGpuDevice gpu(int free, {bool integrated = false}) => LocalGpuDevice(
            index: 0,
            name: 'gpu',
            freeMemoryBytes: free * gib,
            totalMemoryBytes: 64 * gib,
            memorySpeedGbps: 0,
            isIntegrated: integrated,
          );
      // 53 GB free, 32 of them belong to the integrated GPU.
      expect(modelMemoryMb(cpu, const []), 21 * 1024);
      expect(modelMemoryMb(cpu, [gpu(16)]), 37 * 1024);
      expect(modelMemoryMb(cpu, [gpu(20, integrated: true)]), 41 * 1024);
      expect(modelMemoryMb(cpu, [gpu(64, integrated: true)]), 53 * 1024,
          reason: 'its memory is the same RAM');
    });

    test('allocated cores: 0 means all cores', () {
      expect(cpu.effectiveCores, 24);
      expect(cpu.copyWith(allocatedCores: 12).effectiveCores, 12);
      // Clamp against the real core count.
      expect(cpu.copyWith(allocatedCores: 999).effectiveCores, 24);
    });

    test('copyWith keeps the iGPU pool and total RAM', () {
      final updated = cpu.copyWith(allocatedCores: 12);
      expect(updated.integratedGpuMemoryBytes, cpu.integratedGpuMemoryBytes);
      expect(updated.totalMemoryBytes, cpu.totalMemoryBytes);
      expect(updated.allocatedCores, 12);
    });
  });

  group('LocalGpuDevice', () {
    test('integrated flag survives copyWith', () {
      const igpu = LocalGpuDevice(
        index: 2,
        name: 'AMD Radeon 610M',
        freeMemoryBytes: 32 << 30,
        totalMemoryBytes: 32 << 30,
        memorySpeedGbps: 80,
        isIntegrated: true,
      );
      expect(igpu.isIntegrated, isTrue);
      expect(igpu.copyWith(selected: false).isIntegrated, isTrue);

      const dgpu = LocalGpuDevice(
        index: 0,
        name: 'AMD Radeon RX 5700 XT',
        freeMemoryBytes: 6 << 30,
        totalMemoryBytes: 8 << 30,
        memorySpeedGbps: 400,
      );
      expect(dgpu.isIntegrated, isFalse);

      // A device whose memory failed the stress test reports no speed and the
      // error flag instead.
      const broken = LocalGpuDevice(
        index: 1,
        name: 'Broken VRAM',
        freeMemoryBytes: 0,
        totalMemoryBytes: 8 << 30,
        memorySpeedGbps: 0,
        memoryError: true,
      );
      expect(broken.memoryError, isTrue);
      expect(broken.memoryCheckSpeedGbps, 0);
      expect(broken.copyWith(selected: false).memoryError, isTrue);
      expect(broken.copyWith(selected: false).memoryCheckSpeedGbps, 0);
    });
  });

  group('resolveGpuSelection', () {
    const amd = (
      name: 'AMD Radeon RX 5700 XT',
      memoryBytes: 8 << 30,
      integrated: false,
    );
    const nvidia =
        (name: 'Quadro P2000', memoryBytes: 5 << 30, integrated: false);
    const igpu =
        (name: 'AMD Radeon 610M', memoryBytes: 32 << 30, integrated: true);
    const renamed = (
      name: 'AMD Radeon RX 5700 XT (RADV NAVI10)',
      memoryBytes: 8 << 30,
      integrated: false,
    );
    final both = [amd.name, nvidia.name];

    test('uses the largest dedicated GPU until the user chooses', () {
      expect(resolveGpuSelection([nvidia, igpu, amd], null, null), {2});
      expect(resolveGpuSelection([igpu], null, null), {0});
      expect(resolveGpuSelection([], null, null), isEmpty);
    });

    test('keeps a selection saved without names', () {
      expect(resolveGpuSelection([amd, nvidia], [1], null), {1});
    });

    test('-1 means no GPU, also after a card was replaced', () {
      expect(resolveGpuSelection([amd, nvidia], [-1], both), isEmpty);
      expect(resolveGpuSelection([renamed], [-1], [amd.name]), isEmpty);
    });

    test('follows the card when the order changes', () {
      expect(resolveGpuSelection([nvidia, amd], [1], both), {0});
    });

    test('never falls back to the reserved card', () {
      expect(resolveGpuSelection([amd], [1], both), isEmpty);
    });

    test('a replaced or renamed card does not end on the CPU', () {
      expect(resolveGpuSelection([renamed], [0], [amd.name]), {0});
      // The P2000 was switched off and stays off.
      expect(resolveGpuSelection([nvidia, renamed], [0], both), {1});
    });

    test('tells identical cards apart by position', () {
      expect(resolveGpuSelection([amd, amd], [1], [amd.name, amd.name]), {1});
    });
  });
}
