import 'dart:io';
import 'dart:convert';
import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:free_your_launcher/core/worlds.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late WorldStore store;
  late String path;
  late File level;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('fyl-worlds');
    store = WorldStore(root.path);
    path = p.join(store.saves, 'one');
    await Directory(path).create(recursive: true);
    level = File(p.join(path, 'level.dat'));
    await level.writeAsBytes(
      gzip.encode([
        10,
        0,
        0,
        10,
        0,
        4,
        ...ascii.encode('Data'),
        8,
        0,
        9,
        ...ascii.encode('LevelName'),
        0,
        1,
        65,
        4,
        0,
        10,
        ...ascii.encode('RandomSeed'),
        ...List.filled(8, 255),
        9,
        0,
        3,
        77,
        111,
        100,
        3,
        0,
        0,
        0,
        1,
        0,
        0,
        0,
        2,
        0,
        0,
      ]),
    );
  });
  tearDown(() async => root.delete(recursive: true));
  test(
    'daily and retention policies keep manual backups and per-world history',
    () async {
      final b = WorldBackups(store, p.join(root.path, 'backups'));
      await b.create((await store.scan()).single, 'keep me');
      await store.import(path);
      await b.automatic(2, daily: true);
      await b.automatic(2, daily: true);
      expect(b.list().length, 3);
      await b.automatic(2);
      await b.automatic(2, upgrade: true);
      expect(b.list().length, 5);
      expect(b.list().where((x) => !x.automatic).single.note, 'keep me');
      expect(b.list().where((x) => x.note == '整合包升级前备份').length, 2);
      final policy = BackupSettings(
        timing: BackupTiming.after,
        directory: b.root,
        keep: 3,
        beforeUpgrade: false,
      );
      expect(
        BackupSettings.fromJson(policy.toJson()).toJson(),
        policy.toJson(),
      );
    },
  );
  test('repair uses valid old metadata and preserves damaged world', () async {
    final b = WorldBackups(store, p.join(root.path, 'backups'));
    await level.copy('${level.path}_old');
    await level.writeAsBytes([1]);
    await b.repair((await store.scan()).single);
    expect((await store.scan()).single.name, 'A');
    expect(b.list().single.automatic, false);
  });
  test(
    'restore verifies archive, keeps previous world and supports a new copy',
    () async {
      final b = WorldBackups(store, p.join(root.path, 'backups'));
      await b.create((await store.scan()).single, 'first');
      final backup = b.list().single;
      expect(backup.note, 'first');
      await store.rename(path, 'B');
      await b.restore(backup, overwrite: true);
      expect((await store.scan()).single.name, 'A');
      expect((await store.scan(deleted: true)).single.name, 'B');
      expect(b.list().length, 2);
      await b.restore(backup);
      expect((await store.scan()).length, 2);
      await File(backup.zip).writeAsString('broken');
      await expectLater(b.restore(backup, overwrite: true), throwsStateError);
      expect((await store.scan()).length, 2);
      await b.remove(backup);
      expect(b.list().length, 1);
    },
  );
  test(
    'NBT rename preserves unknown tags, negative seeds and UTF-16 pairs',
    () async {
      final before = gzip.decode(await level.readAsBytes());
      await store.rename(path, '你好😀');
      final world = (await store.scan()).single;
      expect(world.name, '你好😀');
      expect(world.data['Data/RandomSeed'], -1);
      await store.rename(path, 'A');
      expect(gzip.decode(await level.readAsBytes()), before);
    },
  );
  test(
    'copy, recycle, restore and ZIP import never replace another world',
    () async {
      final zip = p.join(root.path, 'one.zip');
      await store.export(path, zip);
      await store.import(path);
      await store.move(path);
      await store.import(zip);
      await store.move(
        (await store.scan(deleted: true)).single.path,
        restore: true,
      );
      expect((await store.scan()).map((w) => w.name), ['A', 'A', 'A']);
      expect(await store.scan(deleted: true), isEmpty);
    },
  );
  test(
    'nested ZIP strips wrapper and rejects traversal without publishing',
    () async {
      final zip = p.join(root.path, 'world.zip');
      void write(String key) {
        final a = Archive()
          ..addFile(ArchiveFile.bytes('map/level.dat', level.readAsBytesSync()))
          ..addFile(ArchiveFile.bytes(key, [1]));
        File(zip).writeAsBytesSync(ZipEncoder().encode(a));
      }

      write('map/region/1.mca');
      final dest = await store.import(zip);
      expect(File(p.join(dest, 'region', '1.mca')).existsSync(), true);
      write('map/../bad');
      await expectLater(store.import(zip), throwsFormatException);
      expect((await store.scan()).length, 2);
    },
  );
  test('damaged metadata does not block export or other saves', () async {
    await level.writeAsBytes([1, 2]);
    expect((await store.scan()).single.data, isEmpty);
    await store.export(path, p.join(root.path, 'broken.zip'));
  });
}
