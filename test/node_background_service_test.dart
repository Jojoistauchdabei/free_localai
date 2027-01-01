import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/node_background_service.dart';

void main() {
  test('the service notices that the app is gone, and that it is back', () {
    final app = NodeLiveness();
    // Started for an image only: the node never reported.
    expect([for (var i = 0; i < 9; i++) app.tick()], everyElement(isFalse));
    expect(app.alive(), isFalse);
    expect([app.tick(), app.tick()], [false, false]);
    expect(app.alive(), isFalse);
    expect([for (var i = 0; i < 5; i++) app.tick()],
        [false, false, true, false, false],
        reason: 'reported once');
    expect(app.alive(), isTrue);
    expect(app.tick(), isFalse);
  });
}
