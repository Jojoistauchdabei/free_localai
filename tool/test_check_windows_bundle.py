import struct
import tempfile
import unittest
from pathlib import Path

from check_windows_bundle import imports, missing


def program(*names):
    """The smallest 64-bit PE file with an import table."""
    base, table = 0x1000, 20 * (len(names) + 1)
    rows, text = b'', b''
    for name in names:
        rows += struct.pack('<5I', 0, 0, 0, base + table + len(text), 0)
        text += name.encode() + b'\0'
    body = rows + bytes(20) + text
    optional = struct.pack('<H', 0x20b) + bytes(110) + struct.pack('<4I', 0, 0, base if names else 0, table)
    head = (b'MZ' + bytes(58) + struct.pack('<I', 64) + b'PE\0\0'
            + struct.pack('<2H3I2H', 0x8664, 1, 0, 0, 0, len(optional), 0) + optional
            + b'.rdata\0\0' + struct.pack('<4I', len(body), base, len(body), 0x200) + bytes(16))
    return head.ljust(0x200, b'\0') + body


class WindowsBundleTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.bundle, self.system = Path(temp.name, 'bundle'), Path(temp.name, 'System32')
        self.bundle.mkdir()
        self.system.mkdir()
        # A build machine: the runtime is installed there.
        for name in ('KERNEL32.dll', 'MSVCP140.dll', 'vcomp140.dll', 'libssl-3-x64.dll'):
            (self.system / name).touch()
        self.add('privatelm.exe', 'KERNEL32.dll', 'api-ms-win-crt-heap-l1-1-0.dll', 'MSVCP140.dll')
        self.add('plm_bridge.dll', 'llama.dll')
        self.add('llama.dll', 'VCOMP140.DLL', 'libssl-3-x64.dll', 'other.dll')
        self.add('unused_plugin.dll', 'jvm.dll')

    def add(self, name, *needs):
        (self.bundle / name).write_bytes(program(*needs))

    def test_missing_files_are_named(self):
        self.assertEqual(imports(self.bundle / 'plm_bridge.dll'), ['llama.dll'])
        self.assertEqual(missing(self.bundle, self.system), {
            'msvcp140.dll': 'privatelm.exe', 'vcomp140.dll': 'llama.dll',
            'libssl-3-x64.dll': 'llama.dll', 'other.dll': 'llama.dll'})

    def test_complete_bundle(self):
        for name in ('msvcp140.dll', 'vcomp140.dll', 'libssl-3-x64.dll', 'other.dll'):
            self.add(name, 'kernel32.dll')
        self.assertEqual(missing(self.bundle, self.system), {})
        (self.bundle / 'plm_bridge.dll').unlink()
        self.assertEqual(missing(self.bundle, self.system), {'plm_bridge.dll': 'PrivateLM'})


if __name__ == '__main__':
    unittest.main()
