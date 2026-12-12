import 'dart:io';
import 'dart:isolate';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:forui/forui.dart';
import 'package:path/path.dart' as p;
import '../core/controller.dart';
import '../core/models.dart';
import '../core/worlds.dart';
import '../l10n/app_localizations.dart';
import 'byte_size.dart';
import 'file_drop.dart';
import 'scrolling.dart';
import 'theme.dart';

class InstanceWorlds extends StatefulWidget {
  final LauncherController controller;
  final GameInstance instance;
  final ValueChanged<String> onDataPacks;
  const InstanceWorlds({
    required this.controller,
    required this.instance,
    required this.onDataPacks,
    super.key,
  });
  @override
  State<InstanceWorlds> createState() => _InstanceWorldsState();
}

String _date(int ms) {
  if (ms <= 0 || ms > 8640000000000000) return '—';
  return DateTime.fromMillisecondsSinceEpoch(ms).toString().substring(0, 16);
}

String _choice(Object? index, List<String> labels) =>
    index is int && index >= 0 && index < labels.length
    ? tr(labels[index])
    : '—';

class _InstanceWorldsState extends State<InstanceWorlds> {
  late final store = WorldStore(widget.instance.gameDirectory);
  late Future<List<World>> worlds = store.scan();
  FileDropRegionState? drop;
  String query = '';
  String? error;
  bool busy = false, deleted = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    drop = context.findAncestorStateOfType<FileDropRegionState>();
    drop?.importWorld = _import;
  }

  @override
  void dispose() {
    if (drop?.importWorld == _import) drop?.importWorld = null;
    super.dispose();
  }

  void _refresh() => setState(() {
    worlds = store.scan(deleted: deleted);
    error = null;
  });
  Future<void> _run(Future<void> Function() job) async {
    if (busy || !mounted) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await widget.controller.manageWorlds(
        widget.instance,
        () => Isolate.run(job),
      );
      if (mounted) _refresh();
    } catch (e) {
      if (mounted) {
        setState(() => error = e is StateError ? tr(e.message) : e.toString());
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<String?> _dialog(
    String title,
    Widget body,
    Map<String, String> actions,
  ) => showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: LText(title),
      content: SizedBox(width: 440, child: body),
      actions: [
        AppButton('关闭', secondary: true, onPressed: () => Navigator.pop(ctx)),
        for (final a in actions.entries)
          AppButton(
            a.value,
            small: true,
            secondary: actions.length > 1,
            onPressed: () => Navigator.pop(ctx, a.key),
          ),
      ],
    ),
  );

  Future<void> _import(String source) async {
    if (!mounted || busy) return;
    final s = store;
    if (await _dialog(
              '导入存档',
              Text('${p.basename(source)} → ${widget.instance.name}'),
              {'ok': '导入存档'},
            ) !=
            null &&
        mounted) {
      setState(() => deleted = false);
      await _run(() => s.import(source));
    }
  }

  Future<void> _pick() async {
    final type = await _dialog('导入存档', const LText('支持拖入存档文件夹或 ZIP'), {
      'zip': 'ZIP',
      'dir': '选择文件夹',
    });
    if (type == null) return;
    final path = type == 'zip'
        ? (await openFile(
            acceptedTypeGroups: [
              const XTypeGroup(label: 'ZIP', extensions: ['zip']),
            ],
          ))?.path
        : await getDirectoryPath();
    if (path != null) await _import(path);
  }

  Future<void> _copy(World w) async {
    final c = widget.controller;
    var target = widget.instance;
    final items = {for (final i in c.instances) i.id: i.name};
    final ok = await _dialog(
      '复制存档',
      StatefulBuilder(
        builder: (ctx, update) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectBox<String>(
              value: target.id,
              items: items,
              localizeItems: false,
              onChanged: (id) => update(
                () => target = c.instances.firstWhere((i) => i.id == id),
              ),
            ),
            if (target.version != (w.version ?? widget.instance.version) ||
                target.components != widget.instance.components)
              const LText('版本或加载器不同，副本可能无法正常使用'),
            Text(p.join(target.gameDirectory, 'saves')),
          ],
        ),
      ),
      {'ok': '复制'},
    );
    if (ok == null || !mounted) return;
    if (c.isGameDirectoryInUse(target.gameDirectory) ||
        !c.instances.any(
          (i) => i.id == target.id && i.gameDirectory == target.gameDirectory,
        )) {
      setState(() => error = tr('请先关闭使用此目录的游戏。'));
      return;
    }
    final dest = WorldStore(target.gameDirectory);
    await _copyTo(dest, w.path);
  }

  Future<void> _copyTo(WorldStore dest, String path) =>
      _run(() => dest.import(path));

  Future<void> _manage(World w) async {
    final s = store;
    final data = w.data;
    final seed = data['Data/WorldGenSettings/seed'] ?? data['Data/RandomSeed'];
    final action = await _dialog(
      '存档管理',
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(w.name, style: const TextStyle(fontWeight: FontWeight.bold)),
          SelectableText(w.path),
          if (data.isEmpty) const LText('存档信息损坏或无法读取'),
          if (seed != null) SelectableText('${tr("世界种子")}  $seed'),
          if (data['Data/allowCommands'] != null)
            Text(
              '${tr("允许作弊")}  ${data["Data/allowCommands"] == 1 ? "✓" : "✗"}',
            ),
        ],
      ),
      {
        'open': '打开文件夹',
        if (data.isEmpty) 'repair': '从 level.dat_old 修复',
        if (seed != null) 'seed': '复制种子',
        'packs': '数据包',
        if (data.containsKey('Data/LevelName')) 'rename': '重命名',
        'copy': '复制',
        'export': '导出',
        'trash': '移至回收站',
      },
    );
    if (!mounted) return;
    switch (action) {
      case 'repair':
        final b = backups;
        if (await _dialog('从 level.dat_old 修复', const LText('覆盖前将自动备份当前存档'), {
              'ok': '恢复',
            }) !=
            null) {
          await _run(() => b.repair(w));
        }
      case 'open':
        await widget.controller.openDirectory(w.path);
      case 'seed':
        await Clipboard.setData(ClipboardData(text: '$seed'));
      case 'packs':
        widget.onDataPacks(w.path);
      case 'copy':
        await _copy(w);
      case 'rename':
        var name = w.name;
        if (await _dialog(
              '重命名',
              AppInput(initial: name, onChanged: (v) => name = v),
              {'ok': '保存'},
            ) !=
            null) {
          await _run(() => s.rename(w.path, name));
        }
      case 'trash':
        if (await _dialog('移至回收站', Text(w.name), {'ok': '移至回收站'}) != null) {
          await _run(() => s.move(w.path));
        }
      case 'export':
        final file = await getSaveLocation(
          suggestedName: '${w.folder}.zip',
          acceptedTypeGroups: [
            const XTypeGroup(label: 'ZIP', extensions: ['zip']),
          ],
        );
        if (file != null) {
          final path = file.path;
          await _run(() => s.export(w.path, path));
        }
    }
  }

  WorldBackups get backups => widget.controller.worldBackups(widget.instance);

  Future<void> _settings() async {
    final c = widget.controller;
    final old = c.worldBackupSettings;
    var timing = old.timing,
        keep = old.keep,
        dir = old.directory,
        upgrade = old.beforeUpgrade;
    final ok = await _dialog(
      '备份设置',
      StatefulBuilder(
        builder: (ctx, update) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            const LText('自动备份'),
            SelectBox<BackupTiming>(
              value: timing,
              items: const {
                BackupTiming.off: '关闭',
                BackupTiming.before: '游戏启动前',
                BackupTiming.after: '游戏正常退出后',
                BackupTiming.daily: '每天首次启动前',
              },
              onChanged: (v) => update(() => timing = v),
            ),
            const SizedBox(height: 12),
            const LText('每个存档保留的自动备份数'),
            SelectBox<int>(
              value: keep,
              items: {
                for (final n in {1, 3, 5, 10, 20, 50, 100, keep}) n: '$n',
              },
              onChanged: (v) => update(() => keep = v),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              title: const LText('整合包升级前备份'),
              value: upgrade,
              onChanged: (v) => update(() => upgrade = v ?? true),
            ),
            SelectableText(
              dir.isEmpty ? p.join(c.supportDirectory, 'backups') : dir,
            ),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                AppButton(
                  '选择文件夹',
                  small: true,
                  onPressed: () async {
                    final path = await getDirectoryPath();
                    if (path != null && ctx.mounted) update(() => dir = path);
                  },
                ),
                AppButton(
                  '恢复默认目录',
                  small: true,
                  secondary: true,
                  onPressed: () => update(() => dir = ''),
                ),
              ],
            ),
          ],
        ),
      ),
      {'ok': '保存'},
    );
    if (ok == null || !mounted) return;
    try {
      await c.saveBackupSettings(
        BackupSettings(
          timing: timing,
          keep: keep,
          directory: dir,
          beforeUpgrade: upgrade,
        ),
      );
    } catch (e) {
      if (mounted) {
        setState(() => error = e is StateError ? tr(e.message) : e.toString());
      }
    }
  }

  Future<void> _backup(World w) async {
    var note = '';
    if (await _dialog(
              '备份',
              AppInput(hint: '备份备注', onChanged: (v) => note = v),
              {'ok': '备份'},
            ) ==
            null ||
        !mounted) {
      return;
    }
    final b = backups;
    await _run(() => b.create(w, note));
  }

  Future<void> _history() async {
    final b = backups;
    final future = Isolate.run(b.list);
    final item = await showDialog<WorldBackup>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const LText('备份管理'),
        content: SizedBox(
          width: 560,
          height: 360,
          child: FutureBuilder<List<WorldBackup>>(
            future: future,
            builder: (context, snap) {
              if (snap.hasError) return SelectableText('${snap.error}');
              if (!snap.hasData) {
                return const Center(child: CircularProgressIndicator());
              }
              if (snap.data!.isEmpty) return const Center(child: LText('暂无备份'));
              return AppListView.builder(
                itemCount: snap.data!.length,
                itemBuilder: (_, i) {
                  final a = snap.data![i];
                  return ListTile(
                    title: Text(a.name),
                    subtitle: Text(
                      [
                        _date(a.date),
                        formatByteSize(a.size),
                        tr(a.automatic ? '自动备份' : '手动备份'),
                        if (a.note.isNotEmpty) tr(a.note),
                      ].join(' · '),
                    ),
                    trailing: const Icon(FIcons.chevronRight),
                    onTap: () => Navigator.pop(ctx, a),
                  );
                },
              );
            },
          ),
        ),
        actions: [
          AppButton(
            '打开文件夹',
            secondary: true,
            onPressed: () => widget.controller.openDirectory(b.root),
          ),
          AppButton('关闭', onPressed: () => Navigator.pop(ctx)),
        ],
      ),
    );
    if (item == null || !mounted) return;
    await _backupActions(b, item);
  }

  Future<void> _backupActions(WorldBackups b, WorldBackup item) async {
    final canOverwrite =
        item.origin == b.origin &&
        p.basename(item.folder) == item.folder &&
        await Directory(p.join(store.saves, item.folder)).exists();
    if (!mounted) return;
    final action = await _dialog(
      '备份管理',
      Text('${item.name} · ${_date(item.date)}\n→ ${widget.instance.name}'),
      {
        'new': '恢复为新存档',
        if (canOverwrite) 'replace': '覆盖原存档',
        'export': '导出',
        'remove': '删除备份',
      },
    );
    if (!mounted) return;
    switch (action) {
      case 'new':
        deleted = false;
        await _run(() => b.restore(item));
      case 'replace':
        if (await _dialog(
              '覆盖原存档',
              Text('${item.folder}\n${tr("覆盖前将自动备份当前存档")}'),
              {'ok': '覆盖原存档'},
            ) !=
            null) {
          await _run(() => b.restore(item, overwrite: true));
        }
      case 'remove':
        if (await _dialog('删除备份', Text('${item.name} · ${_date(item.date)}'), {
              'ok': '删除备份',
            }) !=
            null) {
          await _run(() => b.remove(item));
        }
      case 'export':
        final file = await getSaveLocation(
          suggestedName: 'world-${item.date}.zip',
        );
        if (file != null) {
          final path = file.path;
          await _run(() => b.export(item, path));
        }
    }
  }

  Widget _card(World w) {
    final s = store;
    final d = w.data;
    final time = d['Data/DayTime'];
    final mode = d['Data/hardcore'] == 1
        ? tr('极限模式')
        : _choice(d['Data/GameType'], ['生存', '创造', '冒险', '旁观']);
    final difficulty = _choice(d['Data/Difficulty'], ['和平', '简单', '普通', '困难']);
    final muted = TextStyle(
      color: LauncherColors.of(context).muted,
      fontSize: 13,
      height: 1.6,
    );
    const fallback = Icon(FIcons.globe, size: 36);
    return Surface(
      padding: const EdgeInsets.all(12),
      child: Row(
        children: [
          SizedBox.square(
            dimension: 52,
            child: w.icon == null
                ? fallback
                : ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.file(
                      File(w.icon!),
                      cacheWidth: 104,
                      errorBuilder: (_, _, _) => fallback,
                    ),
                  ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  w.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  [
                    if (d.isEmpty) tr('存档信息损坏或无法读取'),
                    ?w.version,
                    mode,
                    difficulty,
                    if (w.size >= 0) formatByteSize(w.size),
                  ].join(' · '),
                  style: muted,
                ),
                Text(
                  [
                    tr('最后游玩'),
                    _date(w.lastPlayed),
                    if (time is int) '${tr("世界天数")} ${time ~/ 24000}',
                  ].join('  '),
                  style: muted,
                ),
              ],
            ),
          ),
          if (!deleted) ...[
            AppButton(
              '备份',
              small: true,
              secondary: true,
              onPressed: busy ? null : () => _backup(w),
            ),
            const SizedBox(width: 6),
          ],
          if (deleted)
            AppButton(
              '恢复',
              small: true,
              onPressed: busy
                  ? null
                  : () => _run(() => s.move(w.path, restore: true)),
            )
          else
            AppButton(
              '管理',
              small: true,
              onPressed: busy ? null : () => _manage(w),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      AppInput(
        hint: '搜索存档名称',
        onChanged: (v) => setState(() => query = v.trim().toLowerCase()),
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [
          AppButton('导入存档', small: true, onPressed: busy ? null : _pick),
          AppButton(
            '备份设置',
            small: true,
            secondary: true,
            onPressed: busy ? null : _settings,
          ),
          AppButton(
            '备份管理',
            small: true,
            secondary: true,
            onPressed: busy ? null : _history,
          ),
          AppButton(
            '打开文件夹',
            small: true,
            secondary: true,
            onPressed: () => widget.controller.openDirectory(
              deleted ? store.trash : store.saves,
            ),
          ),
          AppButton(
            deleted ? '存档管理' : '回收站',
            small: true,
            secondary: true,
            onPressed: busy
                ? null
                : () {
                    deleted = !deleted;
                    _refresh();
                  },
          ),
          AppButton(
            '刷新',
            small: true,
            secondary: true,
            onPressed: busy ? null : _refresh,
          ),
        ],
      ),
      const SizedBox(height: 10),
      if (busy) const LinearProgressIndicator(),
      if (error != null)
        SelectableText(
          error!,
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      Expanded(
        child: FutureBuilder<List<World>>(
          future: worlds,
          builder: (context, snap) {
            if (snap.hasError) return SelectableText('${snap.error}');
            if (snap.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            final results = snap.data!
                .where(
                  (w) =>
                      w.name.toLowerCase().contains(query) ||
                      w.folder.toLowerCase().contains(query),
                )
                .toList();
            if (results.isEmpty) {
              return Center(
                child: LText(
                  deleted || query.isNotEmpty ? '暂无存档' : '支持拖入存档文件夹或 ZIP',
                ),
              );
            }
            return AppListView.separated(
              itemCount: results.length,
              separatorBuilder: (_, _) => const SizedBox(height: 8),
              itemBuilder: (_, index) => _card(results[index]),
            );
          },
        ),
      ),
    ],
  );
}
