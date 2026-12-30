"""Starts ComfyUI for PrivateLM and ends it when the app is gone."""
import os
import runpy
import sys
import threading
import time

parent = int(os.environ.pop("PLM_PARENT_PID"))


def watch_parent():
    while os.getppid() == parent:
        time.sleep(2)
    os._exit(0)


threading.Thread(target=watch_parent, daemon=True).start()

# If memory runs out, the kernel should pick ComfyUI and not the desktop.
try:
    with open("/proc/self/oom_score_adj", "w") as f:
        f.write("500")
except OSError:
    pass

app = os.getcwd()
sys.path.insert(0, app)
sys.argv[0] = os.path.join(app, "main.py")
runpy.run_path(sys.argv[0], run_name="__main__")
