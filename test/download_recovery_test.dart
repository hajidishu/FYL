import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:free_your_launcher/core/community_catalog.dart';
import 'package:free_your_launcher/core/community_models.dart';
import 'package:free_your_launcher/core/controller.dart';
import 'package:free_your_launcher/core/download_tasks.dart';
import 'package:free_your_launcher/core/models.dart';
import 'package:free_your_launcher/core/network.dart';
import 'package:path/path.dart' as p;

class _ResourceCatalog extends CommunityCatalog {
  final ContentProject fixture;
  final ContentVersion release;
  _ResourceCatalog(super.settings, this.fixture, this.release)
    : super(network: OfficialNetwork(settings, allowLocalhost: true));

  @override
  Future<ContentProject> project(
    ContentSource source,
    String id,
    ContentKind kind,
    CancellationToken token,
  ) async => fixture;

  @override
  Future<ContentVersion> version(
    ContentSource source,
    String projectId,
    String versionId,
    CancellationToken token,
  ) async => release;
}

void main() {
  test(
    'closing and reopening continues the same resource installation',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'fyl-download-reopen-',
      );
      addTearDown(() => root.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final bytes = ZipEncoder().encode(
        Archive()..addFile(ArchiveFile.string('shaders/demo.fsh', 'fragment')),
      );
      final offset = bytes.length ~/ 2;
      final ranges = <String?>[];
      server.listen((request) async {
        ranges.add(request.headers.value(HttpHeaders.rangeHeader));
        final response = request.response..bufferOutput = false;
        if (ranges.length == 1) {
          response.contentLength = bytes.length;
          response.add(bytes.sublist(0, offset));
          await response.flush();
          return;
        }
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $offset-${bytes.length - 1}/${bytes.length}',
        );
        response.add(bytes.sublist(offset));
        await response.close();
      });
      const project = ContentProject(
        source: ContentSource.modrinth,
        kind: ContentKind.shader,
        id: 'example',
        slug: 'example',
        name: 'Example Shader',
        summary: '',
        author: '',
        website: '',
      );
      final release = ContentVersion(
        source: project.source,
        projectId: project.id,
        id: 'release',
        name: 'Release',
        number: '1',
        published: DateTime.utc(2024),
        gameVersions: const ['1.21.1'],
        files: [
          ContentFile(
            name: 'example.zip',
            projectId: project.id,
            id: 'release',
            urls: ['http://127.0.0.1:${server.port}/example.zip'],
            size: bytes.length,
            hashes: {'sha512': sha512.convert(bytes).toString()},
          ),
        ],
      );
      LauncherController launcher() => LauncherController(
        supportDirectory: root.path,
        platform: const HostPlatform('windows', 'x86_64'),
        communityCatalogFactory: (settings) =>
            _ResourceCatalog(settings, project, release),
      );
      final first = launcher();
      await first.initialize();
      final game = GameInstance(
        id: 'game',
        name: 'Existing',
        version: '1.21.1',
        root: root.path,
        javaMajor: 21,
        isolated: true,
      );
      first.instances.add(game);
      final destination = p.join(
        game.gameDirectory,
        'shaderpacks',
        'example.zip',
      );
      final downloading = first.content.installResource(
        project,
        release,
        game,
        destination,
      );
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while ((first.content.tasks.firstOrNull?.bytes ?? 0) < offset) {
        if (DateTime.now().isAfter(deadline)) {
          fail('Download did not reach the pause point');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await first.stopActiveTasks().timeout(const Duration(seconds: 5));
      final paused = await downloading;
      expect(paused.state, ContentTaskState.paused);
      await first.flush();
      first.dispose();
      final reopened = launcher();
      addTearDown(reopened.dispose);
      await reopened.initialize();
      final task = reopened.content.tasks.single;
      expect(task.id, paused.id);
      expect(task.state, ContentTaskState.paused);
      await reopened.content.retry(task);
      expect(task.state, ContentTaskState.completed, reason: task.error);
      expect(await File(destination).readAsBytes(), bytes);
      expect(task.cachedBytes, offset);
      expect(task.bytes, bytes.length - offset);
      expect(ranges, [null, 'bytes=$offset-']);
      expect(reopened.content.pendingDownloads, isEmpty);
    },
  );

  test(
    'unfinished downloads restore paused and discarding removes only their cache',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'fyl-download-recovery-',
      );
      addTearDown(() => root.delete(recursive: true));
      final game = GameInstance(
        id: 'game',
        name: 'Existing',
        version: '1.21.1',
        root: root.path,
        javaMajor: 21,
        isolated: true,
      );
      const gameDownloadId = '100001';
      const modDownloadId = '100002';
      final cache = await prepareDownloadTaskDirectory(
        root.path,
        modDownloadId,
      );
      await File(p.join(cache, 'download.part')).writeAsString('partial');
      final unrelated = await File(
        p.join(root.path, 'keep.zip'),
      ).writeAsString('original');
      final config = File(p.join(root.path, 'launcher.json'));
      await config.writeAsString(
        jsonEncode({
          'settings': LauncherSettings(gameRoot: root.path).toJson(),
          'instances': [game.toJson()],
          'pendingDownloads': [
            {
              'id': gameDownloadId,
              'type': 'game',
              'name': 'New Game',
              'settings': {'gameRoot': root.path},
              'options': <String, Object>{},
              'version': {
                'id': '1.21.1',
                'type': 'release',
                'url': 'https://piston-meta.mojang.com/version.json',
                'releaseTime': '2024-01-01T00:00:00Z',
              },
            },
            {
              'id': modDownloadId,
              'type': 'resource',
              'title': 'Example Mod',
              'kind': 'mod',
              'source': 'modrinth',
              'projectId': 'project',
              'releaseId': 'release',
              'targetId': game.id,
              'gameDirectory': game.gameDirectory,
              'minecraft': game.version,
              'destination': p.join(game.gameDirectory, 'mods', 'example.jar'),
              'dependencies': true,
            },
          ],
        }),
      );
      final controller = LauncherController(
        supportDirectory: root.path,
        platform: const HostPlatform('windows', 'x86_64'),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(controller.tasks.single.status, TaskStatus.paused);
      final mod = controller.content.tasks.single;
      expect(mod.state, ContentTaskState.paused);
      expect(controller.installing, isFalse);
      expect(await Directory(cache).exists(), isTrue);
      await controller.content.cancel(mod);
      expect(await Directory(cache).exists(), isFalse);
      expect(await unrelated.readAsString(), 'original');
      final saved = jsonDecode(await config.readAsString()) as Json;
      expect((saved['pendingDownloads'] as List).single['id'], gameDownloadId);
    },
  );
}
