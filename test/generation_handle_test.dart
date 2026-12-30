import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/generation_handle.dart';

void main() {
  test('runs up to the limit at once and admits the rest in order', () async {
    final gate = GenerationGate(2);
    final order = <int>[];
    final blockers = [for (var i = 0; i < 4; i++) Completer<void>()];
    final runs = [
      for (var i = 0; i < 4; i++)
        gate.run(GenerationHandle(), () async {
          order.add(i);
          await blockers[i].future;
          return i;
        }),
    ];
    await pumpEventQueue();
    expect(order, [0, 1]);
    expect(gate.waiting, 2);
    blockers[1].complete();
    await pumpEventQueue();
    expect(order, [0, 1, 2]);
    for (final b in blockers) {
      if (!b.isCompleted) b.complete();
    }
    expect(await Future.wait(runs), [0, 1, 2, 3]);
    expect(gate.isIdle, isTrue);
  });

  test('a cancelled waiter leaves the line without running', () async {
    final gate = GenerationGate();
    final first = Completer<void>();
    final a = gate.run(GenerationHandle(), () => first.future);
    final waits = <bool>[];
    final handle = GenerationHandle()..onWaiting = waits.add;
    var ran = false;
    final b = gate.run(handle, () async => ran = true);
    final c = gate.run(GenerationHandle(), () async => 'c');
    await pumpEventQueue();
    handle.cancel();
    expect(await b, isNull);
    expect(ran, isFalse);
    expect(waits, [true]);
    first.complete();
    await a;
    expect(await c, 'c');
    expect(gate.isIdle, isTrue);
  });

  test('a failing answer frees its slot', () async {
    final gate = GenerationGate();
    await expectLater(
        gate.run(GenerationHandle(), () async => throw StateError('x')),
        throwsStateError);
    expect(await gate.run(GenerationHandle(), () async => 1), 1);
  });

  test('cancel runs registered callbacks once', () {
    final handle = GenerationHandle();
    var calls = 0;
    handle.onCancel(() => calls++);
    handle.onCancel(() => calls += 10)();
    handle
      ..cancel()
      ..cancel();
    expect(calls, 1);
    handle.onCancel(() => calls++);
    expect(calls, 2, reason: 'late registration on a cancelled handle');
  });
}
