import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../lan_module_server.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../source_account.dart';
import '../../source_modules.dart';
import '../app_scope.dart';
import '../settings/settings_rows.dart';
import 'catvod_import.dart';
import 'lan_transfer_dialog.dart';
import 'module_export.dart';
import 'module_hotload.dart';
import 'module_install.dart';
import '../settings/source_account_view.dart';
import '../widgets/bar_button.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';

class ModulesPage extends StatefulWidget {
  const ModulesPage({super.key, required this.store});
  final LocalStore store;

  @override
  State<ModulesPage> createState() => _ModulesPageState();
}

ModuleIndexEntry? _updateFor(SourceModule module, ModuleIndexEntry? entry) =>
    entry != null &&
        module.error.isEmpty &&
        isNewerModuleVersion(entry.version, module.version)
    ? entry
    : null;

Map<String, String> _missingSources(
  LocalStore store,
  AppRepository repository,
) {
  final records = store.missingSourceRecords();
  final downloads = repository.missingSourceDownloads();
  final sources = {
    ...records.follows.keys,
    ...records.history.keys,
    ...downloads.keys,
  }.toList()..sort();
  String describe(String source) => [
    if (records.follows[source] case final count?) tr('追剧 {0} 部', [count]),
    if (records.history[source] case final count?) tr('观看记录 {0} 条', [count]),
    if (downloads[source] case final count?) tr('下载 {0} 集', [count]),
  ].join(tr('，'));
  return {for (final source in sources) source: describe(source)};
}

List<SourceModule> _arranged(List<SourceModule> modules, List<String> order) {
  final byId = {for (final module in modules) module.id: module};
  return [for (final id in order) ?byId.remove(id), ...byId.values];
}

List<String> get _tabLabels => [
  tr('已安装'),
  tr('在线仓库'),
  tr('内置'),
  tr('手动'),
  tr('热加载模块'),
];

class _ModulesPageState extends State<ModulesPage>
    with SingleTickerProviderStateMixin {
  late final _tabs = TabController(length: _tabLabels.length, vsync: this)
    ..addListener(_tabChanged);
  List<SourceModule>? _modules;
  List<String>? _moving;
  String? _error;
  ModuleStore? _index;
  String? _indexError;
  bool _busy = false;
  List<ModuleArchiveFile>? _archives;
  String? _archiveError;
  String _archiveAccess = 'media';
  bool _scanningArchives = false;
  var _revision = 0;
  final _groupsScope = FocusScopeNode(
    debugLabel: 'modules-groups',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final _detailScope = FocusScopeNode(
    debugLabel: 'modules-detail',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final _groupFocus = [for (final _ in _tabLabels) FocusNode()];
  var _detailFocused = false;

  LocalStore get _store => widget.store;

  AppRepository get _repository => AppScope.of(context).repository;

  bool get _canInstall => _store.profile.admin && !_store.locked && !_busy;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refresh();
      _loadIndex();
    });
  }

  @override
  void dispose() {
    _tabs.dispose();
    _groupsScope.dispose();
    _detailScope.dispose();
    for (final node in _groupFocus) {
      node.dispose();
    }
    super.dispose();
  }

  void _tabChanged() {
    if (!_tabs.indexIsChanging) setState(() {});
    if (_tabs.index == _tabLabels.length - 1) _scanArchives();
  }

  Future<void> _scanArchives() async {
    if (_scanningArchives) return;
    setState(() => _scanningArchives = true);
    try {
      final access = await moduleArchiveAccess();
      final files = await listModuleArchives();
      if (!mounted) return;
      setState(() {
        _archiveAccess = access;
        _archives = files;
        _archiveError = null;
      });
    } catch (failure) {
      if (mounted) setState(() => _archiveError = '$failure');
    } finally {
      if (mounted) setState(() => _scanningArchives = false);
    }
  }

  Future<void> _grantArchiveAccess() async {
    await openModuleArchiveAccess();
  }

  Future<void> _refresh() async {
    try {
      final modules = await _repository.modules();
      if (mounted) {
        setState(() {
          _modules = modules;
          _error = null;
          _revision++;
        });
      }
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    }
  }

  Future<void> _loadIndex() async {
    setState(() {
      _index = null;
      _indexError = null;
    });
    try {
      final index = await _repository.moduleIndex();
      if (mounted) setState(() => _index = index);
    } catch (failure) {
      if (mounted) setState(() => _indexError = '$failure');
    }
  }

  void _show(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _run(Future<void> Function() work) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await work();
    } catch (failure) {
      _show('$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
      await _refresh();
    }
  }

  Future<void> _installIndexed(ModuleIndexEntry entry) => _run(
    () async => _install(
      await _repository.prepareModule(
        indexed: entry.id,
        bundled: entry.bundled,
      ),
    ),
  );

  Future<void> _install(SourceModule module) async {
    if (!mounted) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => _ModuleDialog(module: module, install: true),
    );
    if (accepted != true) return;
    final warning = await _applyInstall(module);
    if (!mounted) return;
    _show(warning ?? tr('{0} 已安装', [module.name]));
    final switchNow = await showDialog<bool>(
      context: context,
      builder: (_) => _InstalledDialog(module: module, warning: warning),
    );
    if (switchNow == true && mounted) {
      try {
        await _store.setSource(module.id);
        _show(tr('已切换到 {0}', [module.name]));
      } catch (_) {
        _show(tr('未能切换站源，请重试'));
      }
    }
  }

  Future<String?> _applyInstall(SourceModule module) =>
      applyModuleInstall(_repository, _store, module);

  Future<void> _installAll(List<ModuleIndexEntry> entries) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => BatchInstallDialog(
        entries: entries,
        title: tr('安装 {0} 个站源？', [entries.length]),
        message: tr('这些站源会逐个安装并启用。'),
      ),
    );
    if (accepted != true) return;
    final epoch = _store.profileEpoch;
    await _run(
      () async => _show(
        (await installIndexedModules(
          _repository,
          _store,
          entries,
          canContinue: () =>
              _store.profile.admin &&
              !_store.locked &&
              _store.profileEpoch == epoch,
        )).message,
      ),
    );
  }

  Future<void> _installFile() => _run(() async {
    final PlatformFile? file;
    try {
      file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: ['zip'],
      );
    } on PlatformException catch (error) {
      if (error.code == 'explorer_not_found') {
        throw AppFailure(tr('当前设备没有系统文件管理器，请使用「局域网传输安装」或「输入下载地址」'));
      }
      rethrow;
    }
    if (file == null) return;
    var location = file.path;
    if (location == null) {
      final size = await file.length();
      if (size == null || size > 8 * 1024 * 1024) {
        throw AppFailure(tr('安装包过大或无法读取'));
      }
      location = path.join(
        (await getApplicationCacheDirectory()).path,
        'module-picked.zip',
      );
      await File(location).writeAsBytes(await file.readAsBytes());
    }
    await _install(await _repository.prepareModule(file: location));
  });

  Future<void> _installAddress() async {
    final address = await showDialog<String>(
      context: context,
      builder: (_) => const _AddressDialog(),
    );
    if (address == null || address.isEmpty) return;
    await _run(
      () async => _install(await _repository.prepareModule(url: address)),
    );
  }

  Future<void> _importCatvod() async {
    final message = await showCatvodImportDialog(context, _repository, _store);
    if (message == null || !mounted) return;
    _show(message);
    await _refresh();
  }

  Future<void> _installLan() async {
    final payload = await showLanTransferDialog(context);
    if (payload == null || !mounted) return;
    await _run(() async {
      switch (payload) {
        case LanModuleUrl(:final url):
          await _install(await _repository.prepareModule(url: url));
        case LanModuleFile(:final path):
          try {
            await _install(await _repository.prepareModule(file: path));
          } finally {
            try {
              await File(path).delete();
            } catch (_) {}
          }
      }
    });
  }

  Future<void> _uninstall(SourceModule module) async {
    if (await _confirmUninstall(module)) await _remove(module);
  }

  Future<bool> _confirmUninstall(SourceModule module) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('卸载 {0}？', [module.name])),
        content: Text(
          module.bundled
              ? tr('这是内置站源：卸载后会恢复成随包内置的版本，想暂时隐藏请用站源开关。追剧、观看记录和已下载视频都会保留。')
              : tr('该站源的追剧、观看记录和已下载视频会保留，但在重新安装前不再显示，正在下载的集会暂停。'),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr('卸载')),
            ),
          ),
        ],
      ),
    );
    return accepted == true;
  }

  Future<void> _remove(SourceModule module) => _run(() async {
    if (_repository.supportsDownloads && SourceSite.isAvailable(module.id)) {
      await _repository.controlDownloads('pauseSource', id: module.id);
    }
    await _repository.uninstallModule(module.id);
    _show(tr('{0} 已卸载', [module.name]));
  });

  Future<void> _export(SourceModule module) => _run(() async {
    final path = await exportModuleArchive(_repository, module);
    if (!mounted) return;
    await _showArchivePath(tr('已导出 {0}', [module.name]), path);
  });

  Future<void> _download(ModuleIndexEntry entry) => _run(() async {
    final path = await downloadModuleArchive(_repository, entry);
    if (!mounted) return;
    await _showArchivePath(tr('已下载 {0}', [entry.name]), path);
  });

  Future<void> _showArchivePath(String title, String path) => showDialog<void>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(tr('模块包已保存到公共下载目录（Download/Candy/modules）：')),
          const SizedBox(height: 8),
          SelectableText(path),
          const SizedBox(height: 12),
          Text(
            tr('这个目录用系统文件管理器就能打开、复制或删除；也可以拷到另一台手机或电视，用「选择本地文件」安装。'),
            style: Theme.of(dialog).textTheme.bodySmall,
          ),
        ],
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: () {
              Clipboard.setData(ClipboardData(text: path));
              Navigator.pop(dialog);
            },
            child: Text(tr('复制路径')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            onPressed: () => Navigator.pop(dialog),
            child: Text(tr('好')),
          ),
        ),
      ],
    ),
  );

  Future<void> _toggle(SourceModule module, bool value) {
    final repository = _repository;
    return saveSetting(context, () async {
      await _store.setSourceEnabled(module.id, value);
      if (!value && repository.supportsDownloads) {
        await repository.controlDownloads('pauseSource', id: module.id);
      }
    });
  }

  ValueChanged<bool>? _toggleFor(SourceModule module) =>
      _store.profile.admin &&
          module.error.isEmpty &&
          SourceSite.isAvailable(module.id)
      ? (value) => _toggle(module, value)
      : null;

  Future<void> _details(SourceModule module) => showDialog<void>(
    context: context,
    builder: (dialog) => _ModuleDialog(
      module: module,
      install: false,
      onExport: () {
        Navigator.pop(dialog);
        _export(module);
      },
    ),
  );

  Future<void> _menu(SourceModule module, ModuleIndexEntry? update) =>
      showDialog<void>(
        context: context,
        builder: (menu) => ListenableBuilder(
          listenable: _store,
          builder: (menu, _) {
            final enabled = _canInstall;
            return _ModuleMenu(
              module: module,
              update: update,
              enabled: _store.sourceEnabled(module.id),
              onToggle: _toggleFor(module),
              admin: _store.profile.admin,
              onUpdate: update != null && enabled
                  ? () {
                      Navigator.pop(menu);
                      _installIndexed(update);
                    }
                  : null,
              onExport: () {
                Navigator.pop(menu);
                _export(module);
              },
              onUninstall: enabled
                  ? () async {
                      if (!await _confirmUninstall(module) || !menu.mounted) {
                        return;
                      }
                      Navigator.pop(menu);
                      await _remove(module);
                    }
                  : null,
            );
          },
        ),
      );

  Widget _list(List<Widget> children) => ListView.separated(
    padding: AppScope.of(context).television
        ? const EdgeInsets.fromLTRB(24, 8, televisionInset, 27)
        : const EdgeInsets.fromLTRB(16, 8, 16, 24),
    itemCount: children.length,
    itemBuilder: (_, index) => children[index],
    separatorBuilder: (_, _) => const SizedBox(height: 12),
  );

  Future<void> _reorder(List<SourceModule> modules, int from, int to) async {
    final ids = [for (final module in modules) module.id];
    ids.insert(to, ids.removeAt(from));
    setState(() => _moving = ids);
    await saveSetting(context, () => _store.setSourceOrder(ids));
    if (mounted) setState(() => _moving = null);
  }

  Widget _reorderable(
    List<SourceModule> modules,
    List<Widget> header,
    Widget Function(SourceModule) card,
  ) => ReorderableListView(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
    buildDefaultDragHandles: false,
    header: header.isEmpty
        ? null
        : Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Column(spacing: 12, children: header),
          ),
    onReorderItem: (from, to) => _reorder(modules, from, to),
    proxyDecorator: (child, _, animation) => ScaleTransition(
      scale: Tween(begin: 1.0, end: 1.03).animate(animation),
      child: Material(type: MaterialType.transparency, child: child),
    ),
    children: [
      for (final (index, module) in modules.indexed)
        ReorderableDelayedDragStartListener(
          key: ValueKey(module.id),
          index: index,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: card(module),
          ),
        ),
    ],
  );

  Future<void> _compare() async {
    setState(() => _busy = true);
    try {
      final index = await _repository.moduleIndex();
      final modules = await _repository.modules();
      if (!mounted) return;
      setState(() {
        _index = index;
        _modules = modules;
        _indexError = null;
      });
      final latest = <String, ModuleIndexEntry>{};
      for (final entry in index.entries) {
        final current = latest[entry.id];
        if (current == null ||
            isNewerModuleVersion(entry.version, current.version)) {
          latest[entry.id] = entry;
        }
      }
      final local = {for (final module in modules) module.id: module};
      final added = [
        for (final entry in latest.values)
          if (!local.containsKey(entry.id)) entry,
      ];
      final removed = [
        for (final module in modules)
          if (!latest.containsKey(module.id)) module,
      ];
      // 本地内容哈希：和在线索引里的 sha256 对齐，才能看出“同版本但内容不同”。
      final digests = <String, ({String manifest, String code})>{};
      for (final module in modules) {
        final entry = latest[module.id];
        if (entry == null || entry.manifestHash.isEmpty) continue;
        try {
          final code = await _repository.moduleCode(module.id);
          digests[module.id] = (
            manifest: sha256.convert(utf8.encode(code.manifest)).toString(),
            code: sha256.convert(utf8.encode(code.code)).toString(),
          );
        } catch (_) {}
      }
      bool contentDiffers(ModuleIndexEntry entry, SourceModule module) {
        final digest = digests[module.id];
        if (digest == null) return false;
        return (entry.manifestHash.isNotEmpty &&
                digest.manifest != entry.manifestHash) ||
            (entry.codeHash.isNotEmpty && digest.code != entry.codeHash);
      }

      final conflicts = <({SourceModule local, ModuleIndexEntry online})>[
        for (final module in modules)
          if (latest[module.id] case final entry?)
            if (entry.version == module.version &&
                contentDiffers(entry, module))
              (local: module, online: entry),
      ];
      final onlineAhead = <({SourceModule local, ModuleIndexEntry online})>[
        for (final module in modules)
          if (latest[module.id] case final entry?)
            if (isNewerModuleVersion(entry.version, module.version))
              (local: module, online: entry),
      ];
      final localAhead = <({SourceModule local, ModuleIndexEntry online})>[
        for (final module in modules)
          if (latest[module.id] case final entry?)
            if (isNewerModuleVersion(module.version, entry.version))
              (local: module, online: entry),
      ];
      final same =
          modules.length -
          removed.length -
          conflicts.length -
          onlineAhead.length -
          localAhead.length;
      if (!mounted) return;
      final selection = await showDialog<_CompareSelection>(
        context: context,
        builder: (dialog) => _CompareDialog(
          onlineCount: latest.length,
          localCount: modules.length,
          sameCount: same < 0 ? 0 : same,
          warning: index.warning,
          added: added,
          onlineAhead: onlineAhead,
          conflicts: conflicts,
          localAhead: localAhead,
          removed: removed,
          localModules: modules,
          localDigests: {
            for (final entry in digests.entries) entry.key: entry.value.code,
          },
        ),
      );
      if (selection == null) return;
      if (selection.download.isNotEmpty || selection.export.isNotEmpty) {
        await _downloadSelection(selection.download, selection.export);
      }
      if (selection.install.isNotEmpty) {
        await _installMissing(selection.install);
      }
    } catch (failure) {
      _show('$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _installMissing(List<ModuleIndexEntry> entries) async {
    if (entries.isEmpty) {
      _show(tr('没有需要安装的模块'));
      return;
    }
    final accepted = await showDialog<bool>(
      context: context,
      builder: (_) => BatchInstallDialog(
        entries: entries,
        title: tr('安装选中的 {0} 个站源？', [entries.length]),
        message: tr('会逐个下载并安装，已安装过的同名站源会被在线版本覆盖。'),
      ),
    );
    if (accepted != true) return;
    final epoch = _store.profileEpoch;
    await _run(
      () async => _show(
        (await installIndexedModules(
          _repository,
          _store,
          entries,
          canContinue: () =>
              _store.profile.admin &&
              !_store.locked &&
              _store.profileEpoch == epoch,
        )).message,
      ),
    );
  }

  /// 勾选执行：在线模块下载成 zip，本地模块导出成 zip，都落到同一个目录。
  Future<void> _downloadSelection(
    List<ModuleIndexEntry> online,
    List<SourceModule> local,
  ) async {
    if (online.isEmpty && local.isEmpty) {
      _show(tr('没有选中任何模块'));
      return;
    }
    setState(() => _busy = true);
    final saved = <String>[];
    try {
      for (final entry in online) {
        saved.add(await downloadModuleArchive(_repository, entry));
      }
      for (final module in local) {
        saved.add(await exportModuleArchive(_repository, module));
      }
    } catch (failure) {
      _show('$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (saved.isEmpty || !mounted) return;
    await _showArchivePath(
      tr('已下载 {0} 个模块包', [saved.length]),
      saved.join('\n'),
    );
  }

  Widget _installedTab() {
    final modules = switch (_modules) {
      final loaded? => _arranged(
        loaded,
        _moving ?? [for (final site in SourceSite.allValues) site.id],
      ),
      null => null,
    };
    final enabled = _canInstall;
    final latest = <String, ModuleIndexEntry>{};
    for (final entry in _index?.entries ?? const <ModuleIndexEntry>[]) {
      final current = latest[entry.id];
      if (current == null ||
          isNewerModuleVersion(entry.version, current.version)) {
        latest[entry.id] = entry;
      }
    }
    Widget card(SourceModule module) => _InstalledCard(
      key: ValueKey(module.id),
      module: module,
      update: _updateFor(module, latest[module.id]),
      enabled: _store.sourceEnabled(module.id),
      onToggle: _toggleFor(module),
      admin: _store.profile.admin,
      revision: _revision,
      onDetails: AppScope.of(context).television
          ? () => _menu(module, _updateFor(module, latest[module.id]))
          : () => _details(module),
      onUpdate: enabled ? () => _installIndexed(latest[module.id]!) : null,
      onUninstall: enabled ? () => _uninstall(module) : null,
    );
    final header = [if (_error case final error?) _Note(error)];
    if (modules != null &&
        modules.length > 1 &&
        _store.profile.admin &&
        !_store.locked &&
        !AppScope.of(context).television) {
      return _reorderable(modules, header, card);
    }
    return _list([
      ...header,
      if (modules == null && _error == null)
        const _Loading()
      else if (modules != null && modules.isEmpty)
        _Note(tr('还没有安装模块。站源以模块的形式提供，可以从在线仓库、内置或手动安装。'))
      else if (modules != null)
        for (final module in modules) card(module),
    ]);
  }

  Widget _catalogTab({required bool bundled}) {
    final enabled = _canInstall;
    final installed = {for (final module in _modules ?? const []) module.id};
    final missing = _missingSources(_store, _repository);
    final warning = bundled ? '' : _index?.warning ?? '';
    final listed = [
      for (final entry in _index?.entries ?? const <ModuleIndexEntry>[])
        if (entry.bundled == bundled) entry,
    ];
    final entries =
        [
          for (final entry in listed)
            if (!installed.contains(entry.id)) entry,
        ]..sort(
          (a, b) => (missing.containsKey(a.id) ? 0 : 1).compareTo(
            missing.containsKey(b.id) ? 0 : 1,
          ),
        );
    return _list([
      if (warning.isNotEmpty) _Note(warning),
      if (!bundled && entries.isNotEmpty)
        SettingsCard(
          children: [
            SettingsTile(
              icon: Icons.download_rounded,
              title: tr('安装全部站源'),
              subtitle: tr('在线仓库里还有 {0} 个未安装', [entries.length]),
              enabled: enabled,
              onTap: enabled ? () => _installAll(entries) : null,
            ),
          ],
        ),
      if (_indexError ?? _error case final error?)
        _Note(error)
      else if (_index == null || _modules == null)
        const _Loading()
      else if (listed.isEmpty && warning.isEmpty)
        _Note(bundled ? tr('这个安装包没有内置模块。') : tr('仓库里还没有模块。'))
      else if (entries.isEmpty && listed.isNotEmpty)
        _Note(bundled ? tr('内置模块都已安装。') : tr('仓库里的模块都已安装。'))
      else
        for (final entry in entries)
          _IndexCard(
            entry: entry,
            records: missing[entry.id],
            onInstall: enabled ? () => _installIndexed(entry) : null,
            onDownload: enabled ? () => _download(entry) : null,
          ),
    ]);
  }

  Widget _manualTab() {
    final enabled = _canInstall;
    return _list([
      GroupCard(
        children: [
          SettingsTile(
            title: tr('选择本地文件'),
            enabled: enabled,
            onTap: enabled ? _installFile : null,
          ),
        ],
      ),
      GroupCard(
        children: [
          SettingsTile(
            title: tr('输入下载地址'),
            enabled: enabled,
            onTap: enabled ? _installAddress : null,
          ),
        ],
      ),
      GroupCard(
        children: [
          SettingsTile(
            title: tr('导入爬虫配置'),
            subtitle: tr('粘贴 FongMi / TVBox 配置，安装其中的 JS 爬虫站点'),
            enabled: enabled,
            onTap: enabled ? _importCatvod : null,
          ),
        ],
      ),
      GroupCard(
        children: [
          SettingsTile(
            title: tr('局域网传输安装'),
            subtitle: tr('同一局域网下扫码发送地址或上传 .zip 安装包'),
            enabled: enabled,
            onTap: enabled ? _installLan : null,
          ),
        ],
      ),
    ]);
  }

  Widget _hotLoadTab() {
    final enabled = _canInstall;
    final files = _archives;
    final installed = {for (final module in _modules ?? const []) module.id};
    return _list([
      _Note(tr('把 .zip 模块包放进 Download/Candy/modules，进这个页签会自动扫描，可单个安装，也可全选装。')),
      if (Platform.isAndroid && _archiveAccess != 'path')
        GroupCard(
          children: [
            SettingsTile(
              icon: Icons.folder_open_rounded,
              title: tr('开启文件访问'),
              subtitle: _archiveAccess == 'unsupported'
                  ? tr('当前系统读不到外部放入的文件，请用「手动 - 选择本地文件」安装')
                  : tr('要读取自己放进下载目录的模块包，需要授予「所有文件访问」，仅用于这个目录'),
              enabled: _archiveAccess != 'unsupported',
              onTap: _archiveAccess == 'unsupported'
                  ? null
                  : _grantArchiveAccess,
            ),
          ],
        ),
      SettingsCard(
        children: [
          SettingsTile(
            icon: Icons.refresh_rounded,
            title: tr('扫描目录'),
            subtitle: _scanningArchives
                ? tr('正在读取…')
                : files == null
                ? tr('还没扫描')
                : tr('发现 {0} 个模块包', [files.length]),
            onTap: _scanningArchives ? null : _scanArchives,
          ),
          SettingsTile(
            icon: Icons.copy_rounded,
            title: tr('复制目录路径'),
            subtitle: 'Download/Candy/modules',
            onTap: () {
              Clipboard.setData(
                const ClipboardData(text: 'Download/Candy/modules'),
              );
              _show(tr('路径已复制'));
            },
          ),
        ],
      ),
      if (_archiveError case final error?) _Note(error),
      if (files != null && files.isEmpty)
        _Note(tr('目录里还没有模块包。'))
      else if (files != null)
        SettingsCard(
          children: [
            for (final file in files)
              SettingsTile(
                title: file.name,
                subtitle: [
                  file.sizeLabel,
                  if (file.modifiedLabel.isNotEmpty) file.modifiedLabel,
                  if (installed.contains(_archiveId(file))) tr('已安装，会覆盖更新'),
                ].join(' · '),
                enabled: enabled,
                onTap: enabled ? () => _installArchive(file) : null,
              ),
          ],
        ),
      if (files != null && files.length > 1)
        SettingsCard(
          children: [
            SettingsTile(
              icon: Icons.system_update_alt_rounded,
              title: tr('安装全部（{0} 个）', [files.length]),
              subtitle: tr('逐个安装，已安装的同名模块会被覆盖'),
              enabled: enabled,
              onTap: enabled ? () => _installArchives(files) : null,
            ),
          ],
        ),
    ]);
  }

  String _archiveId(ModuleArchiveFile file) {
    final base = file.name.toLowerCase().endsWith('.zip')
        ? file.name.substring(0, file.name.length - 4)
        : file.name;
    final dash = base.lastIndexOf('-');
    return dash > 0 ? base.substring(0, dash) : base;
  }

  Future<void> _installArchive(ModuleArchiveFile file) => _run(() async {
    final module = await _prepareArchive(file);
    await _install(module);
  });

  Future<SourceModule> _prepareArchive(ModuleArchiveFile file) async {
    final bytes = await readModuleArchiveBytes(file);
    if (bytes.length > 8 * 1024 * 1024) {
      throw AppFailure(tr('模块包超过 8MB，已跳过'));
    }
    final temp = File(
      path.join(
        (await getApplicationCacheDirectory()).path,
        'hotload-${file.name}',
      ),
    );
    await temp.writeAsBytes(bytes, flush: true);
    try {
      return await _repository.prepareModule(file: temp.path);
    } finally {
      try {
        await temp.delete();
      } catch (_) {}
    }
  }

  Future<void> _installArchives(List<ModuleArchiveFile> files) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(tr('安装这 {0} 个模块包？', [files.length])),
        content: Text(tr('会逐个校验并安装，同名模块被覆盖；装完自动启用。')),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(tr('安装')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true) return;
    final epoch = _store.profileEpoch;
    await _run(() async {
      var succeeded = 0;
      final failures = <String>[];
      final notices = <String>[];
      for (final file in files) {
        if (_store.locked || _store.profileEpoch != epoch) break;
        try {
          final warning = await applyModuleInstall(
            _repository,
            _store,
            await _prepareArchive(file),
          );
          succeeded++;
          if (warning != null) notices.add(warning);
        } catch (failure) {
          failures.add(tr('{0}：{1}', [file.name, failure]));
        }
      }
      _show(
        [
          tr('已安装 {0} 个模块', [succeeded]),
          if (failures.isNotEmpty)
            tr('{0} 个失败：{1}', [failures.length, failures.join(tr('；'))]),
          ...notices,
        ].join(tr('，')),
      );
      await _scanArchives();
    });
  }

  Widget _compareButton() => BarButton(
    icon: Icons.compare_arrows_rounded,
    tooltip: tr('对比在线与本地'),
    onPressed: _busy ? null : _compare,
  );

  Widget? _refreshButton() => switch (_tabs.index) {
    1 => BarButton(
      icon: Icons.refresh_rounded,
      tooltip: tr('刷新'),
      onPressed: _index == null && _indexError == null ? null : _loadIndex,
    ),
    _ when _tabs.index == _tabLabels.length - 1 => BarButton(
      icon: Icons.refresh_rounded,
      tooltip: tr('刷新'),
      onPressed: _scanningArchives ? null : _scanArchives,
    ),
    _ => null,
  };

  Widget _tabBar() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: TabBar(
      controller: _tabs,
      isScrollable: true,
      tabAlignment: TabAlignment.start,
      labelStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
      unselectedLabelStyle: const TextStyle(
        fontSize: 15,
        fontWeight: FontWeight.w500,
      ),
      tabs: [for (final label in _tabLabels) Tab(text: label)],
    ),
  );

  Widget _body() => Column(
    children: [
      if (_busy) const LinearProgressIndicator(),
      Expanded(
        child: TabBarView(
          controller: _tabs,
          children: [
            _installedTab(),
            _catalogTab(bundled: false),
            _catalogTab(bundled: true),
            _manualTab(),
            _hotLoadTab(),
          ],
        ),
      ),
    ],
  );

  Widget _content() => switch (_tabs.index) {
    0 => _installedTab(),
    1 => _catalogTab(bundled: false),
    2 => _catalogTab(bundled: true),
    3 => _manualTab(),
    _ => _hotLoadTab(),
  };

  void _select(int index) => _tabs.index = index;

  FocusNode? _detailTarget({required bool resume}) {
    final last = _detailScope.focusedChild;
    if (resume && last != null && last.canRequestFocus) return last;
    final first = FocusTraversalGroup.of(context)
        .findFirstFocus(_detailScope, ignoreCurrentFocus: true);
    return first == _detailScope ? null : first;
  }

  KeyEventResult _onGroupsKey(KeyEvent event) {
    if (event is KeyUpEvent ||
        event.logicalKey != LogicalKeyboardKey.arrowRight) {
      return KeyEventResult.ignored;
    }
    final target = _detailTarget(resume: true);
    if (target == null) return KeyEventResult.ignored;
    revealFocus(target);
    return KeyEventResult.handled;
  }

  KeyEventResult _onDetailKey(KeyEvent event) {
    if (event is KeyUpEvent ||
        event.logicalKey != LogicalKeyboardKey.arrowLeft) {
      return KeyEventResult.ignored;
    }
    final focus = FocusManager.instance.primaryFocus;
    if (focus != null && focus.focusInDirection(TraversalDirection.left)) {
      return KeyEventResult.handled;
    }
    revealFocus(_groupFocus[_tabs.index]);
    return KeyEventResult.handled;
  }

  Widget _groupList() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(televisionInset, 27, 12, 0),
        child: SizedBox(
          height: 48,
          child: Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Text(
                tr('模块'),
                style: Theme.of(context).textTheme.headlineSmall
                    ?.copyWith(fontSize: 22, fontWeight: FontWeight.w800),
              ),
            ),
          ),
        ),
      ),
      Expanded(
        child: ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(televisionInset, 4, 16, 27),
            children: [
              for (final (index, label) in _tabLabels.indexed)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: SettingsGroupItem(
                    label: label,
                    selected: index == _tabs.index,
                    focusNode: _groupFocus[index],
                    autofocus: index == _tabs.index,
                    onTap: () => _select(index),
                    onFocus: () => _select(index),
                  ),
                ),
            ],
          ),
        ),
      ),
    ],
  );

  Widget _detail() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(24, 27, televisionInset, 0),
        child: SizedBox(
          height: 48,
          child: Row(
            children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    _tabLabels[_tabs.index],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleLarge
                        ?.copyWith(fontSize: 22, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              _compareButton(),
              ?_refreshButton(),
            ],
          ),
        ),
      ),
      if (_busy) const LinearProgressIndicator(),
      Expanded(
        child: KeyedSubtree(key: ValueKey(_tabs.index), child: _content()),
      ),
    ],
  );

  Widget _television() => PopScope(
    canPop: !_detailFocused,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) revealFocus(_groupFocus[_tabs.index]);
    },
    child: Scaffold(
      body: SafeArea(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: 280,
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: (_, event) => _onGroupsKey(event),
                child: FocusScope(node: _groupsScope, child: _groupList()),
              ),
            ),
            Expanded(
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onFocusChange: (focused) =>
                    setState(() => _detailFocused = focused),
                onKeyEvent: (_, event) => _onDetailKey(event),
                child: FocusScope(node: _detailScope, child: _detail()),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _store,
    builder: (context, _) => AppScope.of(context).television
        ? _television()
        : Scaffold(
            appBar: AppBar(
              title: Text(tr('模块')),
              actions: [
                _compareButton(),
                ?_refreshButton(),
                const SizedBox(width: 8),
              ],
              bottom: PreferredSize(
                preferredSize: const Size.fromHeight(48),
                child: _tabBar(),
              ),
            ),
            body: _body(),
          ),
  );
}

class _ModuleCard extends StatelessWidget {
  const _ModuleCard({
    required this.name,
    required this.adult,
    required this.version,
    required this.id,
    required this.body,
    this.trailing,
    this.leading = const [],
    this.actions = const [],
    this.onTap,
  });
  final String name;
  final bool adult;
  final String version;
  final String id;
  final List<Widget> body;
  final Widget? trailing;
  final List<Widget> leading;
  final List<Widget> actions;
  final VoidCallback? onTap;

  void _reveal(BuildContext context) {
    final box = context.findRenderObject();
    if (box is RenderBox && box.hasSize) {
      box.showOnScreen(rect: (Offset.zero & box.size).inflate(16));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final television = AppScope.of(context).television;
    final meta = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      height: 1.35,
    );
    final footer = leading.isNotEmpty || actions.isNotEmpty;
    final bottom = footer ? 10.0 : 14.0;
    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DefaultTextStyle.merge(
          style: theme.textTheme.titleMedium?.copyWith(fontSize: 18),
          child: _ModuleTitle(name, adult: adult),
        ),
        const SizedBox(height: 2),
        Text(
          tr('版本：{0}', [version.isEmpty ? tr('未标注') : version]),
          style: meta,
        ),
        Text(tr('标识：{0}', [id]), style: meta),
        if (body.isNotEmpty) ...[const SizedBox(height: 6), ...body],
      ],
    );
    final header = television
        ? Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: _televisionDetails(details, bottom)),
              if (trailing case final trailing?)
                Padding(
                  padding: const EdgeInsets.fromLTRB(0, 14, 12, 0),
                  child: trailing,
                ),
            ],
          )
        : Padding(
            padding: EdgeInsets.fromLTRB(18, 14, 12, bottom),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: details),
                ?trailing,
              ],
            ),
          );
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (focused && television) _reveal(context);
      },
      child: GroupCard(
        children: [
          InkWell(
            onTap: television ? null : onTap,
            child: Column(
              children: [
                header,
                if (footer) ...[
                  Divider(
                    height: 1,
                    indent: 18,
                    endIndent: 18,
                    color: theme.colorScheme.outlineVariant.withValues(
                      alpha: 0.6,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                    child: Row(
                      spacing: 8,
                      children: [...leading, const Spacer(), ...actions],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _televisionDetails(Widget details, double bottom) {
    final padded = Padding(
      padding: EdgeInsets.fromLTRB(18, 14, 12, bottom),
      child: details,
    );
    final tap = onTap;
    if (tap == null) return padded;
    return TileFocus(
      builder: (focusNode) =>
          InkWell(focusNode: focusNode, onTap: tap, child: padded),
    );
  }
}

ButtonStyle _cardButton(ColorScheme colors, {bool primary = false}) =>
    FilledButton.styleFrom(
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      backgroundColor: primary ? colors.primaryContainer : null,
      foregroundColor: primary ? colors.onPrimaryContainer : null,
    );

class _InstalledCard extends StatelessWidget {
  const _InstalledCard({
    super.key,
    required this.module,
    required this.update,
    required this.enabled,
    required this.onToggle,
    required this.admin,
    required this.revision,
    required this.onDetails,
    required this.onUpdate,
    required this.onUninstall,
  });
  final SourceModule module;
  final ModuleIndexEntry? update;
  final bool enabled;
  final ValueChanged<bool>? onToggle;
  final bool admin;
  final int revision;
  final VoidCallback onDetails;
  final VoidCallback? onUpdate;
  final VoidCallback? onUninstall;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final television = AppScope.of(context).television;
    final card = _ModuleCard(
      name: module.name,
      adult: module.adult,
      version: module.version,
      id: module.id,
      body: [
        if (module.error.isNotEmpty)
          Text(module.error, style: TextStyle(color: colors.error))
        else ...[
          if (module.description.isNotEmpty) Text(module.description),
          if (update case final update?)
            Text(
              tr('可更新到 {0}', [update.version]),
              style: TextStyle(color: colors.primary),
            ),
        ],
      ],
      trailing: television
          ? null
          : FocusRing(
              radius: 20,
              child: Switch(value: enabled, onChanged: onToggle),
            ),
      onTap: onDetails,
      leading: [
        if (!television && sourceAccountAvailable(module.id))
          SourceAccountButton(
            key: ValueKey(module.id),
            source: module.id,
            sourceName: module.name,
            admin: admin,
            revision: revision,
            style: _cardButton(colors),
          ),
      ],
      actions: television
          ? const []
          : [
              if (update != null) ...[
                FocusRing(
                  radius: 20,
                  child: FilledButton.tonalIcon(
                    style: _cardButton(colors, primary: true),
                    onPressed: onUpdate,
                    icon: const Icon(Icons.cloud_upload_outlined),
                    label: Text(tr('更新')),
                  ),
                ),
                FocusRing(
                  radius: 20,
                  child: IconButton.filledTonal(
                    visualDensity: VisualDensity.compact,
                    tooltip: tr('卸载'),
                    onPressed: onUninstall,
                    icon: const Icon(Icons.delete_outline_rounded),
                  ),
                ),
              ] else
                FocusRing(
                  radius: 20,
                  child: FilledButton.tonalIcon(
                    style: _cardButton(colors),
                    onPressed: onUninstall,
                    icon: const Icon(Icons.delete_outline_rounded),
                    label: Text(tr('卸载')),
                  ),
                ),
            ],
    );
    return television && !enabled ? Opacity(opacity: 0.4, child: card) : card;
  }
}

class _IndexCard extends StatelessWidget {
  const _IndexCard({
    required this.entry,
    required this.records,
    required this.onInstall,
    this.onDownload,
  });
  final ModuleIndexEntry entry;
  final String? records;
  final VoidCallback? onInstall;
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return _ModuleCard(
      name: entry.name,
      adult: entry.adult,
      version: entry.version,
      id: entry.id,
      body: [
        if (entry.description.isNotEmpty) Text(entry.description),
        if (records != null)
          Text(
            tr('待恢复：{0}', [records]),
            style: TextStyle(color: colors.primary),
          ),
      ],
      trailing: FocusRing(
        radius: 20,
        child: FilledButton.tonalIcon(
          style: _cardButton(colors, primary: true),
          onPressed: onInstall,
          icon: const Icon(Icons.download_rounded),
          label: Text(tr('安装')),
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: OutlinedButton.icon(
            onPressed: onDownload,
            icon: const Icon(Icons.save_alt_rounded, size: 18),
            label: Text(tr('下载到本地')),
          ),
        ),
      ],
    );
  }
}

class _ModuleTitle extends StatelessWidget {
  const _ModuleTitle(this.text, {required this.adult});
  final String text;
  final bool adult;

  @override
  Widget build(BuildContext context) {
    if (!adult) return Text(text);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Row(
      spacing: 8,
      children: [
        Flexible(child: Text(text)),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: colors.errorContainer,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            tr('限制级'),
            style: theme.textTheme.labelSmall?.copyWith(
              color: colors.onErrorContainer,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }
}

List<(String, String, int, bool, bool)> _moduleFacts(
  SourceModule module, {
  required bool install,
}) {
  final version = module.version.isEmpty ? tr('未标注') : module.version;
  final dynamicHosts = module.dynamicHosts;
  return [
    (
      tr('版本'),
      install && module.installed
          ? '${module.previous.isEmpty ? tr('未标注') : module.previous} → $version'
          : version,
      1,
      false,
      false,
    ),
    (tr('标识'), module.id, 1, false, false),
    (tr('内容分级'), module.adult ? tr('限制级') : tr('非限制级'), 1, false, false),
    (
      tr('可访问的域名'),
      module.hosts.isEmpty ? tr('无') : module.hosts.join('\n'),
      1,
      false,
      true,
    ),
    if (dynamicHosts != null)
      (
        tr('动态域名'),
        describeDynamicHostPolicy(module),
        3,
        isDynamicHostWarning(module),
        false,
      ),
    if (!install && dynamicHosts != null)
      (
        tr('当前动态域名'),
        dynamicHosts.active.isEmpty
            ? tr('尚未获取')
            : dynamicHosts.active.join('\n'),
        1,
        false,
        true,
      ),
    (
      tr('提供的功能'),
      [
        tr('目录、详情和播放'),
        for (final name in module.capabilities)
          moduleCapabilityNames[name] ?? name,
      ].join(tr('、')),
      2,
      false,
      false,
    ),
  ];
}

class _ModuleFact extends StatelessWidget {
  const _ModuleFact(this.title, this.body, {this.warning = false});
  final String title;
  final String body;
  final bool warning;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4,
      children: [
        Text(title, style: Theme.of(context).textTheme.labelLarge),
        Text(
          body,
          style: warning
              ? TextStyle(color: Theme.of(context).colorScheme.error)
              : null,
        ),
      ],
    ),
  );
}

class _ModuleDetails extends StatelessWidget {
  const _ModuleDetails({
    required this.module,
    required this.install,
    this.notes = const [],
  });
  final SourceModule module;
  final bool install;
  final List<Widget> notes;

  @override
  Widget build(BuildContext context) {
    final television = AppScope.of(context).television;
    final theme = Theme.of(context);
    final label = theme.textTheme.labelLarge;
    final facts = _moduleFacts(module, install: install);
    final content = SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: television ? 4 : 0,
        children: [
          if (install && module.bundled)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                tr('这是内置站源的新版本：安装会替换内置版本，卸载后会恢复随包内置的那一份。'),
                style: TextStyle(color: theme.colorScheme.primary),
              ),
            ),
          if (module.isCatvod)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                tr('这是 FongMi JS 爬虫：它可访问任意公网网站（内网与本地地址已禁止），请只安装你信任的来源。'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          ...notes,
          if (module.description.isNotEmpty)
            television
                ? _FoldedText(module.description, maxLines: 3)
                : Text(module.description),
          if (television)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Table(
                columnWidths: const {0: IntrinsicColumnWidth()},
                defaultVerticalAlignment: TableCellVerticalAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  for (final (title, body, lines, warning, list) in facts)
                    TableRow(
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(right: 24, bottom: 12),
                          child: Text(title, style: label),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: DefaultTextStyle.merge(
                            style: warning
                                ? TextStyle(color: theme.colorScheme.error)
                                : null,
                            child: _FoldedText(
                              body,
                              maxLines: lines,
                              list: list && body.contains('\n'),
                            ),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            )
          else
            for (final (title, body, _, warning, _) in facts)
              _ModuleFact(title, body, warning: warning),
        ],
      ),
    );
    return television ? SizedBox(width: 600, child: content) : content;
  }
}

class _FoldedText extends StatelessWidget {
  const _FoldedText(this.text, {required this.maxLines, this.list = false});
  final String text;
  final int maxLines;
  final bool list;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final items = list ? text.split('\n') : [text];
      final shown = items.first;
      final suffix = items.length > 1 ? ' +${items.length - 1}' : null;
      final painter = TextPainter(
        text: TextSpan(text: shown, style: DefaultTextStyle.of(context).style),
        maxLines: maxLines,
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout(maxWidth: constraints.maxWidth);
      final folded = suffix != null || painter.didExceedMaxLines;
      painter.dispose();
      final label = Text(
        shown,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
      );
      final content = suffix == null
          ? label
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child: label),
                Text(suffix),
              ],
            );
      if (!folded) return content;
      return FocusRing(
        radius: 8,
        scale: 1,
        child: InkWell(
          focusColor: Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          onTap: () => showDialog<void>(
            context: context,
            builder: (_) => _FullTextDialog(text),
          ),
          child: content,
        ),
      );
    },
  );
}

class _FullTextDialog extends StatefulWidget {
  const _FullTextDialog(this.text);
  final String text;

  @override
  State<_FullTextDialog> createState() => _FullTextDialogState();
}

class _FullTextDialogState extends State<_FullTextDialog> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(KeyEvent event) {
    final step = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => -120.0,
      LogicalKeyboardKey.arrowDown => 120.0,
      _ => null,
    };
    if (event is KeyUpEvent || step == null || !_scroll.hasClients) {
      return KeyEventResult.ignored;
    }
    final position = _scroll.position;
    _scroll.animateTo(
      (position.pixels + step).clamp(0, position.maxScrollExtent),
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOut,
    );
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    content: SizedBox(
      width: 600,
      child: Focus(
        autofocus: true,
        onKeyEvent: (_, event) => _onKey(event),
        child: SingleChildScrollView(
          controller: _scroll,
          child: Text(widget.text),
        ),
      ),
    ),
  );
}

class _InstalledDialog extends StatelessWidget {
  const _InstalledDialog({required this.module, this.warning});
  final SourceModule module;
  final String? warning;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(tr('{0} 已安装', [module.name])),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10,
        children: [
          Text(tr('版本 {0} · 标识 {1}', [module.version, module.id])),
          if (module.bundled)
            Text(
              tr('已替换内置站源，卸载后会恢复随包内置的版本。'),
              style: TextStyle(color: colors.primary),
            ),
          if (warning case final warning?)
            Text(warning, style: TextStyle(color: colors.error)),
        ],
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr('知道了')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, true),
            child: Text(tr('立即切换')),
          ),
        ),
      ],
    );
  }
}

class _ModuleDialog extends StatelessWidget {
  const _ModuleDialog({
    required this.module,
    required this.install,
    this.onExport,
  });
  final SourceModule module;
  final bool install;
  final VoidCallback? onExport;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(
      !install
          ? module.name
          : module.installed
          ? tr('更新 {0}？', [module.name])
          : tr('安装 {0}？', [module.name]),
    ),
    content: _ModuleDetails(module: module, install: install),
    actions: [
      if (install) ...[
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr('取消')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(module.installed ? tr('更新') : tr('安装')),
          ),
        ),
      ] else ...[
        FocusRing(
          radius: 20,
          child: TextButton(onPressed: onExport, child: Text(tr('导出模块'))),
        ),
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context),
            child: Text(tr('关闭')),
          ),
        ),
      ],
    ],
  );
}

class _ModuleMenu extends StatelessWidget {
  const _ModuleMenu({
    required this.module,
    required this.update,
    required this.enabled,
    required this.onToggle,
    required this.admin,
    required this.onUpdate,
    required this.onUninstall,
    this.onExport,
  });
  final SourceModule module;
  final ModuleIndexEntry? update;
  final bool enabled;
  final ValueChanged<bool>? onToggle;
  final bool admin;
  final VoidCallback? onUpdate;
  final VoidCallback? onUninstall;
  final VoidCallback? onExport;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final toggle = onToggle;
    return AlertDialog(
      title: Text(module.name),
      content: _ModuleDetails(
        module: module,
        install: false,
        notes: [
          if (module.error.isNotEmpty)
            Text(module.error, style: TextStyle(color: colors.error)),
          if (update case final update?)
            Text(
              tr('可更新到 {0}', [update.version]),
              style: TextStyle(color: colors.primary),
            ),
        ],
      ),
      actions: [
        if (sourceAccountAvailable(module.id))
          SourceAccountButton(
            source: module.id,
            sourceName: module.name,
            admin: admin,
          ),
        if (update != null)
          FocusRing(
            radius: 20,
            child: FilledButton.tonalIcon(
              onPressed: onUpdate,
              icon: const Icon(Icons.cloud_upload_outlined),
              label: Text(tr('更新')),
            ),
          ),
        FocusRing(
          radius: 20,
          child: FilledButton.tonalIcon(
            onPressed: onExport,
            icon: const Icon(Icons.save_alt_rounded),
            label: Text(tr('导出')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton.tonalIcon(
            autofocus: toggle == null,
            onPressed: onUninstall,
            icon: const Icon(Icons.delete_outline_rounded),
            label: Text(tr('卸载')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton.tonalIcon(
            autofocus: true,
            onPressed: toggle == null ? null : () => toggle(!enabled),
            icon: Icon(
              enabled
                  ? Icons.block_rounded
                  : Icons.check_circle_outline_rounded,
            ),
            label: Text(enabled ? tr('禁用') : tr('启用')),
          ),
        ),
      ],
    );
  }
}

class _AddressDialog extends StatefulWidget {
  const _AddressDialog();

  @override
  State<_AddressDialog> createState() => _AddressDialogState();
}

class _AddressDialogState extends State<_AddressDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.pop(context, _controller.text.trim());

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('从地址安装')),
    content: FormTextField(
      controller: _controller,
      autofocus: true,
      url: true,
      decoration: const InputDecoration(hintText: 'https://…/module.zip'),
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('取消')),
        ),
      ),
      FocusRing(
        radius: 20,
        child: FilledButton(onPressed: _submit, child: Text(tr('下一步'))),
      ),
    ],
  );
}

class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) => const Padding(
    padding: EdgeInsets.all(24),
    child: Center(child: CircularProgressIndicator()),
  );
}

class _Note extends StatelessWidget {
  const _Note(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
        height: 1.6,
      ),
    ),
  );
}

class _CompareSelection {
  const _CompareSelection({
    this.install = const [],
    this.download = const [],
    this.export = const [],
  });
  final List<ModuleIndexEntry> install;
  final List<ModuleIndexEntry> download;
  final List<SourceModule> export;
}

/// 对比结果对话框：逐项勾选，默认只勾「本地没有」的模块，
/// 已安装的默认不勾，做到差异化安装；本地已有的模块可以勾出来导出成 zip。
class _CompareDialog extends StatefulWidget {
  const _CompareDialog({
    required this.onlineCount,
    required this.localCount,
    required this.sameCount,
    required this.warning,
    required this.added,
    required this.onlineAhead,
    required this.conflicts,
    required this.localAhead,
    required this.removed,
    required this.localModules,
    required this.localDigests,
  });
  final int onlineCount;
  final int localCount;
  final int sameCount;
  final String warning;
  final List<ModuleIndexEntry> added;
  final List<({SourceModule local, ModuleIndexEntry online})> onlineAhead;
  final List<({SourceModule local, ModuleIndexEntry online})> conflicts;
  final List<({SourceModule local, ModuleIndexEntry online})> localAhead;
  final List<SourceModule> removed;
  final List<SourceModule> localModules;
  final Map<String, String> localDigests;

  @override
  State<_CompareDialog> createState() => _CompareDialogState();
}

class _CompareDialogState extends State<_CompareDialog> {
  final _selectedOnline = <String>{};
  final _selectedLocal = <String>{};

  @override
  void initState() {
    super.initState();
    // 差异化安装：默认只勾本地没有的，已安装的一律不勾。
    for (final entry in widget.added) {
      _selectedOnline.add(entry.id);
    }
  }

  List<ModuleIndexEntry> _online(
    List<({SourceModule local, ModuleIndexEntry online})> pairs,
  ) => [
    for (final pair in pairs)
      if (_selectedOnline.contains(pair.online.id)) pair.online,
  ];

  List<ModuleIndexEntry> get _installEntries => [
    for (final entry in widget.added)
      if (_selectedOnline.contains(entry.id)) entry,
    ..._online(widget.onlineAhead),
    ..._online(widget.conflicts),
  ];

  List<ModuleIndexEntry> get _downloadEntries => _installEntries;

  List<SourceModule> get _exportEntries => [
    for (final module in widget.localModules)
      if (_selectedLocal.contains(module.id)) module,
  ];

  void _toggle(String key, bool value) => setState(() {
    if (key.startsWith('online:')) {
      final id = key.substring(7);
      value ? _selectedOnline.add(id) : _selectedOnline.remove(id);
    } else {
      final id = key.substring(6);
      value ? _selectedLocal.add(id) : _selectedLocal.remove(id);
    }
  });

  bool _on(String key) => key.startsWith('online:')
      ? _selectedOnline.contains(key.substring(7))
      : _selectedLocal.contains(key.substring(6));

  void _selectAllMissing() => setState(() {
    _selectedOnline
      ..clear()
      ..addAll([for (final entry in widget.added) entry.id]);
    _selectedLocal.clear();
  });

  void _clear() => setState(() {
    _selectedOnline.clear();
    _selectedLocal.clear();
  });

  Widget _row({
    required String key,
    required String title,
    String? subtitle,
    bool danger = false,
  }) => CheckboxListTile(
    value: _on(key),
    onChanged: (value) => _toggle(key, value ?? false),
    dense: true,
    controlAffinity: ListTileControlAffinity.leading,
    contentPadding: EdgeInsets.zero,
    title: Text(title, style: const TextStyle(fontSize: 14)),
    subtitle: subtitle == null
        ? null
        : Text(
            subtitle,
            style: TextStyle(
              fontSize: 12,
              color: danger ? Theme.of(context).colorScheme.error : null,
            ),
          ),
  );

  Widget _group(String title, Widget child) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
        child,
      ],
    ),
  );

  Widget _info(String text) => Padding(
    padding: const EdgeInsets.only(top: 2),
    child: Text(text, style: Theme.of(context).textTheme.bodySmall),
  );

  @override
  Widget build(BuildContext context) {
    final installCount = _installEntries.length;
    final downloadCount = _downloadEntries.length + _exportEntries.length;
    return AlertDialog(
      title: Text(tr('在线与本地模块对比')),
      content: SizedBox(
        width: 520,
        height: MediaQuery.sizeOf(context).height * 0.6,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              tr('在线 {0} 个，本地 {1} 个，版本一致 {2} 个', [
                widget.onlineCount,
                widget.localCount,
                widget.sameCount,
              ]),
            ),
            if (widget.warning.isNotEmpty)
              Text(
                widget.warning,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            Text(
              tr('默认只勾本地没有的模块；冲突和「在线已移除」不会自动处理，勾选后才写盘。'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            Row(
              children: [
                TextButton(
                  onPressed: _selectAllMissing,
                  child: Text(tr('只勾未安装')),
                ),
                TextButton(onPressed: _clear, child: Text(tr('全部取消'))),
                const Spacer(),
                Text(tr('已选 {0} 项', [installCount + _exportEntries.length])),
              ],
            ),
            Expanded(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _group(
                      tr('在线新增（本地没有）'),
                      widget.added.isEmpty
                          ? _info(tr('没有新增模块'))
                          : Column(
                              children: [
                                for (final entry in widget.added)
                                  _row(
                                    key: 'online:${entry.id}',
                                    title:
                                        '${entry.name} · ${entry.version} · ${entry.id}',
                                  ),
                              ],
                            ),
                    ),
                    _group(
                      tr('在线更新（在线版本更高）'),
                      widget.onlineAhead.isEmpty
                          ? _info(tr('没有可更新的模块'))
                          : Column(
                              children: [
                                for (final pair in widget.onlineAhead)
                                  _row(
                                    key: 'online:${pair.online.id}',
                                    title:
                                        '${pair.local.name} · 本地 ${pair.local.version} → 在线 ${pair.online.version}',
                                    subtitle: tr('勾选后会用在线版本覆盖本地'),
                                  ),
                              ],
                            ),
                    ),
                    _group(
                      tr('冲突（同版本但内容不同）'),
                      widget.conflicts.isEmpty
                          ? _info(tr('没有冲突'))
                          : Column(
                              children: [
                                for (final pair in widget.conflicts)
                                  _row(
                                    key: 'online:${pair.online.id}',
                                    title:
                                        '${pair.local.name} · ${pair.local.version}',
                                    subtitle: tr('本地 {0} / 在线 {1}，勾选会覆盖本地改动', [
                                      widget.localDigests[pair.local.id]
                                              ?.substring(0, 8) ??
                                          tr('未知'),
                                      pair.online.codeHash.substring(0, 8),
                                    ]),
                                    danger: true,
                                  ),
                              ],
                            ),
                    ),
                    _group(
                      tr('本地更新（本地版本更高）'),
                      widget.localAhead.isEmpty
                          ? _info(tr('没有本地更新的模块'))
                          : Column(
                              children: [
                                for (final pair in widget.localAhead)
                                  _info(
                                    '${pair.local.name} · 本地 ${pair.local.version} 高于在线 ${pair.online.version}',
                                  ),
                              ],
                            ),
                    ),
                    _group(
                      tr('在线已移除（本地保留）'),
                      widget.removed.isEmpty
                          ? _info(tr('在线仓库里的模块都在'))
                          : Column(
                              children: [
                                for (final module in widget.removed)
                                  _info(
                                    '${module.name} · ${module.version} · ${module.id}',
                                  ),
                              ],
                            ),
                    ),
                    _group(
                      tr('本地已有（勾选可导出为 zip）'),
                      widget.localModules.isEmpty
                          ? _info(tr('本地还没有模块'))
                          : Column(
                              children: [
                                for (final module in widget.localModules)
                                  _row(
                                    key: 'local:${module.id}',
                                    title:
                                        '${module.name} · ${module.version} · ${module.id}',
                                    subtitle: module.bundled
                                        ? tr('随包内置，导出后可直接再安装')
                                        : tr('已安装，导出的是当前本地文件'),
                                  ),
                              ],
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            autofocus: true,
            onPressed: downloadCount == 0
                ? null
                : () => Navigator.pop(
                    context,
                    _CompareSelection(
                      download: _downloadEntries,
                      export: _exportEntries,
                    ),
                  ),
            child: Text(tr('下载选中（{0}）', [downloadCount])),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            onPressed: installCount == 0
                ? null
                : () => Navigator.pop(
                    context,
                    _CompareSelection(install: _installEntries),
                  ),
            child: Text(tr('安装选中（{0}）', [installCount])),
          ),
        ),
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr('关闭')),
          ),
        ),
      ],
    );
  }
}
