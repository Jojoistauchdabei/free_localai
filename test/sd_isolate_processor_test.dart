import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/local_image_service.dart';
import 'package:privatelm/services/sd_isolate_processor.dart';

void _crashes(Map<String, dynamic> args) => throw StateError('broken library');

void _works(Map<String, dynamic> args) {
  final main = args['port'] as SendPort;
  final port = ReceivePort();
  main.send(port.sendPort);
  main.send({'type': 'modelLoaded'});
  port.listen((message) {
    if (message['command'] == 'dispose') {
      port.close();
      main.send({'type': 'disposed'});
    } else if (message['prompt'] == 'die') {
      Isolate.exit();
    } else {
      main.send({
        'type': 'result',
        'bytes': Uint8List.fromList([message['vaeTiling'] == true ? 1 : 0]),
        'width': 1,
        'height': 1,
      });
    }
  });
}

SdIsolateProcessor _processor(void Function(Map<String, dynamic>) entry) =>
    SdIsolateProcessor(modelPath: 'm', entryPoint: entry);

void main() {
  test('an engine that dies while loading ends the wait', () async {
    final processor = _processor(_crashes);
    expect(
        await processor.modelLoaded.timeout(const Duration(seconds: 5)), false);
    await processor.dispose().timeout(const Duration(seconds: 5));
  });

  test('tiling reaches the engine, and a dying engine ends the image',
      () async {
    final processor = _processor(_works);
    expect(await processor.modelLoaded, isTrue);
    expect((await processor.generate(prompt: 'a', vaeTiling: true)).rgbBytes,
        [1]);
    expect((await processor.generate(prompt: 'a')).rgbBytes, [0]);
    final dead = await processor
        .generate(prompt: 'die')
        .timeout(const Duration(seconds: 5));
    expect(dead.error, isNotNull);
    final next = await processor
        .generate(prompt: 'a')
        .timeout(const Duration(seconds: 5));
    expect(next.error, contains('Load the image model again'));
    await processor.dispose().timeout(const Duration(seconds: 5));
  });

  test('dispose waits for the engine to confirm', () async {
    final processor = _processor(_works);
    await processor.modelLoaded;
    await processor.dispose().timeout(const Duration(seconds: 5));
    expect((await processor.generate(prompt: 'a')).error, isNotNull);
  });

  test('only phones short of memory decode in tiles', () {
    bool tiles(int size, int free, {bool taesd = false}) =>
        LocalImageService.useVaeTiling(
            size: size, freeRamMb: free, taesd: taesd);
    expect(tiles(512, 2000), isTrue);
    expect(tiles(512, 4000), isFalse);
    expect(tiles(256, 1500), isFalse);
    expect(tiles(512, 500, taesd: true), isFalse);
  });
}
