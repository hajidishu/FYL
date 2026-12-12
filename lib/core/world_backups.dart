part of 'worlds.dart';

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
