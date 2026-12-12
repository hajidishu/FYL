part of 'worlds.dart';

enum BackupTiming { off, before, after, daily }

class BackupSettings {
  final BackupTiming timing;
  final int keep;
  final String directory;
  final bool beforeUpgrade;
  const BackupSettings({
    this.timing = BackupTiming.off,
    this.keep = 5,
    this.directory = '',
    this.beforeUpgrade = true,
  });
  factory BackupSettings.fromJson(Object? value) {
    if (value is! Map) return const BackupSettings();
    final dir = value['directory'];
    final count = value['keep'];
    return BackupSettings(
      timing:
          BackupTiming.values
              .where((t) => t.name == value['timing'])
              .firstOrNull ??
          BackupTiming.off,
      keep: count is int ? count.clamp(1, 100) : 5,
      directory: dir is String && p.isAbsolute(dir) ? p.normalize(dir) : '',
      beforeUpgrade: value['beforeUpgrade'] != false,
    );
  }
  Json toJson() => {
    'timing': timing.name,
    'keep': keep,
    'directory': directory,
    'beforeUpgrade': beforeUpgrade,
  };
  String root(String support) =>
      directory.isEmpty ? p.join(support, 'backups') : directory;
}

int _freeBytes(String path) {
  if (Platform.isWindows) {
    final free = DynamicLibrary.open('kernel32.dll')
        .lookupFunction<
          Int32 Function(
            Pointer<Utf16>,
            Pointer<Uint64>,
            Pointer<Uint64>,
            Pointer<Uint64>,
          ),
          int Function(
            Pointer<Utf16>,
            Pointer<Uint64>,
            Pointer<Uint64>,
            Pointer<Uint64>,
          )
        >('GetDiskFreeSpaceExW');
    return using((arena) {
      final result = arena<Uint64>();
      if (free(
            path.toNativeUtf16(allocator: arena),
            result,
            nullptr,
            nullptr,
          ) ==
          0) {
        throw FileSystemException('GetDiskFreeSpaceExW', path);
      }
      return result.value;
    });
  }
  final df = Process.runSync(
    '/bin/df',
    ['-Pk', path],
    environment: {'LC_ALL': 'C'},
  );
  if (df.exitCode != 0) throw FileSystemException('df', path);
  return int.parse(
        (df.stdout as String).trim().split('\n').last.split(RegExp(r'\s+'))[3],
      ) *
      1024;
}

class WorldBackup {
  final String directory, folder, name, note, origin, digest;
  final int date, size;
  final bool automatic;
  String get zip => p.join(directory, 'world.zip');
  WorldBackup(
    this.directory,
    this.folder,
    this.name,
    this.note,
    this.origin,
    this.digest,
    this.date,
    this.size,
    this.automatic,
  );
}

Future<String> _hash(String file) async =>
    (await sha256.bind(File(file).openRead()).first).toString();

class WorldBackups {
  Future<void> automatic(
    int keep, {
    bool daily = false,
    bool upgrade = false,
  }) => Isolate.run(() async {
    final worlds = await store.scan();
    if (worlds.isEmpty) return;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
    final history = list();
    for (final w in worlds) {
      final older = history.where(
        (b) => b.automatic && b.origin == origin && b.folder == w.folder,
      );
      if (daily && older.any((b) => b.date >= today)) continue;
      await create(w, upgrade ? '整合包升级前备份' : '', automatic: true);
      for (final old in older.skip(keep - 1)) {
        await remove(old);
      }
    }
  });

  Future<void> repair(World w) async {
    store.check(w.path);
    final old = File(p.join(w.path, 'level.dat_old'));
    if (!_regular(old.path)) throw const FormatException('level.dat_old');
    await WorldMetadata.read(old);
    await create(w, '修复前备份');
    await _locked(w.path, () async {
      final dest = p.join(w.path, 'level.dat');
      if (!_missing(dest) && !_regular(dest)) throw FormatException(dest);
      final tmp = await Directory(w.path).createTemp('.repair-');
      try {
        final file = await old.copy(p.join(tmp.path, 'level.dat'));
        await WorldMetadata.read(file);
        await file.rename(dest);
      } finally {
        await tmp.delete(recursive: true);
      }
    });
  }

  final WorldStore store;
  final String root;
  WorldBackups(this.store, this.root);
  String get origin =>
      sha256.convert(utf8.encode(p.normalize(store.game))).toString();
  List<WorldBackup> list() {
    if (_missing(root)) return [];
    _directory(root);
    final entries = <WorldBackup>[];
    for (final dir in Directory(
      root,
    ).listSync(followLinks: false).whereType<Directory>()) {
      if (!p.basename(dir.path).startsWith('world-')) continue;
      final meta = p.join(dir.path, 'backup.json'),
          zip = p.join(dir.path, 'world.zip');
      if (!_regular(meta) || !_regular(zip)) continue;
      try {
        final m = jsonDecode(File(meta).readAsStringSync()) as Map;
        entries.add(
          WorldBackup(
            dir.path,
            m['folder'],
            m['name'],
            m['note'],
            m['origin'],
            m['digest'],
            m['date'],
            File(zip).lengthSync(),
            m['automatic'],
          ),
        );
      } on Object {
        continue;
      }
    }
    return entries..sort((a, b) => b.date.compareTo(a.date));
  }

  Future<void> create(
    World world,
    String note, {
    bool automatic = false,
  }) async {
    if (p.equals(store.saves, root) || p.isWithin(store.saves, root)) {
      throw FormatException(root);
    }
    _directory(root, create: true);
    final staging = await Directory(root).createTemp('.pending-');
    try {
      final zip = p.join(staging.path, 'world.zip');
      await store.export(world.path, zip);
      final date = DateTime.now().millisecondsSinceEpoch;
      await File(p.join(staging.path, 'backup.json')).writeAsString(
        jsonEncode({
          'folder': world.folder,
          'name': world.name,
          'note': note,
          'origin': origin,
          'digest': await _hash(zip),
          'date': date,
          'automatic': automatic,
        }),
        flush: true,
      );
      await staging.rename(
        p.join(root, 'world-$date-${p.basename(staging.path)}'),
      );
    } finally {
      if (await staging.exists()) await staging.delete(recursive: true);
    }
  }

  void _check(WorldBackup backup) {
    _directory(root);
    _directory(backup.directory);
    if (!p.equals(p.dirname(backup.directory), root) ||
        !p.basename(backup.directory).startsWith('world-') ||
        !_regular(backup.zip)) {
      throw FormatException(backup.directory);
    }
  }

  Future<void> remove(WorldBackup backup) async {
    _check(backup);
    await File(backup.zip).delete();
    await File(p.join(backup.directory, 'backup.json')).delete();
    await Directory(backup.directory).delete();
  }

  Future<void> export(WorldBackup backup, String target) async {
    _check(backup);
    if (!_missing(target)) throw FileSystemException('ZIP', target);
    await File(backup.zip).copy(target);
  }

  Future<void> restore(WorldBackup backup, {bool overwrite = false}) async {
    _check(backup);
    if (await _hash(backup.zip) != backup.digest) throw StateError('备份校验失败');
    if (!overwrite) {
      await store.import(backup.zip, folder: backup.folder);
      return;
    }
    if (backup.origin != origin) throw FormatException(backup.folder);
    final world = (await store.scan()).singleWhere(
      (w) => w.folder == backup.folder,
    );
    final stage = await Directory(store.game).createTemp('.restore-');
    try {
      await _unzip(backup.zip, stage.path);
      await WorldMetadata.read(File(p.join(stage.path, 'level.dat')));
      await create(world, '覆盖前备份');
      _directory(store.trash, create: true);
      final old = _available(store.trash, world.folder);
      await _locked(world.path, () async {});
      Directory(world.path).renameSync(old);
      try {
        stage.renameSync(world.path);
      } catch (_) {
        if (_missing(world.path)) Directory(old).renameSync(world.path);
        rethrow;
      }
    } finally {
      if (await stage.exists()) await stage.delete(recursive: true);
    }
  }
}
