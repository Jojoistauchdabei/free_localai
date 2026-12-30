import 'dart:ffi';
import 'dart:io';
import 'package:crypto/crypto.dart';

class NocaInstaller {
  static const version = '0.0.2';
  // GitHub release asset digests for NVIDIA/NOCA v0.0.2.
  static const hashes = {
    'darwin_amd64':
        '89b1b19a1484e812b833444983aa469becf9576ee87cedad56168e3a3b7ba318',
    'darwin_arm64':
        'b859d5ee13f4884f24509b2ffcaf57f669210eb8aca8f8739dd5f028cb279a63',
    'linux_amd64':
        '593e9d3dfa4c9d3c1f976e3b3a9a36d9a1ef6e3cfcab230bf9c1de643f5cbe1a',
    'linux_arm64':
        'd507606cff7dffd4f946d352367e3601ecb70ae1fca7e0a510a566c887e0f83d',
  };

  static String? get path {
    final home = Platform.environment['HOME'];
    if (home == null || !home.startsWith('/')) return null;
    return '$home/.local/share/privatelm/noca/$version/noca';
  }

  static String get executable {
    final local = path;
    return local != null && File(local).existsSync() ? local : 'noca';
  }

  static Future<String> _run(String tool, List<String> args) async {
    final result = await Process.run(tool, args);
    if (result.exitCode != 0) throw Exception('$tool: ${result.stderr}');
    return result.stdout.toString().trim();
  }

  static Future<String> install() async {
    final platform = switch (Abi.current()) {
      Abi.linuxX64 => 'linux_amd64',
      Abi.linuxArm64 => 'linux_arm64',
      Abi.macosX64 => 'darwin_amd64',
      Abi.macosArm64 => 'darwin_arm64',
      _ =>
        throw UnsupportedError('NOCA requires Linux or macOS on x64 or ARM64.'),
    };
    final dest = path;
    if (dest == null) throw StateError('HOME is unavailable.');
    final dir = await File(dest).parent.create(recursive: true);
    final tmp = await dir.createTemp('install-');
    try {
      final archive = File('${tmp.path}/release.tar.gz');
      await _run('/usr/bin/curl', [
        '-q',
        '-fsSL',
        '--proto',
        '=https',
        '--max-time',
        '120',
        '--max-filesize',
        '20000000',
        '-o',
        archive.path,
        'https://github.com/NVIDIA/NOCA/releases/download/v$version/noca_${version}_$platform.tar.gz'
      ]);
      final digest = await sha256.bind(archive.openRead()).first;
      if (digest.toString() != hashes[platform]) {
        throw StateError('NOCA checksum mismatch. Installation cancelled.');
      }
      await _run(
          '/usr/bin/tar', ['-xzf', archive.path, '-C', tmp.path, 'noca']);
      final binary = File('${tmp.path}/noca');
      final info = await _run(binary.path, ['version']);
      await binary.rename(dest);
      return 'Installed $info\n$dest\nNext, configure Docker, Cosign, the NOCA gateway, model and linked VM.\nhttps://github.com/NVIDIA/NOCA/blob/v$version/hosted_docs/docs/quickstart/index.mdx';
    } finally {
      await tmp.delete(recursive: true);
    }
  }
}
