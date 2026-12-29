import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/controllers/server_controller.dart';

void main() {
  test('the API port falls back to 8080 for anything unusable', () {
    expect(ServerController.portFrom('18080'), 18080);
    for (final bad in [null, '', 'x', '80', '70000']) {
      expect(ServerController.portFrom(bad), 8080);
    }
  });
}
