#!/usr/bin/env python3
"""Real pointer/keyboard input and screenshots on the sandbox display.

ui.py click X Y | press X Y MS | scroll X Y CLICKS | type TEXT | key KEYSYM
      | resize W H | shot NAME | wait SECONDS        (chain with "--")
"""
import subprocess, sys, time
from Xlib import X, XK, display
from Xlib.ext import xtest

d = display.Display()
root = d.screen().root


def window():
    def walk(w):
        try:
            if w.get_wm_class() and "privatelm" in " ".join(w.get_wm_class()).lower():
                a = w.get_attributes()
                g = w.get_geometry()
                if a.map_state == X.IsViewable and g.width > 50:
                    return w
        except Exception:
            pass
        for c in w.query_tree().children:
            found = walk(c)
            if found:
                return found
    for _ in range(100):
        w = walk(root)
        if w:
            return w
        time.sleep(0.2)
    sys.exit("app window not found")


def move(x, y):
    p = window().translate_coords(root, 0, 0)
    xtest.fake_input(d, X.MotionNotify, x=-p.x + int(x), y=-p.y + int(y))
    d.sync()
    time.sleep(0.08)


def button(n, hold=0.06):
    xtest.fake_input(d, X.ButtonPress, n); d.sync(); time.sleep(hold)
    xtest.fake_input(d, X.ButtonRelease, n); d.sync(); time.sleep(0.04)


def key(name):
    code = d.keysym_to_keycode(XK.string_to_keysym(name))
    xtest.fake_input(d, X.KeyPress, code); xtest.fake_input(d, X.KeyRelease, code)
    d.sync(); time.sleep(0.03)


def run(cmd, *a):
    if cmd == "click": move(*a); button(1)
    elif cmd == "press": move(a[0], a[1]); button(1, int(a[2]) / 1000)
    elif cmd == "scroll":
        move(a[0], a[1])
        for _ in range(abs(int(a[2]))): button(5 if int(a[2]) > 0 else 4, 0.01)
        time.sleep(0.3)
    elif cmd == "type":
        for ch in a[0]: key({" ": "space", ".": "period"}.get(ch, ch))
    elif cmd == "key": key(a[0])
    elif cmd == "resize":
        w = window()
        w.configure(x=0, y=0, width=int(a[0]), height=int(a[1]))
        w.set_input_focus(X.RevertToParent, X.CurrentTime)  # no window manager
        d.sync(); time.sleep(0.8)
    elif cmd == "wait": time.sleep(float(a[0]))
    elif cmd == "shot":
        subprocess.run(["import", "-window", hex(window().id), f"/qa/shots/{a[0]}.png"], check=True)
    else: sys.exit(__doc__)


step = []
for arg in sys.argv[1:] + ["--"]:
    if arg == "--":
        if step: run(*step)
        step = []
    else: step.append(arg)
