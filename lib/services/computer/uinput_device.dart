import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef _OpenNative = Int32 Function(Pointer<Utf8>, Int32);
typedef _OpenDart = int Function(Pointer<Utf8>, int);
typedef _CloseNative = Int32 Function(Int32);
typedef _CloseDart = int Function(int);
typedef _WriteNative = IntPtr Function(Int32, Pointer<Void>, IntPtr);
typedef _WriteDart = int Function(int, Pointer<Void>, int);
typedef _IoctlNative = Int32 Function(Int32, UnsignedLong, VarArgs<(IntPtr,)>);
typedef _IoctlDart = int Function(int, int, int);

/// Linux input event codes (linux/input-event-codes.h) by QWERTY position.
const Map<String, int> linuxKeyCodes = {
  'esc': 1, '1': 2, '2': 3, '3': 4, '4': 5, '5': 6, '6': 7, '7': 8, '8': 9, //
  '9': 10, '0': 11, '-': 12, '=': 13, 'backspace': 14, 'tab': 15,
  'q': 16, 'w': 17, 'e': 18, 'r': 19, 't': 20, 'y': 21, 'u': 22, 'i': 23,
  'o': 24, 'p': 25, '[': 26, ']': 27, 'enter': 28, 'ctrl': 29,
  'a': 30, 's': 31, 'd': 32, 'f': 33, 'g': 34, 'h': 35, 'j': 36, 'k': 37,
  'l': 38, ';': 39, "'": 40, '`': 41, 'shift': 42, '\\': 43,
  'z': 44, 'x': 45, 'c': 46, 'v': 47, 'b': 48, 'n': 49, 'm': 50, ',': 51,
  '.': 52, '/': 53, 'alt': 56, 'space': 57, 'capslock': 58,
  'f1': 59, 'f2': 60, 'f3': 61, 'f4': 62, 'f5': 63, 'f6': 64, 'f7': 65,
  'f8': 66, 'f9': 67, 'f10': 68, 'f11': 87, 'f12': 88,
  'altgr': 100, 'home': 102, 'up': 103, 'pageup': 104, 'left': 105,
  'right': 106, 'end': 107, 'down': 108, 'pagedown': 109, 'insert': 110,
  'delete': 111, 'super': 125, 'menu': 127, 'print': 99,
};

const _keyAliases = {
  'escape': 'esc', 'return': 'enter', 'control': 'ctrl', 'del': 'delete', //
  'meta': 'super', 'win': 'super', 'windows': 'super', 'cmd': 'super',
  'option': 'alt', 'page_up': 'pageup', 'page_down': 'pagedown',
  'pgup': 'pageup', 'pgdn': 'pagedown', 'arrowup': 'up', 'arrowdown': 'down',
  'arrowleft': 'left', 'arrowright': 'right', 'ins': 'insert', ' ': 'space',
  'printscreen': 'print', 'minus': '-', 'plus': '+',
};

/// Letters sit elsewhere on non-QWERTY keyboards. The kernel only knows key
/// positions, so a chord such as ctrl+z must press the key that the active
/// layout labels "z". German punctuation used in zoom shortcuts is included.
const _layoutPositions = {
  'qwertz': {'z': 'y', 'y': 'z', '-': '/', '+': ']', '#': '\\'},
  'azerty': {'a': 'q', 'q': 'a', 'z': 'w', 'w': 'z', 'm': ';', ',': 'm'},
};

String layoutFamily(String layout) {
  final id = layout.split(',').first.trim().toLowerCase();
  if (const {'de', 'at', 'ch', 'cz', 'hu', 'si', 'hr'}.contains(id)) {
    return 'qwertz';
  }
  return const {'fr', 'be'}.contains(id) ? 'azerty' : 'qwerty';
}

/// Translates "ctrl+shift+t" into key codes. Throws [FormatException] for
/// unknown keys so the model learns which name was wrong.
List<int> parseKeyChord(String chord, {String layout = 'us'}) {
  final value = chord.trim().toLowerCase();
  if (value.isEmpty) throw const FormatException('No key given.');
  // A trailing "+" is the plus key itself: "ctrl++".
  final names = value == '+'
      ? ['+']
      : value.endsWith('++')
          ? [...value.substring(0, value.length - 2).split('+'), '+']
          : value.split('+');
  final positions = _layoutPositions[layoutFamily(layout)] ?? const {};
  final codes = <int>[];
  for (final raw in names) {
    final trimmed = raw.trim();
    var name = _keyAliases[trimmed.isEmpty ? raw : trimmed] ?? trimmed;
    name = positions[name] ?? name;
    if (name == '+') {
      codes.addAll([linuxKeyCodes['shift']!, linuxKeyCodes['=']!]);
      continue;
    }
    final code = linuxKeyCodes[name];
    if (code == null) throw FormatException('Unknown key "$raw" in "$chord".');
    codes.add(code);
  }
  return codes;
}

/// A virtual mouse and keyboard created through /dev/uinput. The compositor
/// treats them like real hardware, so this works on Wayland and X11 alike.
class UinputDevice {
  UinputDevice._(this._mouse, this._keyboard);

  static const devicePath = '/dev/uinput';
  static const axisMax = 65535;

  static const _setEvBit = 0x40045564;
  static const _setKeyBit = 0x40045565;
  static const _setRelBit = 0x40045566;
  static const _setAbsBit = 0x40045567;
  static const _devSetup = 0x405c5503;
  static const _absSetup = 0x401c5504;
  static const _devCreate = 0x5501;
  static const _devDestroy = 0x5502;

  static const _evSyn = 0, _evKey = 1, _evRel = 2, _evAbs = 3;
  static const _relHWheel = 6, _relWheel = 8;
  static const buttons = {'left': 0x110, 'right': 0x111, 'middle': 0x112};

  static final _libc = DynamicLibrary.process();
  static final _open = _libc.lookupFunction<_OpenNative, _OpenDart>('open');
  static final _close = _libc.lookupFunction<_CloseNative, _CloseDart>('close');
  static final _write = _libc.lookupFunction<_WriteNative, _WriteDart>('write');
  static final _ioctl = _libc.lookupFunction<_IoctlNative, _IoctlDart>('ioctl');

  final int _mouse, _keyboard;
  final _held = <(int, int)>{};
  bool _closed = false;

  /// Creates both devices and waits until the compositor has picked them up.
  static Future<UinputDevice> create() async {
    final mouse = _createDevice('PrivateLM virtual pointer', 1, (fd) {
      _control(fd, _setEvBit, _evKey);
      for (final button in buttons.values) {
        _control(fd, _setKeyBit, button);
      }
      _control(fd, _setEvBit, _evRel);
      _control(fd, _setRelBit, _relWheel);
      _control(fd, _setRelBit, _relHWheel);
      _control(fd, _setEvBit, _evAbs);
      for (final axis in const [0, 1]) {
        _control(fd, _setAbsBit, axis);
        // struct uinput_abs_setup { u16 code; pad; s32 value,min,max,... }
        final setup = calloc<Uint8>(28);
        try {
          setup.cast<Uint16>().value = axis;
          (setup + 12).cast<Int32>().value = axisMax;
          _control(fd, _absSetup, setup.address);
        } finally {
          calloc.free(setup);
        }
      }
    });
    final int keyboard;
    try {
      keyboard = _createDevice('PrivateLM virtual keyboard', 2, (fd) {
        _control(fd, _setEvBit, _evKey);
        for (final code in linuxKeyCodes.values) {
          _control(fd, _setKeyBit, code);
        }
      });
    } catch (_) {
      _close(mouse);
      rethrow;
    }
    await Future<void>.delayed(const Duration(milliseconds: 900));
    return UinputDevice._(mouse, keyboard);
  }

  static int _createDevice(
      String name, int product, void Function(int fd) configure) {
    final path = devicePath.toNativeUtf8();
    final fd = _open(path, 0x1 | 0x800); // O_WRONLY | O_NONBLOCK
    calloc.free(path);
    if (fd < 0) {
      throw const FileSystemException(
          'No permission to create a virtual mouse and keyboard. Add your user '
          'to the "input" group or install a udev rule for uinput',
          devicePath);
    }
    // struct uinput_setup { input_id (4 * u16); char name[80]; u32 effects }
    final setup = calloc<Uint8>(92);
    try {
      configure(fd);
      final id = setup.cast<Uint16>();
      id[0] = 0x06; // BUS_VIRTUAL
      id[1] = 0x504c;
      id[2] = product;
      id[3] = 1;
      final bytes = name.codeUnits;
      for (var i = 0; i < bytes.length; i++) {
        setup[8 + i] = bytes[i];
      }
      _control(fd, _devSetup, setup.address);
      _control(fd, _devCreate, 0);
      return fd;
    } catch (_) {
      _close(fd);
      rethrow;
    } finally {
      calloc.free(setup);
    }
  }

  static void _control(int fd, int request, int argument) {
    if (_ioctl(fd, request, argument) < 0) {
      throw StateError('uinput setup failed (0x${request.toRadixString(16)}).');
    }
  }

  void _emit(int fd, List<(int, int, int)> events) {
    if (_closed) throw StateError('The virtual input device is closed.');
    final all = [...events, (_evSyn, 0, 0)];
    // struct input_event: timeval (two longs), u16 type, u16 code, s32 value.
    final header = sizeOf<IntPtr>() * 2;
    final size = header + 8;
    final buffer = calloc<Uint8>(size * all.length);
    try {
      for (var i = 0; i < all.length; i++) {
        final event = buffer + (i * size + header);
        event.cast<Uint16>()[0] = all[i].$1;
        event.cast<Uint16>()[1] = all[i].$2;
        (event + 4).cast<Int32>().value = all[i].$3;
      }
      final length = size * all.length;
      if (_write(fd, buffer.cast(), length) != length) {
        throw StateError('Writing to the virtual input device failed.');
      }
    } finally {
      calloc.free(buffer);
    }
  }

  void _press(int fd, int code, bool down) {
    _emit(fd, [(_evKey, code, down ? 1 : 0)]);
    down ? _held.add((fd, code)) : _held.remove((fd, code));
  }

  static Future<void> _pause([int ms = 30]) =>
      Future<void>.delayed(Duration(milliseconds: ms));

  /// [x] and [y] are fractions (0..1) of the whole desktop.
  Future<void> moveTo(double x, double y) async {
    int axis(double v) => (v.clamp(0.0, 1.0) * axisMax).round();
    final ax = axis(x), ay = axis(y);
    // The kernel drops unchanged axis values. Approach from one unit away so
    // the pointer also arrives when the user moved the real mouse meanwhile.
    _emit(_mouse, [
      (_evAbs, 0, ax > 0 ? ax - 1 : 1),
      (_evAbs, 1, ay > 0 ? ay - 1 : 1),
    ]);
    await _pause(15);
    _emit(_mouse, [(_evAbs, 0, ax), (_evAbs, 1, ay)]);
    await _pause(40);
  }

  Future<void> click({String button = 'left', int count = 1}) async {
    final code = buttons[button] ?? buttons['left']!;
    for (var i = 0; i < count; i++) {
      _press(_mouse, code, true);
      await _pause();
      _press(_mouse, code, false);
      await _pause(60);
    }
  }

  Future<void> drag(double x1, double y1, double x2, double y2) async {
    await moveTo(x1, y1);
    _press(_mouse, buttons['left']!, true);
    try {
      await _pause(120);
      const steps = 20;
      for (var i = 1; i <= steps; i++) {
        await moveTo(x1 + (x2 - x1) * i / steps, y1 + (y2 - y1) * i / steps);
      }
      await _pause(120);
    } finally {
      if (!_closed) _press(_mouse, buttons['left']!, false);
    }
  }

  /// Positive [notches] scroll down (or right when [horizontal]).
  Future<void> scroll(int notches, {bool horizontal = false}) async {
    for (var i = 0; i < notches.abs(); i++) {
      _emit(_mouse, [
        horizontal
            ? (_evRel, _relHWheel, notches.sign)
            : (_evRel, _relWheel, -notches.sign),
      ]);
      await _pause(25);
    }
  }

  Future<void> pressChord(List<int> codes) async {
    try {
      for (final code in codes) {
        _press(_keyboard, code, true);
        await _pause(20);
      }
    } finally {
      for (final code in codes.reversed) {
        if (_closed) break;
        _press(_keyboard, code, false);
        await _pause(20);
      }
    }
  }

  /// Releases everything that is still held and removes both devices.
  void close() {
    if (_closed) return;
    for (final (fd, code) in _held.toList()) {
      try {
        _press(fd, code, false);
      } catch (_) {}
    }
    _closed = true;
    for (final fd in [_mouse, _keyboard]) {
      _ioctl(fd, _devDestroy, 0);
      _close(fd);
    }
  }
}
