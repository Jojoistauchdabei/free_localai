"""Check mobile store build inputs and the Android release output, offline."""
import argparse
import os
import plistlib
import struct
import subprocess
import sys
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path
from urllib.parse import urlsplit

root = Path(__file__).resolve().parents[1]
errors = []


def check(condition, message):
    if not condition:
        errors.append(message)


def check_ios():
    runner = root / 'ios/Runner'
    info = plistlib.loads((runner / 'Info.plist').read_bytes())
    for key in ['NSCameraUsageDescription', 'NSPhotoLibraryAddUsageDescription',
                'NSPhotoLibraryUsageDescription', 'NSLocalNetworkUsageDescription',
                'NSSpeechRecognitionUsageDescription', 'NSMicrophoneUsageDescription']:
        check(info.get(key), f'Missing {key}')
    check(not info.get('NSAppTransportSecurity', {}).get('NSAllowsArbitraryLoads'),
          'Unrestricted network loads enabled')
    privacy = plistlib.loads((runner / 'PrivacyInfo.xcprivacy').read_bytes())
    check(privacy.get('NSPrivacyTracking') is False, 'Review tracking declaration')
    project = (root / 'ios/Runner.xcodeproj/project.pbxproj').read_text()
    check(project.count('PrivacyInfo.xcprivacy in Resources') == 2,
          'Runner privacy resource missing from build phase')


def check_android(production):
    build = root / 'build/app'
    manifest = build / 'intermediates/merged_manifests/release/processReleaseManifest/AndroidManifest.xml'
    bundle = build / 'outputs/bundle/release/app-release.aab'
    ns = '{http://schemas.android.com/apk/res/android}'
    tree = ET.parse(manifest)
    perms = {p.get(ns + 'name'): p for p in tree.findall('uses-permission')}
    for name in ['REQUEST_INSTALL_PACKAGES', 'MANAGE_EXTERNAL_STORAGE',
                 'READ_EXTERNAL_STORAGE', 'REQUEST_IGNORE_BATTERY_OPTIMIZATIONS',
                 'RECEIVE_BOOT_COMPLETED']:
        check('android.permission.' + name not in perms, f'Unexpected permission {name}')
    write = perms.get('android.permission.WRITE_EXTERNAL_STORAGE')
    check(write is None or write.get(ns + 'maxSdkVersion') == '28', 'Unbounded storage access')
    check('shizuku' not in manifest.read_text().lower(), 'Unexpected Shizuku registration')
    app = tree.find('application')
    check(app.get(ns + 'allowBackup') == 'false', 'App backup enabled')
    check(app.get(ns + 'debuggable') != 'true', 'Debuggable application')
    count = 0
    with zipfile.ZipFile(bundle) as archive:
        for path in archive.namelist():
            if not path.startswith(('base/lib/arm64-v8a/', 'base/lib/x86_64/')) or not path.endswith('.so'):
                continue
            with archive.open(path) as file:
                header = file.read(64)
                if header[:6] != b'\x7fELF\x02\x01':
                    errors.append(f'Invalid 64-bit ELF: {path}')
                    continue
                count += 1
                offset, = struct.unpack_from('<Q', header, 32)
                size, entries = struct.unpack_from('<HH', header, 54)
                file.seek(offset)
                for _ in range(entries):
                    segment = file.read(size)
                    kind, = struct.unpack_from('<I', segment)
                    alignment, = struct.unpack_from('<Q', segment, 48)
                    if kind == 1 and alignment < 16384:
                        errors.append(f'ELF LOAD alignment below 16 KiB: {path}')
                        break
    check(count > 0, 'No 64-bit libraries found')
    print(f'Checked merged release manifest and {count} 64-bit ELF libraries')
    if production:
        cert = subprocess.check_output(['keytool', '-printcert', '-jarfile', str(bundle)],
                                       text=True, env={**os.environ, 'LC_ALL': 'C'})
        check('Android Debug' not in cert and 'SHA256:' in cert,
              'Missing production signature or Android debug certificate')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--android', action='store_true', help='inspect the last release build')
    parser.add_argument('--production', action='store_true', help='require release settings')
    args = parser.parse_args()
    check_ios()
    if args.production:
        for key in ('PRIVACY_URL', 'REPORT_URL'):
            url = urlsplit(os.getenv(key, ''))
            check(url.scheme == 'https' and url.hostname and url.username is None,
                  f'Set {key} to a public HTTPS page without credentials')
    if args.android:
        check_android(args.production)
    for error in errors:
        print(error, file=sys.stderr)
    return int(bool(errors))


if __name__ == '__main__':
    sys.exit(main())
