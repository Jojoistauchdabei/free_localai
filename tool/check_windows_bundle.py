"""Fails if a DLL is missing that PrivateLM needs to start on a fresh Windows.

Usage: python tool/check_windows_bundle.py build/windows/x64/runner/Release
Runs on the Windows builder, whose System32 lists what Windows itself has.
"""
import os
import re
import struct
import sys
from pathlib import Path

# The executable, and the bridge it opens by name.
ROOTS = ('privatelm.exe', 'plm_bridge.dll')
# Build machines have these in System32 too, a fresh Windows does not.
EXTRA = re.compile(r'(msvcp|vcruntime|vcomp|concrt|vccorlib|vcamp|mfc|libssl|libcrypto|libomp)[\d._-]?', re.I)
API_SET = re.compile(r'(api|ext)-ms-', re.I)


def imports(path):
    """Names of the DLLs Windows loads together with this one."""
    data = path.read_bytes()
    pe, = struct.unpack_from('<I', data, 0x3c)
    if data[:2] != b'MZ' or data[pe:pe + 4] != b'PE\0\0':
        raise ValueError(f'{path} is not a Windows program')
    count, = struct.unpack_from('<H', data, pe + 6)
    optional_size, = struct.unpack_from('<H', data, pe + 20)
    optional = pe + 24
    magic, = struct.unpack_from('<H', data, optional)
    table, = struct.unpack_from('<I', data, optional + (112 if magic == 0x20b else 96) + 8)
    sections = [struct.unpack_from('<4I', data, optional + optional_size + 40 * i + 8) for i in range(count)]

    def offset(address):
        for size, start, raw_size, raw in sections:
            if start <= address < start + max(size, raw_size):
                return address - start + raw
        raise ValueError(f'{path} has a broken import table')

    names = []
    at = offset(table) if table else None
    while at is not None:
        name, = struct.unpack_from('<I', data, at + 12)
        if not name:
            break
        begin = offset(name)
        names.append(data[begin:data.index(b'\0', begin)].decode('ascii').lower())
        at += 20
    return names


def missing(bundle, system):
    """{missing DLL: who needs it}"""
    have = {p.name.lower(): p for p in Path(bundle).iterdir()}
    windows = {name.lower() for name in os.listdir(system)}
    out, todo, seen = {}, list(ROOTS), set(ROOTS)
    for root in ROOTS:
        if root not in have:
            out[root] = 'PrivateLM'
    while todo:
        user = todo.pop()
        for name in imports(have[user]) if user in have else ():
            if name in have:
                if name not in seen:
                    seen.add(name)
                    todo.append(name)
            elif not API_SET.match(name) and (EXTRA.match(name) or name not in windows):
                out.setdefault(name, user)
    return out


if __name__ == '__main__':
    gone = missing(sys.argv[1], Path(os.environ['SystemRoot']) / 'System32')
    for dll, user in sorted(gone.items()):
        print(f'::error::{dll} is missing in the Windows bundle, needed by {user}')
    if gone:
        sys.exit(1)
    print('The Windows bundle has every DLL it needs to start.')
