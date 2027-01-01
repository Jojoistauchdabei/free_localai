import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/services/comfy/comfy_catalog.dart';
import 'package:privatelm/services/comfy/comfy_studio_service.dart';
import 'package:privatelm/views/studio_view.dart';

const _kfd = 'simd_count 80\ngfx_target_version 100100\n'
    'location_id 768\ndomain 0\n';

/// A ComfyUI that keeps our prompt waiting behind another job. As in the real
/// one, deleting a waiting prompt leaves no history entry.
const _fakeComfy = r'''
import base64, hashlib, json, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
queue = []
class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *args): pass
    def reply(self, value):
        body = json.dumps(value).encode()
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        if self.path.startswith('/ws'):
            key = self.headers['Sec-WebSocket-Key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
            self.send_response(101)
            self.send_header('Upgrade', 'websocket')
            self.send_header('Connection', 'Upgrade')
            self.send_header('Sec-WebSocket-Accept', base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
            self.end_headers()
            self.rfile.read(1)
            self.close_connection = True
        elif self.path == '/queue':
            self.reply({'queue_running': [[0, 'other']], 'queue_pending': queue})
        else:
            self.reply({})
    def do_POST(self):
        while True:
            size = int(self.rfile.readline(), 16)
            self.rfile.read(size + 2)
            if size == 0: break
        if self.path == '/prompt': queue.append([1, 'mine'])
        if self.path == '/queue': queue.clear()
        self.reply({'prompt_id': 'mine'})
port = int(sys.argv[sys.argv.index('--port') + 1])
ThreadingHTTPServer(('127.0.0.1', port), Handler).serve_forever()
''';

ComfyGpu _gpu() => amdGpu(_kfd, 0, (_) => 8573157376)!;

void main() {
  group('graphics cards', () {
    test('an RX 5700 XT gets AMD\'s gfx101X build and its PCI address', () {
      final gpu = _gpu();
      expect(gpu.pci, '0000:03:00.0');
      expect(gpu.name, 'AMD Radeon (gfx1010)');
      expect(gpu.index, contains('gfx101X-dgpu'));
      expect(gpu.environment, {'HIP_VISIBLE_DEVICES': '0'});
      expect(gpu.isAmd, isTrue);
    });

    test('gfx versions map to published families only', () {
      expect(rocmFamily(100306), 'gfx103X-all');
      expect(rocmFamily(110001), 'gfx110X-all');
      expect(rocmFamily(110501), 'gfx1151');
      expect(rocmFamily(110503), isNull);
      expect(rocmFamily(120001), 'gfx120X-all');
      expect(rocmFamily(90000), isNull);
      expect(rocmFamily(0), isNull);
    });

    test('NVIDIA: Pascal gets the CUDA 12.6 build, newer cards 13.0', () {
      final gpus = nvidiaGpus('0, Quadro P2000, 5120, 00000000:07:00.0, 6.1\n'
          '1, NVIDIA GeForce RTX 4070, 12282, 00000000:08:00.0, 8.9\n'
          '2, Old, 2048, 00000000:09:00.0, 3.5\n'
          'broken line\n');
      expect(gpus.map((g) => g.name),
          ['NVIDIA Quadro P2000', 'NVIDIA GeForce RTX 4070']);
      expect(gpus[0].packages.first, contains('cu126'));
      expect(gpus[1].packages.first, contains('cu130'));
      expect(gpus[1].environment['CUDA_VISIBLE_DEVICES'], '1');
      expect(gpus[0].vramBytes, 5120 << 20);
    });
  });

  group('workflows', () {
    test('every link points to an existing node', () {
      for (final model in StudioModel.values) {
        for (final image in [null, 'photo.png']) {
          final flow =
              studioWorkflow(model, prompt: 'x', seed: 1, image: image);
          for (final node in flow.values) {
            for (final input in (node['inputs'] as Map).values) {
              if (input is List) expect(flow.keys, contains(input.first));
            }
          }
        }
      }
    });

    test('shape, prompt and photo reach the workflow', () {
      final flux = studioWorkflow(StudioModel.flux,
          prompt: 'a fox', seed: 7, shape: StudioShape.portrait);
      expect(flux['positive']['inputs']['text'], 'a fox');
      expect(flux['latent']['inputs']['height'], 1216);
      expect(flux['sigmas']['inputs']['height'], 1216);
      final photo =
          studioWorkflow(StudioModel.dust, prompt: '', seed: 1, image: 'a.png');
      expect(photo['program']['class_type'], 'DustGenerate');
      expect(photo['photo']['inputs']['image'], 'a.png');
      final text = studioWorkflow(StudioModel.dust, prompt: 'cup', seed: 1);
      expect(text['program']['class_type'], 'DustGenerateText');
    });
  });

  group('results', () {
    final out = Directory('/out');
    test('finds pictures and 3D models, skips previews', () {
      File of(Map outputs) => ComfyStudioService.resultFile({
            'status': {'status_str': 'success'},
            'outputs': outputs,
          }, out);
      expect(
          of({
            'a': {
              'images': [
                {'filename': 'p.png', 'subfolder': '', 'type': 'temp'}
              ]
            },
            'b': {
              '3d': [
                {'filename': 'm.glb', 'subfolder': '3d', 'type': 'output'}
              ]
            },
          }).path,
          '/out/3d/m.glb');
      expect(() => of({}), throwsA(isA<StudioException>()));
    });

    test('explains a full graphics card and recognises cancelling', () {
      Map failed(String type, String text) => {
            'status': {
              'status_str': 'error',
              'messages': [
                ['execution_start', {}],
                [
                  type,
                  {'exception_message': text}
                ],
              ],
            },
            'outputs': {},
          };
      expect(
          () => ComfyStudioService.resultFile(
              failed('execution_error', 'HIP out of memory. Tried'), out),
          throwsA(isA<StudioException>()
              .having((e) => e.message, 'message', contains('Unload'))));
      expect(
          () => ComfyStudioService.resultFile(
              failed('execution_interrupted', ''), out),
          throwsA(isA<StudioCancelled>()));
    });
  });

  group('files', () {
    late Directory root;
    late ComfyStudioService studio;
    setUp(() async {
      HttpOverrides.global = null;
      root = await Directory.systemTemp.createTemp('studio');
      studio = ComfyStudioService(
          root: Directory('${root.path}/own'),
          sharedModels: [Directory('${root.path}/shared')]);
    });
    tearDown(() => root.delete(recursive: true));

    test('the generated model paths are valid for unusual folders', () {
      final paths = jsonDecode(jsonEncode(studio.modelPaths())) as Map;
      expect(paths['privatelm_0']['is_default'], isTrue);
      expect(paths['privatelm_1']['base_path'], '${root.path}/shared');
      expect(paths['privatelm_1']['vae'], 'vae/');
    });

    test('a broken download resumes and is verified', () async {
      final data = List.generate(300000, (i) => i * 7 % 256);
      final ranges = <String?>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final range = request.headers.value('range');
        ranges.add(range);
        final response = request.response;
        if (range == null) {
          // Promise everything, deliver a part, drop the connection.
          final socket = await response.detachSocket(writeHeaders: false);
          socket.write('HTTP/1.1 200 OK\r\nContent-Length: ${data.length}'
              '\r\n\r\n');
          socket.add(data.sublist(0, 100000));
          await socket.flush();
          await socket.close();
          return;
        }
        final from = int.parse(RegExp(r'\d+').firstMatch(range)!.group(0)!);
        response.statusCode = HttpStatus.partialContent;
        response.add(data.sublist(from));
        await response.close();
      });
      addTearDown(() => server.close(force: true));
      final url = 'http://127.0.0.1:${server.port}/m';
      await studio.fetch(ComfyFile(
          'vae/m.bin', url, data.length, sha256.convert(data).toString()));
      expect(ranges.first, isNull);
      expect(ranges.last, startsWith('bytes='));
      expect(await File('${studio.models.path}/vae/m.bin').readAsBytes(), data);

      await expectLater(
          studio.fetch(ComfyFile('vae/bad.bin', url, data.length, 'wrong')),
          throwsA(isA<StudioException>()));
      expect(File('${studio.models.path}/vae/bad.bin').existsSync(), isFalse);
      expect(
          File('${studio.models.path}/vae/bad.bin.part').existsSync(), isFalse);
    });

    Future<void> put(String path, String text) async {
      await File('${root.path}/own/$path').create(recursive: true);
      await File('${root.path}/own/$path').writeAsString(text);
    }

    Future<String> read(String path) =>
        File('${root.path}/own/$path').readAsString();

    test('an update keeps workflows, settings and own nodes', () async {
      await put('app/main.py', 'old');
      await put('app/user/default/workflows/a.json', 'mine');
      await put('app/custom_nodes/mine/node.py', 'mine');
      await put('app/custom_nodes/shipped.py', 'old');
      await Link('${root.path}/own/app/custom_nodes/linked').create('mine');
      await put('tmp/app/main.py', 'new');
      await put('tmp/app/custom_nodes/shipped.py', 'new');
      await studio.replaceApp('${root.path}/own/tmp/app');
      expect(await read('app/main.py'), 'new');
      expect(await read('app/user/default/workflows/a.json'), 'mine');
      expect(await read('app/custom_nodes/mine/node.py'), 'mine');
      expect(await read('app/custom_nodes/linked/node.py'), 'mine');
      expect(await read('app/custom_nodes/shipped.py'), 'new');
      expect(Directory('${root.path}/own/app.old').existsSync(), isFalse);
    });

    test('an update that cannot copy the workflows leaves the old version',
        () async {
      await put('app/main.py', 'old');
      await put('app/user/default/workflows/a.json', 'mine');
      await put('app/custom_nodes/mine/node.py', 'mine');
      await put('tmp/app/custom_nodes/shipped.py', 'new');
      await put('tmp/app/main.py', 'new');
      final locked = '${root.path}/own/app/user/default/workflows/a.json';
      await Process.run('chmod', ['000', locked]);
      await expectLater(studio.replaceApp('${root.path}/own/tmp/app'),
          throwsA(isA<StudioException>()));
      await Process.run('chmod', ['600', locked]);
      expect(await read('app/main.py'), 'old');
      expect(await read('app/user/default/workflows/a.json'), 'mine');
    }, skip: !Platform.isLinux);

    test('an update interrupted between the renames is picked up', () async {
      await put('app.old/user/a.json', 'mine');
      await put('tmp/app/main.py', 'new');
      await studio.replaceApp('${root.path}/own/tmp/app');
      expect(await read('app/main.py'), 'new');
      expect(await read('app/user/a.json'), 'mine');
      expect(Directory('${root.path}/own/app.old').existsSync(), isFalse);
    });

    for (final cancel in [true, false]) {
      test(
          'a server that stalls mid-answer ends the run '
          '${cancel ? 'when cancelled' : 'after the limit'}', () async {
        final own = '${root.path}/own';
        final python = await Process.run('which', ['python3']);
        await put(
            'app/launch.py',
            _fakeComfy.replaceFirst('''        else:
            self.reply({})
''', '''        elif self.path.startswith('/history'):
            import time
            self.send_response(200)
            self.send_header('Content-Length', '100')
            self.end_headers()
            self.wfile.write(b'{')
            self.wfile.flush()
            time.sleep(60)
        else:
            self.reply({})
'''));
        await Directory('$own/venv/bin').create(recursive: true);
        await Link('$own/venv/bin/python').create('${python.stdout}'.trim());
        studio.gpu.value = _gpu();
        studio.phase.value = StudioPhase.stopped;
        studio.pollTimeout = const Duration(milliseconds: 300);
        studio.silenceLimit =
            cancel ? const Duration(hours: 1) : const Duration(seconds: 1);
        addTearDown(studio.stop);
        Object? error;
        final run = studio
            .generate(StudioModel.flux, prompt: 'x')
            .then<void>((_) {}, onError: (Object e) => error = e);
        if (cancel) {
          while (!studio.status.value.startsWith('Loading')) {
            if (error != null) fail('Ended before it ran: $error');
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          await Future<void>.delayed(const Duration(seconds: 1));
          expect(error, isNull);
          await studio.cancelGenerate();
        }
        await run.timeout(const Duration(seconds: 15));
        expect(error,
            cancel ? isA<StudioCancelled>() : isA<StudioException>());
        expect(studio.generating.value, isFalse);
        expect(studio.phase.value,
            cancel ? StudioPhase.ready : StudioPhase.stopped);
      },
          skip: !Platform.isLinux,
          timeout: const Timeout(Duration(seconds: 40)));
    }

    test('cancelling a waiting run ends it and removes the photo copy',
        () async {
      final own = '${root.path}/own';
      final python = await Process.run('which', ['python3']);
      await Directory('$own/app').create(recursive: true);
      await Directory('$own/venv/bin').create(recursive: true);
      await File('$own/app/launch.py').writeAsString(_fakeComfy);
      await Link('$own/venv/bin/python').create('${python.stdout}'.trim());
      final photo = await File('${root.path}/p.png').writeAsString('x');
      studio.gpu.value = _gpu();
      studio.phase.value = StudioPhase.stopped;
      addTearDown(studio.stop);

      Object? error;
      final run = studio
          .generate(StudioModel.dust, prompt: '', photo: photo)
          .then<void>((_) {}, onError: (Object e) => error = e);
      final input = Directory('$own/input');
      while (!studio.status.value.startsWith('Loading')) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      // Long enough to be queued and polled.
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(studio.generating.value, isTrue);
      expect(input.listSync(), hasLength(1));

      await studio.cancelGenerate();
      await run.timeout(const Duration(seconds: 10));
      expect(error, isA<StudioCancelled>());
      expect(studio.generating.value, isFalse);
      expect(input.listSync(), isEmpty);
      expect(await photo.exists(), isTrue);
    },
        skip: !Platform.isLinux,
        timeout: const Timeout(Duration(seconds: 40)));

    test('an install step that cannot start leaves a clear state', () async {
      expect(studio.start(), throwsA(isA<StudioException>()));
    });
  });

  group('screen', () {
    late Directory root;
    late ComfyStudioService studio;
    setUp(() {
      root = Directory.systemTemp.createTempSync('studio');
      studio = ComfyStudioService(root: root, sharedModels: const []);
      studio.gpu.value = _gpu();
      studio.ramGb.value = 64;
    });
    tearDown(() {
      Get.reset();
      root.deleteSync(recursive: true);
    });

    Future<void> show(WidgetTester tester, Size size) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester
          .pumpWidget(GetMaterialApp(home: StudioView(service: studio)));
      await tester.pump();
    }

    testWidgets('offers the setup first', (tester) async {
      studio.phase.value = StudioPhase.notInstalled;
      await show(tester, const Size(900, 700));
      expect(find.text('Set up'), findsOneWidget);
      expect(find.textContaining('gfx1010'), findsOneWidget);
      expect(find.text('Open ComfyUI'), findsNothing);
    });

    for (final size in const [Size(1100, 800), Size(420, 800)]) {
      testWidgets('download, create and running states at $size',
          (tester) async {
        studio.phase.value = StudioPhase.stopped;
        await show(tester, size);
        expect(find.text('Open ComfyUI'), findsOneWidget);
        expect(find.text('Download model'), findsOneWidget);

        studio.installed.add(StudioModel.flux);
        await tester.pump();
        expect(find.text('Create'), findsOneWidget);
        expect(find.text('Landscape'), findsOneWidget);

        studio.generating.value = true;
        studio.status.value = 'Painting';
        studio.progress.value = 0.5;
        await tester.pump();
        expect(find.text('Painting'), findsOneWidget);
        expect(find.text('Cancel'), findsOneWidget);
        expect(find.text('Create'), findsNothing);

        studio.generating.value = false;
        await tester.pump();
        await tester.tap(find.text('3D object'));
        await tester.pumpAndSettle();
        expect(find.textContaining('non-commercial'), findsOneWidget);
        expect(find.text('Download model'), findsOneWidget);
      });
    }

    testWidgets('an empty prompt is explained', (tester) async {
      studio.phase.value = StudioPhase.ready;
      studio.installed.add(StudioModel.flux);
      await show(tester, const Size(1100, 800));
      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();
      expect(find.text('Describe the picture first.'), findsOneWidget);
    });
  });
}
