import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/mesh/mesh_discovery.dart';

void main() {
  test('iOS sends no broadcast, which would end its subnet scan', () {
    Set<String> targets(String platform) => {
          for (final t in MeshDiscovery.broadcastTargets(
              ['192.168.1.20', '10.0.0.3'], platform))
            t.address,
        };
    expect(targets('ios'), isEmpty);
    expect(targets('android'),
        {'255.255.255.255', '192.168.1.255', '10.0.0.255'});
  });
}
