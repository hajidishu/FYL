import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'models.dart';
import 'world_metadata.dart';

part 'world_backups.dart';

class World {
  final String path;
  final Map<String, Object> data;
  final int size;
  final String? icon;
  World(this.path, this.data, this.size, this.icon);
  String get folder => p.basename(path);
  String get name => data['Data/LevelName']?.toString() ?? folder;
  int get lastPlayed => data['Data/LastPlayed'] as int? ?? 0;
  String? get version => data['Data/Version/Name']?.toString();
}

FileSystemEntityType _type(String path) =>
    FileSystemEntity.typeSync(path, followLinks: false);
bool _missing(String path) => _type(path) == FileSystemEntityType.notFound;
void _directory(String path, {bool create = false}) {
  if (create && _missing(path)) Directory(path).createSync(recursive: true);
  if (_type(path) != FileSystemEntityType.directory) {
    throw FileSystemException('Folder', path);
  }
}

bool _regular(String path) => _type(path) == FileSystemEntityType.file;
bool _world(String path) =>
    _regular(p.join(path, 'level.dat')) ||
    _regular(p.join(path, 'level.dat_old'));

Future<T> _locked<T>(String path, Future<T> Function() run) async {
  _directory(path);
  if (!_world(path)) throw const FormatException('level.dat');
  final lock = File(p.join(path, 'session.lock'));
  if (!_missing(lock.path) && !_regular(lock.path)) {
    throw FileSystemException('session.lock', path);
  }
  final file = await lock.open(mode: FileMode.append);
  try {
    try {
      await file.lock(FileLock.exclusive);
    } on FileSystemException {
      throw StateError('存档正在使用中');
    }
    return await run();
  } finally {
    await file.close();
  }
}

Iterable<File> _files(String path) sync* {
  for (final entry in Directory(
    path,
  ).listSync(recursive: true, followLinks: false)) {
    if (entry is Directory) continue;
    if (entry is! File || !_regular(entry.path)) {
      throw FileSystemException('Link', entry.path);
    }
    if (!p.equals(entry.path, p.join(path, 'session.lock'))) yield entry;
  }
}

String _available(String parent, String name) {
  var path = p.join(parent, name);
  for (var i = 2; !_missing(path); i++) {
    path = p.join(parent, '$name ($i)');
  }
  return path;
}

class WorldStore {
  final String game;
  WorldStore(this.game);
  String get saves => p.join(game, 'saves');
  String get trash => p.join(game, '.fyl-world-trash');
  void check(String path, {bool deleted = false}) {
    final parent = deleted ? trash : saves;
    _directory(parent);
    if (!p.equals(p.dirname(path), parent) || p.normalize(path) != path) {
      throw FormatException(path);
    }
    _directory(path);
  }

  Future<List<World>> scan({bool deleted = false}) => Isolate.run(() async {
    final root = deleted ? trash : saves;
    if (_missing(root)) return <World>[];
    _directory(root);
    final result = <World>[];
    for (final dir in Directory(
      root,
    ).listSync(followLinks: false).whereType<Directory>()) {
      if (!_world(dir.path)) continue;
      final file = p.join(dir.path, 'level.dat');
      var data = <String, Object>{};
      try {
        if (_regular(file)) {
          data = (await WorldMetadata.read(File(file))).values;
        }
      } on Exception {
        /* A damaged world can still be exported. */
      }
      var size = 0;
      String? icon;
      try {
        final image = p.join(dir.path, 'icon.png');
        if (_regular(image) && File(image).lengthSync() < 2097152) icon = image;
        for (final f in _files(dir.path)) {
          size += f.lengthSync();
        }
      } on FileSystemException {
        size = -1;
      }
      result.add(World(dir.path, data, size, icon));
    }
    return result..sort((a, b) => b.lastPlayed.compareTo(a.lastPlayed));
  });

  Future<void> rename(String path, String name) async {
    check(path);
    await _locked(path, () async {
      final file = File(p.join(path, 'level.dat'));
      if (!_regular(file.path)) throw const FormatException('level.dat');
      final bytes = (await WorldMetadata.read(file)).renamed(name.trim());
      final tmp = await Directory(path).createTemp('.rename-');
      try {
        final next = await File(
          p.join(tmp.path, 'level.dat'),
        ).writeAsBytes(bytes, flush: true);
        await WorldMetadata.read(next);
        await next.rename(file.path);
      } finally {
        await tmp.delete(recursive: true);
      }
    });
  }

  Future<void> move(String path, {bool restore = false}) async {
    check(path, deleted: restore);
    final parent = restore ? saves : trash;
    _directory(parent, create: true);
    final dest = _available(parent, p.basename(path));
    // Windows cannot move a directory while session.lock is open.
    await _locked(path, () async {});
    Directory(path).renameSync(dest);
  }

  Future<void> export(String path, String target) async {
    check(path);
    if (!_missing(target) || p.isWithin(path, target)) {
      throw FileSystemException('ZIP', target);
    }
    await _locked(path, () async {
      final temp = await Directory(p.dirname(target)).createTemp('.export-');
      try {
        final zip = File(p.join(temp.path, 'world.zip'));
        final encoder = ZipFileEncoder()..create(zip.path);
        try {
          for (final f in _files(path)) {
            encoder.addFileSync(
              f,
              p.relative(f.path, from: path).replaceAll(p.separator, '/'),
            );
          }
        } finally {
          encoder.closeSync();
        }
        if (!_missing(target)) throw FileSystemException('ZIP', target);
        await zip.rename(target);
      } finally {
        await temp.delete(recursive: true);
      }
    });
  }

  Future<String> import(String source, {String? folder}) async {
    final dir = _type(source) == FileSystemEntityType.directory;
    if (dir && (p.equals(source, game) || p.isWithin(source, game))) {
      throw FormatException(source);
    }
    _directory(saves, create: true);
    final stage = await Directory(game).createTemp('.world-');
    try {
      if (dir) {
        await _locked(source, () async {
          for (final f in _files(source)) {
            final out = File(
              p.join(stage.path, p.relative(f.path, from: source)),
            );
            out.parent.createSync(recursive: true);
            f.copySync(out.path);
          }
        });
      } else {
        if (!_regular(source)) throw FormatException(source);
        await _unzip(source, stage.path);
      }
      if (!_world(stage.path)) throw const FormatException('level.dat');
      final name =
          folder ??
          (dir ? p.basename(source) : p.basenameWithoutExtension(source));
      final dest = _available(
        saves,
        validateVersionName(name) == null ? name : 'World',
      );
      await stage.rename(dest);
      return dest;
    } finally {
      if (await stage.exists()) await stage.delete(recursive: true);
    }
  }
}

Future<void> _unzip(String source, String stage) async {
  final input = InputFileStream(source);
  try {
    final archive = ZipDecoder().decodeStream(input);
    final roots = archive
        .where(
          (a) =>
              a.isFile &&
              ['level.dat', 'level.dat_old'].contains(p.posix.basename(a.name)),
        )
        .map((a) => a.name.substring(0, a.name.lastIndexOf('/') + 1))
        .toSet();
    if (roots.length != 1) throw const FormatException('level.dat');
    final root = roots.single;
    final needed = archive
        .where((e) => e.isFile && e.name.startsWith(root))
        .fold<int>(0, (sum, e) => sum + e.size);
    if (needed < 0 || needed > _freeBytes(stage)) throw StateError('磁盘空间不足');
    for (final entry in archive) {
      if (!entry.isFile || !entry.name.startsWith(root)) continue;
      final rel = entry.name.substring(root.length);
      if (rel == 'session.lock') continue;
      if (entry.isSymbolicLink ||
          rel.contains('\\') ||
          rel.contains(':') ||
          rel
              .split('/')
              .any(
                (s) =>
                    s.isEmpty ||
                    s == '.' ||
                    s == '..' ||
                    s.endsWith('.') ||
                    s.endsWith(' '),
              )) {
        throw FormatException(rel);
      }
      final file = File(safeJoin(stage, rel));
      file.parent.createSync(recursive: true);
      file.createSync(exclusive: true);
      final out = OutputFileStream(file.path);
      try {
        entry.writeContent(out);
      } finally {
        out.closeSync();
      }
      final crc = await file.openRead().fold<int>(0, (v, b) => getCrc32(b, v));
      if (file.lengthSync() != entry.size || crc != entry.crc32) {
        throw FormatException('CRC: $rel');
      }
    }
  } finally {
    input.closeSync();
  }
}
