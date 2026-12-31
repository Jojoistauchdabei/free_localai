import 'dart:io';

import 'package:privatelm/services/model_finder.dart';
import 'package:flutter_test/flutter_test.dart';

const gb = 1000 * 1000 * 1000;

void main() {
  late Directory temp;
  late String disk;
  late String cache;

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('model_finder_');
    temp = Directory(await dir.resolveSymbolicLinks());
    disk = '${temp.path}/disk';
    cache = '${temp.path}/app/found.json';
    await Directory(disk).create();
  });
  tearDown(() => temp.delete(recursive: true));

  // Sparse files: the size counts, no space is used.
  Future<void> put(String path, [int size = 2 * gb]) async {
    final file = await File('$disk/$path').create(recursive: true);
    final raf = await file.open(mode: FileMode.write);
    await raf.truncate(size);
    await raf.close();
  }

  ModelFinder finder(
          {List<SearchDrive>? drives, String? own, bool find = true}) =>
      ModelFinder(
        cachePath: cache,
        ownModelsDir: own,
        useFind: find,
        listDrives: () async => drives ?? [SearchDrive(disk, 'NAS')],
      );

  // The isolate walk is the Windows way; it must find the same.
  for (final find in [true, false]) {
    group(find ? 'find' : 'isolate', () {
      test('finds big .gguf files only and skips junk folders', () async {
        await put('Models/A model [x].GGUF');
        await put('top.gguf');
        await put('small.gguf', gb);
        await put('big.bin');
        await put('.git/a.gguf');
        await put('node_modules/b.gguf');
        await put('.Trash-1000/files/c.gguf');
        await put('.cache/thumbs/d.gguf');
        await put('.cache/huggingface/hub/e.gguf');
        await put('mounted/f.gguf');
        final f = finder(find: find, drives: [
          SearchDrive(disk, 'NAS', skip: ['$disk/mounted'])
        ]);
        await f.scan();
        expect({
          for (final m in f.models) m.name: m.location
        }, {
          'A model [x].gguf': 'NAS · Models',
          'e.gguf': 'NAS · hub',
          'top.gguf': 'NAS',
        });
        expect(f.searching.value, isFalse);
        expect(f.results.single.finished, isTrue);
      });

      test('groups split files and marks missing parts', () async {
        await put('m/big-00001-of-00002.gguf', 10);
        await put('m/big-00002-of-00002.gguf', 3 * gb);
        await put('m/half-00002-of-00003.gguf');
        final f = finder(find: find);
        await f.scan();
        expect(f.models.length, 2);
        expect(f.models[0].path, '$disk/m/big-00001-of-00002.gguf');
        expect(f.models[0].size, 3 * gb + 10);
        expect(f.models[0].complete, isTrue);
        expect(f.models[0].partPaths.length, 2);
        expect(f.models[1].complete, isFalse);
      });

      test('symlinks and the own folder give no duplicates', () async {
        await put('real/m.gguf');
        await put('own/mine.gguf');
        await put('blobs/abc');
        await Link('$disk/a.gguf').create('$disk/real/m.gguf');
        await Link('$disk/hf.gguf').create('$disk/blobs/abc');
        await Link('$disk/broken.gguf').create('$disk/nothing');
        await Link('$disk/loop').create(disk);
        await Link('${temp.path}/own').create('$disk/own');
        await Link('$disk/mine too.gguf').create('$disk/own/mine.gguf');
        final f = finder(find: find, own: '${temp.path}/own');
        await f.scan();
        expect([for (final m in f.models) m.path],
            ['$disk/hf.gguf', '$disk/real/m.gguf']);
      });
    }, skip: Platform.isWindows && find);
  }

  test('side files go to the model they belong to', () async {
    await put('one/gemma-4-12b-it-Q4_K_M.gguf');
    await put('one/mmproj-F16.gguf', 1000);
    await put('two/gemma-4-12b-it-Q4_K_M.gguf');
    await put('two/Qwen4-8B-Q4_K_M.gguf');
    await put('two/mmproj-gemma-4-12b-it-bf16.gguf', 1000);
    await put('two/mmproj-F16.gguf', 1000);
    await put('ds/DeepSeek-V4.1-Flash-IQ4_NL.gguf');
    await put('ds/engram-deepseek-v4.1-flash-1214-iq4_nl.gguf', 5 * gb);
    await put('ds/DeepSeek-V4.1-Flash-DSpark-Q8_0.gguf', 5 * gb);
    final f = finder();
    await f.scan();
    FoundModel at(String path) =>
        f.models.singleWhere((m) => m.path == '$disk/$path');
    expect(f.models.length, 4);
    expect(at('one/gemma-4-12b-it-Q4_K_M.gguf').mmprojPath,
        '$disk/one/mmproj-F16.gguf');
    expect(at('two/gemma-4-12b-it-Q4_K_M.gguf').companions,
        ['$disk/two/mmproj-gemma-4-12b-it-bf16.gguf']);
    expect(at('two/Qwen4-8B-Q4_K_M.gguf').companions, isEmpty);
    final ds = at('ds/DeepSeek-V4.1-Flash-IQ4_NL.gguf');
    expect(ds.engramPath, contains('engram-'));
    expect(ds.drafterPath, contains('DSpark'));
  });

  test('equal names stay unique and stable across restarts', () async {
    await put('b/m.gguf');
    await finder().scan();
    await put('a/m.gguf');
    await put('own/m.gguf');
    final f = finder(own: '$disk/own');
    await f.scan();
    expect({
      for (final m in f.models) m.path: m.name
    }, {
      '$disk/b/m.gguf': 'm.gguf',
      '$disk/a/m.gguf': 'm (NAS · a).gguf',
    });
  });

  test('a missing drive keeps its models, a deleted file goes', () async {
    await put('x.gguf');
    await put('y.gguf');
    await finder().scan();

    final away = finder(drives: []);
    final lengths = <int>[];
    away.models.listen((m) => lengths.add(m.length));
    await away.scan();
    expect(lengths.toSet(), {2}, reason: 'the list is never empty in between');
    expect(away.models.map((m) => m.available), [false, false]);

    await File('$disk/x.gguf').delete();
    final back = finder();
    await back.scan();
    expect(back.models.single.name, 'y.gguf');
    expect(back.models.single.available, isTrue);
  });

  test('the automatic search leaves WebDAV alone, known models stay', () async {
    await put('local/a.gguf');
    await put('dav/b.gguf');
    final local = SearchDrive('$disk/local', 'Disk');
    final both = [
      local,
      SearchDrive('$disk/dav', 'School', network: true, internet: true)
    ];
    Map<String, bool> state(ModelFinder f) =>
        {for (final m in f.models) m.name: m.available};

    final first = finder(drives: both);
    await first.scan(automatic: true);
    expect(state(first), {'a.gguf': true});
    expect(first.results.single.drive.root, local.root);
    await first.scan();
    expect(state(first), {'a.gguf': true, 'b.gguf': true});

    // Gone from the server: only a search that asks it may notice.
    await File('$disk/dav/b.gguf').delete();
    final later = finder(drives: both);
    await later.scan(automatic: true);
    expect(state(later), {'a.gguf': true, 'b.gguf': true});

    final unmounted = finder(drives: [local]);
    await unmounted.scan(automatic: true);
    expect(state(unmounted), {'a.gguf': true, 'b.gguf': false});
    final back = finder(drives: both);
    await back.scan(automatic: true);
    expect(state(back), {'a.gguf': true, 'b.gguf': true});
    await back.scan();
    expect(state(back), {'a.gguf': true});
  });

  test('the time limit ends a search and keeps known models', () async {
    await put('x.gguf');
    await finder().scan();
    final f = ModelFinder(
        cachePath: cache,
        useFind: true,
        localLimit: Duration.zero,
        listDrives: () async => [SearchDrive(disk, 'NAS')]);
    await f.scan();
    expect(f.results.single.finished, isFalse);
    expect(f.models.single.available, isTrue);
  }, skip: Platform.isWindows);

  test('a damaged cache is ignored, a second scan joins the first', () async {
    await put('x.gguf');
    await File(cache).create(recursive: true);
    await File(cache).writeAsString('{"files": [{"path": 3');
    final f = finder();
    expect(identical(f.scan(), f.scan()), isTrue);
    await f.scan();
    expect(f.models.single.name, 'x.gguf');
  });

  test('mounts: nothing twice, no pseudo systems, network known', () {
    const info = '''
22 1 0:20 / /proc rw - proc proc rw
30 1 0:27 /@ / rw - btrfs /dev/nvme0n1p5 rw,subvol=/@
31 30 0:27 /@home /home rw - btrfs /dev/nvme0n1p5 rw
32 30 0:27 /@cache /var/cache rw - btrfs /dev/nvme0n1p5 rw
33 30 0:27 / /mnt/top rw - btrfs /dev/nvme0n1p5 rw
34 30 0:27 /@home/me/data /srv/bind rw - btrfs /dev/nvme0n1p5 rw
35 30 0:27 /@home /mnt/again rw - btrfs /dev/nvme0n1p5 rw
36 30 0:50 / /tmp rw - tmpfs tmpfs rw
37 30 8:1 / /run/media/me/My\\040Disk rw shared:1 master:2 - ext4 /dev/sda1 rw
47 30 0:71 / /mnt/dav2 rw - davfs https://dav.example/a rw
48 30 0:72 / /mnt/dav3 rw - fuse.davfs2 https://dav.example/b rw
38 30 0:60 / /mnt/nas rw - autofs systemd-1 rw
39 38 0:61 / /mnt/nas rw - cifs //nas/models rw
40 30 0:62 / /mnt/dav rw - fuse https://school.example/webdav rw
41 30 0:63 / /mnt/ssh rw - fuse.sshfs me@box:/data rw
42 30 0:64 / /mnt/nfs rw - nfs4 nas:/export rw
43 30 0:65 / /mnt/sleeping rw - autofs systemd-1 rw
44 30 7:1 / /snap/x/1 ro - squashfs /dev/loop1 ro
45 30 0:66 / /run/user/1000/doc rw - fuse.portal portal rw
46 30 0:70 / /var/lib/docker/x rw - ext4 /dev/sdb1 rw
''';
    final drives = drivesFromMountInfo(info, '/home/me');
    expect([
      for (final d in drives)
        if (d.internet) d.root
    ], [
      '/mnt/dav', '/mnt/dav2', '/mnt/dav3' //
    ]);
    final byRoot = {for (final d in drives) d.root: d};
    expect(drives.first.root, '/home/me');
    expect(byRoot.keys.toSet(), {
      '/home/me', '/', '/home', '/mnt/top', '/srv/bind', //
      '/run/media/me/My Disk', '/mnt/nas', '/mnt/dav', '/mnt/ssh', '/mnt/nfs',
      '/mnt/dav2', '/mnt/dav3',
    });
    expect(byRoot['/home/me']!.skip, ['/home/me/data']);
    expect(byRoot['/home']!.skip, containsAll(['/home/me']));
    expect(byRoot['/']!.skip,
        containsAll(['/home', '/mnt/sleeping', '/mnt/nas', '/var/cache']));
    expect(byRoot['/mnt/top']!.skip,
        containsAll(['/mnt/top/@', '/mnt/top/@home']));
    expect({
      for (final d in drives)
        if (d.network) d.root: d.device
    }, {
      '/mnt/nas': 'net:nas',
      '/mnt/nfs': 'net:nas',
      '/mnt/dav': 'net:school.example',
      '/mnt/dav2': 'net:dav.example',
      '/mnt/dav3': 'net:dav.example',
      '/mnt/ssh': 'net:box',
    });
    expect(byRoot['/']!.device, byRoot['/home']!.device);
    expect(byRoot['/run/media/me/My Disk']!.device, 'sda');
  });

  test('lists the shares of the file manager', () async {
    final dir = await Directory.systemTemp.createTemp('shares');
    addTearDown(() => dir.delete(recursive: true));
    await Directory('${dir.path}/smb-share:server=nas,share=a').create();
    expect(await listFolders(dir.path),
        ['${dir.path}/smb-share:server=nas,share=a']);
  }, skip: Platform.isWindows);

  test('file manager shares, macOS volumes and Windows letters', () {
    final share = gvfsDrive('/run/user/1/gvfs/smb-share:server=nas,share=llm')!;
    expect((share.label, share.network, share.device),
        ('llm on nas', true, 'net:nas'));
    expect(share.internet, isFalse);
    for (final kind in ['dav', 'davs']) {
      expect(gvfsDrive('/run/user/1/gvfs/$kind:host=x,ssl=true')!.internet,
          isTrue);
    }
    expect(gvfsDrive('/run/user/1/gvfs/mtp:host=Phone'), isNull);

    final mac = macVolumes('/dev/disk3s1 on / (apfs, local)\n'
        '/dev/disk5s1 on /Volumes/USB Stick (exfat, local)\n'
        '//me@nas/models on /Volumes/models (smbfs, nodev)\n'
        'https://x.example/dav/ on /Volumes/dav (webdav, nodev)\n');
    expect([
      for (final d in mac) (d.root, d.network, d.internet)
    ], [
      ('/Volumes/USB Stick', false, false),
      ('/Volumes/models', true, false),
      ('/Volumes/dav', true, true),
    ]);

    final win = windowsDrives(
        'C:\\|Fixed\r\nD:\\|CDRom\r\nE:\\|Removable\r\nZ:\\|Network\r\n',
        r'C:\Windows');
    expect([for (final d in win) (d.root, d.network)],
        [(r'C:\', false), (r'E:\', false), (r'Z:\', true)]);
  });
}
