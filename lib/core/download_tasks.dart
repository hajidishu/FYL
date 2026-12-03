import 'dart:io';

import 'package:path/path.dart' as p;

import 'models.dart';
import 'pack_import.dart' show ensurePackParents;

bool validDownloadTaskId(String id) => RegExp(r'^\d{1,24}$').hasMatch(id);

Json downloadSettingsJson(LauncherSettings settings) => {
  'gameRoot': settings.gameRoot,
  'isolateVersions': settings.isolateVersions,
  'automaticJava': settings.automaticJava,
  'javaPath': settings.javaPath,
  'parallelDownloads': settings.parallelDownloads,
  'downloadRetries': settings.downloadRetries,
  'timeoutSeconds': settings.timeoutSeconds,
  'verifyDownloads': settings.verifyDownloads,
  'downloadSource': settings.downloadSource.name,
  'autoChinese': settings.autoChinese,
};

String downloadTaskDirectory(String support, String id) {
  if (!validDownloadTaskId(id)) throw const FormatException('下载任务记录无效。');
  return safeJoin(support, 'cache/resumable-downloads/$id');
}

Future<String> prepareDownloadTaskDirectory(String support, String id) async {
  final directory = downloadTaskDirectory(support, id);
  if (await FileSystemEntity.type(support, followLinks: false) ==
      FileSystemEntityType.link) {
    throw const FormatException('下载任务记录无效。');
  }
  await ensurePackParents(support, p.join(directory, 'partial'));
  return directory;
}

Future<void> deleteDownloadTaskDirectory(String support, String id) async {
  final directory = downloadTaskDirectory(support, id);
  await ensurePackParents(support, directory, createParents: false);
  if (await FileSystemEntity.type(directory, followLinks: false) ==
      FileSystemEntityType.directory) {
    await Directory(directory).delete(recursive: true);
  }
}

const downloadOwnerFile = '.fyl-download-owner';

Future<void> retainInterruptedVersion(
  String root,
  String name,
  String taskId,
) async {
  final version = safeJoin(p.join(root, 'versions'), name);
  final marker = File(p.join(version, downloadOwnerFile));
  await ensurePackParents(root, marker.path, createParents: false);
  if (await FileSystemEntity.type(marker.path, followLinks: false) !=
          FileSystemEntityType.file ||
      await marker.length() > 24 ||
      await marker.readAsString() != taskId) {
    return;
  }
  final trash = p.join(root, '.fyl-trash');
  await ensurePackParents(root, p.join(trash, 'placeholder'));
  final container = await Directory(trash).createTemp('download-$taskId-');
  await Directory(version).rename(p.join(container.path, name));
}
