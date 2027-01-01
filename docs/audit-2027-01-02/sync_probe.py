"""Run after cargo build --manifest-path rust/plm-node/Cargo.toml. Temporary data only."""
import subprocess
import tempfile
from pathlib import Path

for options in ([], ['--no-dedup']):
    with tempfile.TemporaryDirectory() as root:
        src, dst = Path(root)/'src', Path(root)/'dst'
        src.mkdir()
        dst.mkdir()
        for name, old, new in [('a','A','B'), ('b','B','A')]:
            (src/name).write_text(new)
            (dst/name).write_text(old)
        subprocess.run(['rust/plm-node/target/debug/plm-node','sync',src,dst,*options],check=True)
        print(options, 'expected B A, received', (dst/'a').read_text(), (dst/'b').read_text(),flush=True)
