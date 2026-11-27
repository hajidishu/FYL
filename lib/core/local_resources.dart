import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

import 'community_models.dart';
import 'file_transaction.dart';
import 'models.dart';
import 'network.dart';
import 'pack_import.dart' show ensurePackParents;
import 'resource_packs.dart';

class LocalResource {
  final String name;
  final String description;
  final int? bytes;

  const LocalResource(this.name, {this.description = '', this.bytes});
}

Future<String> localResourceDirectory(
  GameInstance instance,
  ContentKind kind, {
  String? world,
}) async {
  final root = p.normalize(p.absolute(instance.root));
  final rootType = await FileSystemEntity.type(root, followLinks: false);
  if (rootType != FileSystemEntityType.directory &&
      rootType != FileSystemEntityType.notFound) {
    throw const FormatException('游戏目录不能是符号链接。');
  }
  if (kind == ContentKind.datapack) {
    final saves = p.join(
      p.normalize(p.absolute(instance.gameDirectory)),
      'saves',
    );
    if (world == null) throw const FormatException('请选择资源类型及存档。');
    world = p.normalize(p.absolute(world));
    if (!p.equals(p.dirname(world), saves)) {
      throw const FormatException('请选择资源类型及存档。');
    }
    final marker = p.join(world, 'level.dat');
    await ensurePackParents(root, marker, createParents: false);
    if (await FileSystemEntity.type(marker, followLinks: false) !=
        FileSystemEntityType.file) {
      throw StateError('此存档已不存在，请刷新列表。');
    }
  }
  final directory = p.normalize(
    p.absolute(resourceDirectory(instance, kind, world: world)),
  );
  if (!p.isWithin(root, directory)) {
    throw const FormatException('资源目录无效。');
  }
  await ensurePackParents(root, directory, createParents: false);
  final type = await FileSystemEntity.type(directory, followLinks: false);
  if (type != FileSystemEntityType.directory &&
      type != FileSystemEntityType.notFound) {
    throw const FormatException('资源目录无效。');
  }
  return directory;
}

Future<List<LocalResource>> scanLocalResources(
  String directory,
  ContentKind kind,
) => Isolate.run(() {
  final folder = Directory(directory);
  if (!folder.existsSync()) return <LocalResource>[];
  final result = <LocalResource>[];
  for (final entry in folder.listSync(followLinks: false)) {
    final name = p.basename(entry.path);
    if (entry is File && name.toLowerCase().endsWith('.zip')) {
      final stat = entry.statSync();
      if (stat.type != FileSystemEntityType.file) continue;
      result.add(
        LocalResource(
          name,
          description: _readDescription(entry, kind),
          bytes: stat.size,
        ),
      );
    } else if (entry is Directory && _isPackFolder(entry.path, kind)) {
      result.add(
        LocalResource(name, description: _readDescription(entry, kind)),
      );
    }
  }
  result.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  return result;
});

bool _isPackFolder(String path, ContentKind kind) => kind == ContentKind.shader
    ? FileSystemEntity.typeSync(p.join(path, 'shaders'), followLinks: false) ==
          FileSystemEntityType.directory
    : FileSystemEntity.typeSync(
            p.join(path, 'pack.mcmeta'),
            followLinks: false,
          ) ==
          FileSystemEntityType.file;

String _readDescription(FileSystemEntity resource, ContentKind kind) {
  if (kind == ContentKind.shader) return '';
  const limit = 64 * 1024;
  try {
    List<int> metadata;
    if (resource is Directory) {
      final file = File(p.join(resource.path, 'pack.mcmeta')).openSync();
      try {
        metadata = file.readSync(limit + 1);
      } finally {
        file.closeSync();
      }
    } else {
      final input = InputFileStream(resource.path);
      try {
        final zip = ZipDirectory()..read(input);
        final header = zip.fileHeaders
            .where((header) => header.filename == 'pack.mcmeta')
            .firstOrNull;
        final entry = header?.file;
        if (entry == null ||
            entry.filename != 'pack.mcmeta' ||
            (header!.externalFileAttributes >> 16) & 0xf000 == 0xa000 ||
            entry.uncompressedSize > limit) {
          return '';
        }
        metadata = entry.getStream().toUint8List();
      } finally {
        input.closeSync();
      }
    }
    if (metadata.length > limit) return '';
    final json = jsonDecode(utf8.decode(metadata));
    final pack = json is Map ? json['pack'] : null;
    final description = pack is Map ? pack['description'] : null;
    return _plainText(description).replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
  } catch (_) {
    // The filename remains available if metadata is missing or malformed.
    return '';
  }
}

String _plainText(Object? value, [int depth = 0]) {
  if (depth > 12) return '';
  if (value is String) return value;
  if (value is List) {
    return value.map((part) => _plainText(part, depth + 1)).join();
  }
  if (value is Map) {
    final text = value['text'] is String ? value['text'] as String : '';
    return text + _plainText(value['extra'], depth + 1);
  }
  return '';
}

Future<void> importLocalResources(
  GameInstance instance,
  ContentKind kind,
  List<String> paths, {
  String? world,
}) async {
  final directory = await localResourceDirectory(instance, kind, world: world);
  final copies = <(String, String)>[];
  final names = <String>{};
  for (final path in paths) {
    final name = p.basename(path);
    if (!name.toLowerCase().endsWith('.zip') ||
        contentFileName(name) != name ||
        !names.add(name.toLowerCase()) ||
        await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file) {
      throw const FormatException('请选择名称不同的 ZIP 文件。');
    }
    final target = safeJoin(directory, name);
    if (await FileSystemEntity.type(target, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw StateError('已存在：$name');
    }
    await validateResourceArchive(path, kind);
    copies.add((path, target));
  }
  await publishFiles(
    instance.root,
    copies,
    CancellationToken(),
    replaceExisting: false,
  );
}

Future<String> trashLocalResource(
  GameInstance instance,
  ContentKind kind,
  String name, {
  String? world,
}) async {
  final directory = await localResourceDirectory(instance, kind, world: world);
  final source = p.normalize(p.join(directory, name));
  if (name != p.basename(name) || !p.equals(p.dirname(source), directory)) {
    throw const FormatException('资源文件位置已变化，请刷新列表。');
  }
  final type = await FileSystemEntity.type(source, followLinks: false);
  final FileSystemEntity resource;
  if (type == FileSystemEntityType.file &&
      name.toLowerCase().endsWith('.zip')) {
    resource = File(source);
  } else if (type == FileSystemEntityType.directory &&
      _isPackFolder(source, kind)) {
    resource = Directory(source);
  } else {
    throw const FormatException('资源文件位置已变化，请刷新列表。');
  }
  final trash = p.normalize(
    p.absolute(p.join(instance.launcherDirectory, 'resource-trash')),
  );
  final root = p.normalize(p.absolute(instance.root));
  await ensurePackParents(root, p.join(trash, 'placeholder'));
  final destination = await Directory(trash).createTemp('pack-');
  await resource.rename(p.join(destination.path, name));
  return destination.path;
}
