import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:forui/forui.dart';
import 'package:path/path.dart' as p;

import '../core/community_models.dart';
import '../core/controller.dart';
import '../core/local_resources.dart';
import '../core/models.dart';
import '../core/resource_packs.dart';
import '../l10n/app_localizations.dart';
import 'byte_size.dart';
import 'scrolling.dart';
import 'theme.dart';

const _kinds = {
  ContentKind.resourcepack: FIcons.image,
  ContentKind.shader: FIcons.sun,
  ContentKind.datapack: FIcons.database,
};

typedef _Resources = ({
  List<String> worlds,
  String? world,
  String? directory,
  List<LocalResource> entries,
  Object? loadError,
});

class InstanceResources extends StatefulWidget {
  final LauncherController controller;
  final GameInstance instance;
  final String? initialWorld;

  const InstanceResources({
    required this.controller,
    required this.instance,
    this.initialWorld,
    super.key,
  });

  @override
  State<InstanceResources> createState() => _InstanceResourcesState();
}

class _InstanceResourcesState extends State<InstanceResources> {
  late ContentKind kind = widget.initialWorld == null
      ? ContentKind.resourcepack
      : ContentKind.datapack;
  late String? preferredWorld = widget.initialWorld;
  String query = '';
  bool working = false;
  String? error;
  late Future<_Resources> resources = _load();

  Future<_Resources> _load() async {
    final instance = widget.instance;
    final type = kind;
    final requested = preferredWorld;
    final worlds = type == ContentKind.datapack
        ? (await dataPackWorlds(instance)).map((world) => world.path).toList()
        : <String>[];
    final world = worlds.contains(requested) ? requested : worlds.firstOrNull;
    String? directory;
    var entries = const <LocalResource>[];
    Object? loadError;
    if (type != ContentKind.datapack || world != null) {
      try {
        directory = await localResourceDirectory(instance, type, world: world);
        entries = await scanLocalResources(directory, type);
      } catch (e) {
        directory = null;
        loadError = e;
      }
    }
    return (
      worlds: worlds,
      world: world,
      directory: directory,
      entries: entries,
      loadError: loadError,
    );
  }

  @override
  void didUpdateWidget(covariant InstanceResources oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.instance.gameDirectory != widget.instance.gameDirectory) {
      preferredWorld = null;
      error = null;
      resources = _load();
    }
  }

  Future<void> _change(Future<bool> Function() operation) async {
    if (working) return;
    setState(() {
      working = true;
      error = null;
    });
    try {
      if (await operation() && mounted) {
        setState(() => resources = _load());
      }
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  Future<void> _install(String? world) => _change(() async {
    final instance = widget.instance;
    final files = await openFiles(
      acceptedTypeGroups: [
        XTypeGroup(label: tr(kind.label), extensions: ['zip']),
      ],
    );
    if (!mounted || files.isEmpty) return false;
    _checkDirectory(instance);
    await widget.controller.addLocalResources(
      instance.id,
      kind,
      files.map((file) => file.path).toList(),
      world: world,
    );
    return true;
  });

  Future<void> _remove(LocalResource resource, String? world) =>
      _change(() async {
        final instance = widget.instance;
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            scrollable: true,
            title: const LText('移除本地资源'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(resource.name),
                const SizedBox(height: 8),
                const LText('文件会移至版本文件夹的 .fyl/resource-trash，可手动恢复。'),
              ],
            ),
            actions: [
              AppButton(
                '取消',
                secondary: true,
                onPressed: () => Navigator.pop(context, false),
              ),
              AppButton('移除', onPressed: () => Navigator.pop(context, true)),
            ],
          ),
        );
        if (!mounted || confirmed != true) return false;
        _checkDirectory(instance);
        await widget.controller.removeLocalResource(
          instance.id,
          kind,
          resource.name,
          world: world,
        );
        return true;
      });

  void _checkDirectory(GameInstance instance) {
    if (widget.instance.gameDirectory != instance.gameDirectory) {
      throw StateError('资源文件位置已变化，请刷新列表。');
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<_Resources>(
    future: resources,
    builder: (context, snapshot) {
      final loading = snapshot.connectionState != ConnectionState.done;
      final data = loading ? null : snapshot.data;
      final world = data?.world;
      final failure =
          error ?? (loading ? null : snapshot.error ?? data?.loadError);
      final controller = widget.controller;
      final canEdit =
          !working &&
          data?.directory != null &&
          !controller.installing &&
          !controller.preparingLaunch &&
          !controller.isGameDirectoryInUse(widget.instance.gameDirectory);
      final search = query.trim().toLowerCase();
      final entries =
          data?.entries
              .where(
                (entry) =>
                    entry.name.toLowerCase().contains(search) ||
                    entry.description.toLowerCase().contains(search),
              )
              .toList() ??
          [];
      final c = LauncherColors.of(context);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final entry in _kinds.entries)
                AppButton(
                  entry.key.label,
                  icon: entry.value,
                  small: true,
                  secondary: kind != entry.key,
                  onPressed: working
                      ? null
                      : () {
                          if (kind == entry.key) return;
                          setState(() {
                            kind = entry.key;
                            error = null;
                            resources = _load();
                          });
                        },
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (kind == ContentKind.datapack && world != null) ...[
            SettingsRow(
              label: '存档',
              child: SelectBox<String>(
                value: world,
                items: {
                  for (final path in data!.worlds) path: p.basename(path),
                },
                localizeItems: false,
                compact: true,
                onChanged: working
                    ? null
                    : (value) => setState(() {
                        preferredWorld = value;
                        error = null;
                        resources = _load();
                      }),
              ),
            ),
            const SizedBox(height: 8),
          ],
          AppInput(
            hint: '搜索资源文件名或描述',
            compact: true,
            onChanged: (value) => setState(() => query = value),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              AppButton(
                '从文件安装',
                icon: FIcons.filePlus,
                small: true,
                onPressed: canEdit ? () => _install(world) : null,
              ),
              AppButton(
                '打开文件夹',
                icon: FIcons.folderOpen,
                secondary: true,
                small: true,
                onPressed: working || data?.directory == null
                    ? null
                    : () => _change(() async {
                        final directory = await localResourceDirectory(
                          widget.instance,
                          kind,
                          world: world,
                        );
                        await controller.openDirectory(directory);
                        return false;
                      }),
              ),
              AppButton(
                '刷新',
                icon: FIcons.refreshCw,
                secondary: true,
                small: true,
                onPressed: working || loading
                    ? null
                    : () => setState(() {
                        error = null;
                        resources = _load();
                      }),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (failure != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: LSelectableText(
                '$failure',
                style: TextStyle(
                  color: c.dark ? Colors.red.shade200 : Colors.red.shade800,
                  fontSize: 13,
                ),
              ),
            ),
          if (working || loading) const LinearProgressIndicator(minHeight: 3),
          if (data != null && data.loadError == null)
            Expanded(
              child: entries.isEmpty
                  ? Center(
                      child: LText(
                        data.directory == null
                            ? '此版本没有可用存档，请先创建存档。'
                            : data.entries.isEmpty
                            ? '暂无本地资源'
                            : '没有匹配的资源',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: c.muted),
                      ),
                    )
                  : AppListView.separated(
                      padding: const EdgeInsets.only(bottom: 16),
                      itemCount: entries.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 6),
                      itemBuilder: (context, index) =>
                          _tile(entries[index], world, canEdit),
                    ),
            ),
        ],
      );
    },
  );

  Widget _tile(LocalResource entry, String? world, bool canEdit) {
    final c = LauncherColors.of(context);
    final bytes = entry.bytes;
    return Surface(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        children: [
          Icon(
            bytes == null ? FIcons.folderOpen : _kinds[kind],
            size: 24,
            color: c.accent,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Tooltip(
                  message: entry.name,
                  child: Text(
                    entry.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (entry.description.isNotEmpty)
                  Text(
                    entry.description,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.secondaryText, fontSize: 12),
                  ),
                if (bytes != null)
                  Text(
                    formatByteSize(bytes),
                    style: TextStyle(color: c.muted, fontSize: 11),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: tr('移除'),
            onPressed: canEdit ? () => _remove(entry, world) : null,
            icon: const Icon(FIcons.trash2, size: 16),
          ),
        ],
      ),
    );
  }
}
