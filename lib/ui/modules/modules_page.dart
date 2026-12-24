import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lpinyin/lpinyin.dart';
import 'package:path/path.dart' as path_lib;
import 'package:path_provider/path_provider.dart';

import '../../app_language.dart';
import '../../app_permissions.dart';
import '../../app_updater.dart';
import '../../catalog_sort.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../python_spider_host.dart';
import '../../source_modules.dart';
import '../app_scope.dart';
import '../mine/vod_config_page.dart';
import '../settings/settings_rows.dart';
import 'module_export.dart';
import 'module_bundle.dart';
import 'module_hotload.dart';
import 'module_install.dart';
import '../widgets/bar_button.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';
import '../widgets/tv_focus_sections.dart';
import '../widgets/scan_input_dialog.dart';
import '../../remote/remote_protocol.dart' show isValidConfigPushUrl;

class ModulesPage extends StatefulWidget {
  const ModulesPage({super.key, required this.store});
  final LocalStore store;

  @override
  State<ModulesPage> createState() => _ModulesPageState();
}

/// 判整包：已确认整包但过大/损坏时 parse 层抛中文
/// FormatException，转成界面直接显示的 AppFailure。
bool _isModuleBundle(Uint8List bytes) {
  try {
    return parseModuleBundle(bytes) != null;
  } on FormatException catch (failure) {
    throw AppFailure(failure.message);
  }
}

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

/// 运行时页签 = 已内置的爬虫引擎（Python/JS 两个，只读展示，
/// 不再下载）；已安装页签集中管已装的
/// 站源模块（禁用/卸载）。播放引擎（MPV/ExoPlayer）随应用内置、
/// 不单独列；Node/QuickJS 与 JS 引擎重复，BD-J/Thunder 未集成，
/// 都不列占位行。FongMi 接口站点不在这里管：「模块 › 仓库与接口」
/// 输入接口、启禁站点，与这里的站源模块互不冲突。
// 在线仓库与影视配置合并一页「仓库与接口」：一个输入框
// 自动识别接口/仓库地址，相同功能不再两个页签。
List<String> _tabLabelsFor(bool transformed) =>
    transformed ? [tr('运行时'), tr('已安装'), tr('仓库与接口'), tr('热加载')] : [tr('已安装')];

/// 已安装列表排序。默认顺序 = 现有列表顺序（站源顺序 sourceOrder，
/// 配置导入/手动排序），不打乱老用户习惯；其余为用户主动切换，
/// 只改本页展示顺序，不动站源列表顺序/启用状态。
enum _InstalledSort { defaultOrder, enabledFirst, name, recent }

extension on _InstalledSort {
  String get label => switch (this) {
    _InstalledSort.defaultOrder => tr('默认顺序'),
    _InstalledSort.enabledFirst => tr('启用优先'),
    _InstalledSort.name => tr('按名称'),
    _InstalledSort.recent => tr('最近安装/更新'),
  };
}

class _ModulesPageState extends State<ModulesPage>
    with SingleTickerProviderStateMixin {
  List<String> get _tabLabels => _tabLabelsFor(_store.transformed);
  late final TabController _tabs;
  List<SourceModule>? _modules;
  String? _error;
  ModuleStore? _index;
  String? _indexLoadedUrl;
  String? _indexError;
  bool _busy = false;
  final _pendingSwitches = <String, bool>{};

  /// 默认仓库一键载入中（310）：地址落盘后 _indexUrl 立即
  /// 非空、合并页中段切目录，正聚焦的一键钮会被拆掉焦；
  /// 载入期间保留默认仓库段保焦，成功再切目录并落焦。
  bool _loadingDefaultRepo = false;
  bool _exportCancelled = false;
  final _exportProgress = ValueNotifier<String>('');
  List<ModuleArchiveFile>? _archives;
  String? _archiveError;
  String _archiveAccess = 'media';
  ModuleDirectories? _directories;
  bool _scanningArchives = false;
  final _archiveSelected = <String>{};

  /// 在线仓库不预置、不默认显示：用户在配置地址输入
  /// index.json 载入后才显示模块（像加载配置接口），
  /// 清除接口后模块消失。旧版预置仓库选择无载入标记，
  /// 不再默认展示。
  String? get _indexUrl {
    if (!_store.transformed) return null;
    if (_store.preferences.getBool('moduleIndexLoaded') != true) return null;
    final saved = _store.preferences.getString('moduleIndexUrl');
    if (saved != null &&
        saved.startsWith('http') &&
        Uri.tryParse(saved)?.path.toLowerCase().endsWith('/index.json') ==
            true) {
      return saved;
    }
    return null;
  }

  /// 需登录模块默认过滤隐藏（Jordan：需登录的不要了），
  /// 开关打开才显示，显示时标注「需登录 · 已下线」且不可安装。
  bool get _showLoginModules =>
      _store.preferences.getBool('showLoginModules') ?? false;

  Future<void> _setShowLoginModules(bool value) async {
    await _store.preferences.setBool('showLoginModules', value);
    if (mounted) setState(() {});
  }

  /// 已安装排序选择，持久化在本机偏好；没选过/值无效都回默认顺序。
  _InstalledSort get _installedSort => _InstalledSort.values.firstWhere(
    (sort) => sort.name == _store.preferences.getString('installedModuleSort'),
    orElse: () => _InstalledSort.defaultOrder,
  );

  Future<void> _setInstalledSort(_InstalledSort sort) async {
    await _store.preferences.setString('installedModuleSort', sort.name);
    if (mounted) setState(() {});
  }

  /// 模块模型没有安装/更新时间：首次见到或版本变化时在本机记一笔
  /// （id → 时刻+版本），「最近安装/更新」按它排。老模块首次记录
  /// 同一时刻、保持原相对顺序，之后新装/升级的自然靠前；
  /// 同版本覆盖安装测不出来，仍按上次记录。
  Map<String, ({int at, String version})> get _moduleSeen {
    try {
      final raw = _store.preferences.getString('installedModuleSeenAt');
      final decoded = raw == null ? null : jsonDecode(raw);
      if (decoded is! Map) return const {};
      final seen = <String, ({int at, String version})>{};
      for (final entry in decoded.entries) {
        final record = entry.value;
        if (record is Map) {
          seen['${entry.key}'] = (
            at: record['at'] as int? ?? 0,
            version: record['version'] as String? ?? '',
          );
        }
      }
      return seen;
    } catch (_) {
      return const {};
    }
  }

  Future<void> _recordModuleSeen(List<SourceModule> modules) async {
    final seen = {..._moduleSeen};
    final now = DateTime.now().millisecondsSinceEpoch;
    final present = <String>{};
    var changed = false;
    for (final module in modules) {
      if (module.isCatvod || module.id.isEmpty) continue;
      present.add(module.id);
      if (seen[module.id]?.version != module.version) {
        seen[module.id] = (at: now, version: module.version);
        changed = true;
      }
    }
    // 列表为空多半是异常/未就绪，不清记录免得历史全丢。
    if (present.isEmpty) return;
    // 已卸载的不留记录，重装同版本也算最近安装。
    final before = seen.length;
    seen.removeWhere((id, _) => !present.contains(id));
    if (!changed && seen.length == before) return;
    try {
      await _store.preferences.setString(
        'installedModuleSeenAt',
        jsonEncode({
          for (final entry in seen.entries)
            entry.key: {'at': entry.value.at, 'version': entry.value.version},
        }),
      );
    } catch (_) {
      // 记不上只影响「最近安装/更新」排序，不挡列表加载。
    }
  }

  /// 只排已安装页的展示副本：稳定排序，同档保持现有列表相对顺序。
  List<SourceModule> _sortedInstalled(List<SourceModule> installed) {
    final sort = _installedSort;
    if (sort == _InstalledSort.defaultOrder) return installed;
    final seen = _moduleSeen;
    String nameKey(SourceModule module) {
      try {
        return PinyinHelper.getPinyin(module.name, separator: '').toLowerCase();
      } catch (_) {
        return module.name.toLowerCase();
      }
    }

    final keys = {for (final module in installed) module.id: nameKey(module)};
    int byName(SourceModule a, SourceModule b) {
      final byKey = (keys[a.id] ?? '').compareTo(keys[b.id] ?? '');
      return byKey != 0 ? byKey : naturalTitleCompare(a.name, b.name);
    }

    int compare(SourceModule a, SourceModule b) => switch (sort) {
      _InstalledSort.defaultOrder => 0,
      _InstalledSort.enabledFirst =>
        _store.sourceEnabled(a.id) == _store.sourceEnabled(b.id)
            ? byName(a, b)
            : _store.sourceEnabled(a.id)
            ? -1
            : 1,
      _InstalledSort.name => byName(a, b),
      _InstalledSort.recent => (seen[b.id]?.at ?? 0).compareTo(
        seen[a.id]?.at ?? 0,
      ),
    };
    final indexed =
        [for (var i = 0; i < installed.length; i++) (i, installed[i])]
          ..sort((a, b) {
            final comparison = compare(a.$2, b.$2);
            return comparison != 0 ? comparison : a.$1.compareTo(b.$1);
          });
    return [for (final entry in indexed) entry.$2];
  }

  Widget _installedSortRow() {
    final sort = _installedSort;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(tr('排序'), style: Theme.of(context).textTheme.titleSmall),
            for (final option in _InstalledSort.values)
              FocusRing(
                radius: 999,
                child: ChoiceChip(
                  key: ValueKey('installed-sort-${option.name}'),
                  label: Text(option.label),
                  showCheckmark: false,
                  selected: sort == option,
                  onSelected: (_) => _setInstalledSort(option),
                ),
              ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          sort == _InstalledSort.defaultOrder
              ? tr('默认顺序即手动顺序：用每行的上移/下移调整，自动保存，站源列表同序。')
              : tr('手动顺序在「默认顺序」下用上移/下移调整，切回默认顺序即按手动序。'),
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }

  /// 手动排序：默认顺序下上移/下移一格，写入 sourceOrder 持久化，
  /// 已安装列表与站源列表同序；其它排序模式只是展示副本，不动手动序。
  Future<void> _moveInstalled(
    List<SourceModule> ordered,
    int index,
    int delta,
  ) async {
    final target = index + delta;
    if (target < 0 || target >= ordered.length) return;
    final ids = [for (final module in ordered) module.id];
    final moved = ids.removeAt(index);
    ids.insert(target, moved);
    try {
      await _store.setSourceOrder(ids);
    } catch (failure) {
      _show('$failure');
      return;
    }
    await _refresh();
    // 移到首/末位后上移/下移钮禁用，正聚焦钮会掉焦：
    // 焦点悬空时落该模块开关。
    if (mounted) refocusIfLost(_installedFocus.nodeFor(moved));
  }

  final _groupsScope = FocusScopeNode(
    debugLabel: 'modules-groups',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final _detailScope = FocusScopeNode(
    debugLabel: 'modules-detail',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  late final _groupFocus = [for (final _ in _tabLabels) FocusNode()];

  LocalStore get _store => widget.store;

  AppRepository get _repository => AppScope.of(context).repository;

  // busy 与真禁用分开（296 P1）：_canInstall 只管权限，
  // busy 时控件保焦拦动作，不禁用正聚焦控件掉焦。
  bool get _canInstall => _store.profile.admin && !_store.locked;

  VoidCallback? _guard(VoidCallback action, {bool allowed = true}) => !allowed
      ? null
      : _busy
      ? () {}
      : action;

  // 删项还焦：卸载落相邻模块开关（不是其卸载钮），无
  // 存活落一键导出行；删模块包落扫描目录行。
  final _installedFocus = RemovalFocus();
  final _archiveFocus = RemovalFocus();
  final _exportFocus = FocusNode(debugLabel: 'modules-export');
  final _scanFocus = FocusNode(debugLabel: 'modules-scan');

  /// 默认仓库一键钮与载入后目录首动作焦点（310）：busy
  /// 保焦、成功整段拆除后落目录「安装全部站源」，无目录
  /// 动作（空仓/全需登录）落分组列当前签，不悬空。
  final _defaultRepoOfficialFocus = FocusNode(
    debugLabel: 'modules-default-repo-official',
  );
  final _defaultRepoPersonalFocus = FocusNode(
    debugLabel: 'modules-default-repo-personal',
  );
  final _catalogFocus = FocusNode(debugLabel: 'modules-catalog-install-all');

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: _tabLabels.length, vsync: this)
      ..addListener(_tabChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _refresh();
      if (_indexUrl != null) _loadIndex();
    });
  }

  @override
  void dispose() {
    _tabs.dispose();
    _exportProgress.dispose();
    _groupsScope.dispose();
    _detailScope.dispose();
    for (final node in _groupFocus) {
      node.dispose();
    }
    _installedFocus.dispose();
    _archiveFocus.dispose();
    _exportFocus.dispose();
    _scanFocus.dispose();
    _defaultRepoOfficialFocus.dispose();
    _defaultRepoPersonalFocus.dispose();
    _catalogFocus.dispose();
    super.dispose();
  }

  void _tabChanged() {
    if (!_tabs.indexIsChanging) setState(() {});
    // 热加载页签进页自动扫描 .zip 包。
    if (_store.transformed && _tabs.index == _tabLabels.length - 1) {
      _scanArchives();
    }
  }

  Future<void> _scanArchives() async {
    if (_scanningArchives) return;
    setState(() => _scanningArchives = true);
    try {
      // 存储权限用时申请：进热加载页签才弹（只弹一次）；新系统
      // 弹不了框，靠下方「全部文件访问」设置引导，不阻塞扫描。
      await AppPermissions.requestWhenNeeded(AppPermission.storage);
      final access = await moduleArchiveAccess();
      final files = await listModuleArchives();
      ModuleDirectories? directories;
      try {
        directories = await moduleDirectories();
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _archiveAccess = access;
        _archives = files;
        _archiveSelected.removeWhere(
          (location) => !files.any((file) => file.location == location),
        );
        _directories = directories ?? _directories;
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
    // 去系统设置开了全部文件访问，回到软件自动重扫，不用再点一次。
    await AppPermissions.waitForResume();
    if (mounted) await _scanArchives();
  }

  Future<void> _refresh() async {
    try {
      final modules = await _repository.modules();
      await _recordModuleSeen(modules);
      if (mounted) {
        setState(() {
          _modules = modules;
          _error = null;
        });
      }
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    }
  }

  var _indexGeneration = 0;

  Future<void> _loadIndex() async {
    final generation = ++_indexGeneration;
    final url = _indexUrl;
    if (url == null) return;
    // 同一仓库刷新保留旧列表展示，不先清后拉；切仓库才清。
    final keepOld = _indexLoadedUrl == url && _index != null;
    setState(() {
      if (!keepOld) _index = null;
      _indexError = null;
    });
    try {
      final index = await _repository.moduleIndex(url: url);
      // 快速切仓库时旧请求后返回不能覆盖新仓库列表。
      if (mounted && generation == _indexGeneration) {
        setState(() {
          _index = keepModuleIndexOnRefresh(
            _index,
            _indexLoadedUrl,
            url,
            index,
          );
          _indexLoadedUrl = url;
        });
      }
    } catch (failure) {
      if (mounted && generation == _indexGeneration) {
        // 刷新失败旧列表继续显示，只在上方提示错误。
        setState(() => _indexError = '$failure');
      }
    }
  }

  void _show(String message) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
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
        url: _indexUrl ?? '',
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
    // 装完不再弹「立即切换」框打断操作：SnackBar 提示，
    // 想切点动作按钮即可（已是当前站源则不给动作）。
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            [
              warning ?? tr('{0} 已安装', [module.name]),
              if (module.bundled) tr('已替换内置站源，卸载后会恢复随包内置的版本。'),
            ].join('\n'),
          ),
          action: _store.source == module.id
              ? null
              : SnackBarAction(
                  label: tr('立即切换'),
                  onPressed: () async {
                    try {
                      await _store.setSource(module.id);
                      _show(tr('已切换到 {0}', [module.name]));
                    } catch (_) {
                      _show(tr('未能切换站源，请重试'));
                    }
                  },
                ),
        ),
      );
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
          indexUrl: _indexUrl ?? '',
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
        allowedExtensions: ['zip', 'idjplugin'],
      );
    } on PlatformException catch (error) {
      if (error.code == 'explorer_not_found') {
        throw AppFailure(tr('当前设备没有系统文件管理器，请使用「输入下载地址」'));
      }
      rethrow;
    }
    if (file == null) return;
    var location = file.path;
    if (location == null) {
      final size = await file.length();
      if (size == null || size > 128 * 1024 * 1024) {
        throw AppFailure(tr('安装包过大或无法读取'));
      }
      location = path_lib.join(
        (await getApplicationCacheDirectory()).path,
        'module-picked.zip',
      );
      await File(location).writeAsBytes(await file.readAsBytes());
    }
    final String resolvedLocation = location;
    if (await File(resolvedLocation).length() > moduleArchiveMaxBytes) {
      throw AppFailure(tr('安装包过大，请拆成多个整包或逐个导入模块包'));
    }
    final bytes = await File(resolvedLocation).readAsBytes();
    if (_isModuleBundle(bytes)) {
      final count = await installModuleArchiveBytes(
        _repository,
        _store,
        bytes,
        name: path_lib.basename(resolvedLocation),
      );
      _show(tr('已安装 {0} 个模块', [count]));
      return;
    }
    await _install(await _repository.prepareModule(file: resolvedLocation));
  });

  Future<void> _installAddress() async {
    final address = await showDialog<String>(
      context: context,
      builder: (_) => _AddressDialog(store: _store),
    );
    if (address == null || address.isEmpty) return;
    await _run(
      () async => _install(await _repository.prepareModule(url: address)),
    );
  }

  Future<void> _download(ModuleIndexEntry entry) => _run(() async {
    final path = await downloadModuleArchive(
      _repository,
      entry,
      indexUrl: _indexUrl ?? '',
    );
    if (!mounted) return;
    await _scanArchives();
    if (!mounted) return;
    await _showArchivePath(tr('已下载 {0}', [entry.name]), path);
  });

  Future<void> _openArchiveDirectory(String directory) async {
    try {
      if (AppUpdater.supported && directory == androidModuleArchivePath) {
        await AppUpdater.openArchiveDirectory();
      } else if (Platform.isWindows) {
        await Process.run('explorer', [directory]);
      } else if (Platform.isMacOS) {
        await Process.run('open', [directory]);
      } else if (Platform.isLinux) {
        await Process.run('xdg-open', [directory]);
      } else {
        throw StateError('unsupported');
      }
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: directory));
      _show(tr('无法打开目录，请按上面路径在文件管理器里找'));
    }
  }

  Future<void> _showArchivePath(String title, String path, {String? note}) {
    final first = path.split('\n').first.trim();
    final directory = path_lib.dirname(first);
    return showDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(tr('保存目录'), style: Theme.of(dialog).textTheme.titleSmall),
              const SizedBox(height: 4),
              SelectableText(directory),
              const SizedBox(height: 12),
              Text(tr('文件完整路径'), style: Theme.of(dialog).textTheme.titleSmall),
              const SizedBox(height: 4),
              SelectableText(path),
              const SizedBox(height: 12),
              if (note != null && note.isNotEmpty) ...[
                SelectableText(note),
                const SizedBox(height: 12),
              ],
              Text(
                tr('这个目录就是「热加载」页签扫描的目录：回到热加载页签就能扫到并安装，也可以用「选择本地文件」安装。'),
                style: Theme.of(dialog).textTheme.bodySmall,
              ),
            ],
          ),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () {
                Clipboard.setData(ClipboardData(text: path));
                Navigator.pop(dialog);
                _show(tr('路径已复制'));
              },
              child: Text(tr('复制路径')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () {
                Navigator.pop(dialog);
                _openArchiveDirectory(directory);
              },
              child: Text(tr('打开目录')),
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
  }

  EdgeInsets _listPadding(double width) {
    if (AppScope.of(context).television) {
      // 308 审计：限宽 680 在 1080p 详情区右侧空近 900，
      // 与「我的」大面积空白同类；放宽到 980，行尾开关
      // 仍在一屏视线内，720p 详情区约 900 不受影响。
      final extra = width - 24 - televisionInset - 980;
      return EdgeInsets.fromLTRB(
        24,
        8,
        televisionInset + (extra > 0 ? extra : 0),
        27,
      );
    }
    // PC/平板同理：640 窄列居中两侧大片空白，放宽 860；
    // 手机宽不足时 side 钳 16，版式不变。
    final side = ((width - 860) / 2).clamp(16.0, double.infinity);
    // 最后一行模块不被虚拟键/手势条遮住。
    return EdgeInsets.fromLTRB(
      side,
      8,
      side,
      24 + MediaQuery.paddingOf(context).bottom,
    );
  }

  Widget _list(List<Widget> children) => LayoutBuilder(
    builder: (_, constraints) => ListView.separated(
      padding: _listPadding(constraints.maxWidth),
      itemCount: children.length,
      itemBuilder: (_, index) => children[index],
      separatorBuilder: (_, _) => const SizedBox(height: 8),
    ),
  );

  Future<void> _compare() async {
    setState(() => _busy = true);
    try {
      final index = await _repository.moduleIndex(url: _indexUrl ?? '');
      final modules = await _repository.modules();
      await _recordModuleSeen(modules);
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
      ModuleDirectories? directories;
      try {
        directories = await moduleDirectories();
      } catch (_) {}
      if (directories != null && mounted) {
        setState(() => _directories = directories);
      }
      if (!mounted) return;
      final selection = await showDialog<_CompareSelection>(
        context: context,
        builder: (dialog) => _CompareDialog(
          onlineCount: latest.length,
          localCount: modules.length,
          sameCount: same < 0 ? 0 : same,
          warning: '',
          added: added,
          onlineAhead: onlineAhead,
          conflicts: conflicts,
          localAhead: localAhead,
          removed: removed,
          installedPath: directories?.installedPath ?? '',
          localDigests: {
            for (final entry in digests.entries) entry.key: entry.value.code,
          },
        ),
      );
      if (selection == null) return;
      if (selection.download.isNotEmpty) {
        await _downloadSelection(selection.download);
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
          indexUrl: _indexUrl ?? '',
          canContinue: () =>
              _store.profile.admin &&
              !_store.locked &&
              _store.profileEpoch == epoch,
        )).message,
      ),
    );
  }

  /// 勾选执行：在线模块下载成 zip，落到热加载扫描目录。
  Future<void> _downloadSelection(List<ModuleIndexEntry> online) async {
    if (online.isEmpty) {
      _show(tr('没有选中任何模块'));
      return;
    }
    setState(() => _busy = true);
    final saved = <String>[];
    try {
      for (final entry in online) {
        saved.add(
          await downloadModuleArchive(
            _repository,
            entry,
            indexUrl: _indexUrl ?? '',
          ),
        );
      }
    } catch (failure) {
      _show('$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (saved.isEmpty || !mounted) return;
    await _scanArchives();
    if (!mounted) return;
    await _showArchivePath(
      tr('已下载 {0} 个模块包', [saved.length]),
      saved.join('\n'),
    );
  }

  /// 导出/打包进度弹窗：可取消。取消只停后续模块，已完成的
  /// 仍打成整包并在结果里列失败/未处理清单，不白忙。
  // 导出进度弹窗路由（302 F）：完成时只关它自己，
  // BACK 已关/被别的路由盖住时绝不 root pop 误退整页。
  Route<void>? _exportRoute;

  void _showExportProgress(String title) {
    _exportCancelled = false;
    _exportProgress.value = tr('准备中…');
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialog) => PopScope(
        // BACK = 请求取消（与取消钮同口径），不关弹窗让
        // 导出在后台裸跑、完成时再误 pop 整页。
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && !_exportCancelled) {
            _exportCancelled = true;
            _exportProgress.value = tr('正在取消，已完成的部分会保留…');
          }
        },
        child: AlertDialog(
          title: Text(title),
          content: ValueListenableBuilder<String>(
            valueListenable: _exportProgress,
            builder: (_, value, _) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const LinearProgressIndicator(),
                const SizedBox(height: 12),
                Text(value),
              ],
            ),
          ),
          actions: [
            FocusRing(
              radius: 20,
              child: TextButton(
                autofocus: true,
                onPressed: () {
                  _exportCancelled = true;
                  _exportProgress.value = tr('正在取消，已完成的部分会保留…');
                },
                child: Text(tr('取消导出')),
              ),
            ),
          ],
        ),
      ),
    );
    _exportRoute = route;
    Navigator.of(context, rootNavigator: true).push(route);
  }

  void _closeExportProgress() {
    final route = _exportRoute;
    _exportRoute = null;
    // 只关进度弹窗自己：它已不在栈顶（BACK/异常路径）
    // 时什么都不 pop，不误退模块页。
    if (mounted && route != null && route.isCurrent) {
      Navigator.of(context, rootNavigator: true).pop();
    }
  }

  /// 在线仓库一键下载打包：整仓模块打成一个整包 zip 落热加载目录，
  /// 热加载页签/启动恢复自动拆包安装，换机拷一个文件即可。
  Future<void> _packRepo(List<ModuleIndexEntry> entries) async {
    if (_busy) return; // busy 时不弹进度框，免得框弹了没人关。
    if (entries.isEmpty) {
      _show(tr('仓库里还没有站点。'));
      return;
    }
    _showExportProgress(tr('打包仓库模块'));
    await _run(() async {
      final packages = <String, Uint8List>{};
      final failures = <String>[];
      var done = 0;
      for (final entry in entries) {
        if (_exportCancelled) {
          failures.add(tr('{0}：已取消，未处理', [entry.name]));
          continue;
        }
        _exportProgress.value = tr('正在打包 {0}/{1}：{2}', [
          ++done,
          entries.length,
          entry.name,
        ]);
        try {
          final prepared = await _repository.prepareModule(
            url: _indexUrl ?? '',
            indexed: entry.id,
            bundled: entry.bundled,
          );
          final bytes = await _repository.modulePackageBytes(prepared.token);
          if (bytes.isEmpty) throw AppFailure(tr('下载到的模块包为空'));
          packages['${prepared.id}-${prepared.version.isEmpty ? 'unknown' : prepared.version}.zip'] =
              Uint8List.fromList(bytes);
        } catch (failure) {
          failures.add('${entry.name}：$failure');
        }
      }
      _closeExportProgress();
      if (packages.isEmpty) throw AppFailure(failures.join('；'));
      final stamp = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final name =
          'candy-modules-${stamp.year}${two(stamp.month)}${two(stamp.day)}-${packages.length}.zip';
      final path = await saveModuleArchive(
        buildModuleBundle(packages, source: _indexUrl ?? ''),
        name,
      );
      await _scanArchives();
      if (!mounted) return;
      await _showArchivePath(
        tr('已打包 {0} 个模块', [packages.length]),
        path,
        note: failures.isEmpty
            ? tr('整包已落热加载目录，热加载页签可一键安装，换机拷此文件即可恢复。')
            : tr('{0} 个失败：{1}', [failures.length, failures.join('；')]),
      );
    });
  }

  /// 已安装一键导出整包：与仓库打包同格式，落热加载目录，
  /// 重装/换机后启动自动恢复或热加载页签手动安装。
  Future<void> _exportInstalled(List<SourceModule> modules) async {
    if (_busy) return; // busy 时不弹进度框，免得框弹了没人关。
    if (modules.isEmpty) {
      _show(tr('还没有已安装的站源模块，在仓库与接口输入地址载入，或去热加载里装。'));
      return;
    }
    _showExportProgress(tr('导出已安装模块'));
    await _run(() async {
      final packages = <String, Uint8List>{};
      final failures = <String>[];
      var done = 0;
      for (final module in modules) {
        if (_exportCancelled) {
          failures.add(tr('{0}：已取消，未处理', [module.name]));
          continue;
        }
        _exportProgress.value = tr('正在导出 {0}/{1}：{2}', [
          ++done,
          modules.length,
          module.name,
        ]);
        try {
          final code = await _repository.moduleCode(module.id);
          packages['${module.id}-${module.version.isEmpty ? 'unknown' : module.version}.zip'] =
              buildStoreZip({
                'manifest.json': Uint8List.fromList(utf8.encode(code.manifest)),
                'main.js': Uint8List.fromList(utf8.encode(code.code)),
              });
        } catch (failure) {
          failures.add('${module.name}：$failure');
        }
      }
      _closeExportProgress();
      if (packages.isEmpty) throw AppFailure(failures.join('；'));
      final stamp = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final name =
          'candy-installed-${stamp.year}${two(stamp.month)}${two(stamp.day)}-${packages.length}.zip';
      final path = await saveModuleArchive(
        buildModuleBundle(packages, source: 'installed'),
        name,
      );
      await _scanArchives();
      if (!mounted) return;
      await _showArchivePath(
        tr('已导出 {0} 个模块', [packages.length]),
        path,
        note: failures.isEmpty
            ? tr('整包已落热加载目录，重装或换机后自动恢复。')
            : tr('{0} 个失败：{1}', [failures.length, failures.join('；')]),
      );
    });
  }

  /// 运行时：Python/JS 两个爬虫引擎已写死内置进壳子，只读展示，
  /// 不再下载/更新/卸载；本平台没有的如实标明，不做假按钮。
  /// 每行附带当前有多少已装站点在用这个引擎。
  Widget _runtimeTab() {
    final modules = _modules;
    int count(bool Function(SourceModule) test) =>
        modules?.where(test).length ?? 0;
    // PC 探活随包 Python 运行时（macOS 按架构目录）是否真在，缺包如实标缺失，
    // 不按平台写死「已内置」。
    final pythonStatus = Platform.isAndroid
        ? _RuntimeStatus.bundled
        : isDesktopPlatform
        ? (locatePythonRuntime() != null
              ? _RuntimeStatus.bundled
              : _RuntimeStatus.missing)
        : _RuntimeStatus.notOnPlatform;
    final runtimes = <_RuntimeInfo>[
      _RuntimeInfo(
        name: tr('Python 爬虫引擎'),
        icon: Icons.terminal_rounded,
        color: const Color(0xFF0A84FF),
        purpose: tr('运行配置里的 .py 爬虫，新旧版脚本同一引擎'),
        status: pythonStatus,
        sites: count((m) => m.runtime == 'catvod-python'),
      ),
      _RuntimeInfo(
        name: tr('JS 爬虫引擎'),
        icon: Icons.javascript_rounded,
        color: const Color(0xFFFFD60A),
        purpose: tr('运行 JS 爬虫与 type4 接口站，全平台内置'),
        status: _RuntimeStatus.bundled,
        sites: count((m) => m.runtime == 'catvod-js'),
      ),
    ];
    return _list([
      _Note(
        tr(
          '爬虫引擎已随应用内置（Python、JS 两个），不用单独下载，装上接口即可用。Java jar（csp_）站点已不支持。接口与站点在「模块 › 仓库与接口」里管。',
        ),
      ),
      if (_error case final error?) _Note(error),
      GroupCard(
        children: [
          for (final runtime in runtimes)
            SettingsTile(
              title: runtime.name,
              subtitle: modules != null && runtime.sites != null
                  ? tr('已装 {0} 个站点在用', [runtime.sites])
                  : runtime.purpose,
              icon: runtime.icon,
              iconColor: runtime.color,
              trailing: _runtimeStatusBadge(runtime.status),
              onTap: () => _runtimeDetails(runtime),
            ),
        ],
      ),
    ]);
  }

  Widget _runtimeStatusBadge(_RuntimeStatus status) => switch (status) {
    _RuntimeStatus.bundled => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.check_rounded, size: 20),
        const SizedBox(width: 4),
        Text(tr('已内置')),
      ],
    ),
    _RuntimeStatus.notOnPlatform => Text(tr('本平台未包含')),
    _RuntimeStatus.missing => Text(tr('运行时缺失，请重装应用')),
  };

  Future<void> _runtimeDetails(_RuntimeInfo runtime) => showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(runtime.name),
      content: Text(
        [
          runtime.purpose,
          switch (runtime.status) {
            _RuntimeStatus.bundled => tr(
              '已随应用内置，随应用版本一起更新，不能单独下载或卸载。不用的站点请在「模块 › 仓库与接口」里禁止。',
            ),
            _RuntimeStatus.notOnPlatform => tr(
              'iOS 不包含 Python 引擎，Python 站点会明确标注跳过；本平台请用 JS 爬虫与 type4 接口站。',
            ),
            _RuntimeStatus.missing => tr(
              '随应用内置的 Python 运行时不在包里，Python 站点无法运行；请重装应用恢复，JS 爬虫与 type4 接口站不受影响。',
            ),
          },
        ].join('\n\n'),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: Text(tr('知道了')),
        ),
      ],
    ),
  );

  /// 已安装：集中列已装站源模块，可禁用/卸载。
  /// FongMi 接口站点（catvod 爬虫）不在这里列，仍在影视配置里管，
  /// 避免单接口模型下两处改同一批站点。
  Widget _installedTab() {
    final modules = _modules;
    // 变身状态下已安装页列全部已装模块：清除影视配置后
    // configLoaded 变假，站源在别处被门控隐藏，但已装模块
    // 不能变孤儿——这里仍要能卸载/禁用。未变身只露红果，
    // 站源显隐门控（gatedSources/sources）不变。
    final installed = [
      for (final module in modules ?? const <SourceModule>[])
        if (!module.isCatvod &&
            (_store.transformed || module.id == hongguoSourceId))
          module,
    ];
    final canManage = _store.profile.admin && !_store.locked;
    final sorted = _sortedInstalled(installed);
    return _list([
      _Note(
        _store.transformed
            ? tr(
                '这里集中管理已安装的站源模块：开关禁用后站源从列表隐藏（记录保留），卸载后需重新安装才能用。FongMi 接口的站点在「模块 › 仓库与接口」里管，不在这里。',
              )
            : tr(
                '内置红果站源，不能删除。模块功能未开启，所以这里只有红果：在设置「关于」页连点版本号 7 次开启并重启后，出现运行时/仓库与接口/热加载，可安装其他站源模块。',
              ),
      ),
      if (installed.isNotEmpty)
        SettingsCard(
          children: [
            SettingsTile(
              focusNode: _exportFocus,
              busy: _busy,
              icon: Icons.archive_rounded,
              title: tr('一键导出全部'),
              subtitle: tr('含内置红果本地兜底：已安装 {0} 个模块打成整包落热加载目录，上游坏时热加载导入恢复', [
                installed.length,
              ]),
              enabled: canManage,
              onTap: canManage ? () => _exportInstalled(installed) : null,
            ),
            if (_store.transformed)
              SettingsTile(
                busy: _busy,
                icon: Icons.delete_sweep_rounded,
                title: tr('一键卸载全部'),
                subtitle: tr('卸载全部已安装模块（内置红果保留），追剧、历史、收藏与下载记录保留'),
                enabled: canManage,
                onTap: canManage
                    ? () => _uninstallAllInstalled(installed)
                    : null,
              ),
          ],
        ),
      if (_error case final error?)
        _Note(error)
      else if (modules == null)
        const _Loading()
      else if (installed.isEmpty)
        _Note(
          _store.transformed
              ? tr('还没有已安装的站源模块，在仓库与接口输入地址载入，或去热加载里装。')
              : tr(
                  '还没有已安装的站源模块。模块功能未开启：在设置「关于」页连点版本号 7 次开启并重启后，这里会出现仓库与接口/热加载可安装。',
                ),
        )
      else ...[
        if (installed.length > 1) _installedSortRow(),
        for (var i = 0; i < sorted.length; i++)
          _installedCard(
            sorted[i],
            canManage: canManage,
            index: i,
            ordered: sorted,
          ),
      ],
    ]);
  }

  Widget _installedCard(
    SourceModule module, {
    required bool canManage,
    required int index,
    required List<SourceModule> ordered,
  }) {
    final (icon, iconColor) = _moduleIcon(module, module.name);
    final enabled =
        _pendingSwitches[module.id] ?? _store.sourceEnabled(module.id);
    return _ModuleCard(
      // 排序/启禁后列表重排，key 让焦点与控件跟着模块走，不串行。
      key: ValueKey('installed-${module.id}'),
      name: module.name,
      adult: module.adult,
      icon: icon,
      iconColor: iconColor,
      subtitle: module.error.isNotEmpty
          ? tr('校验失败：{0}', [module.error])
          : [
              if (module.version.isNotEmpty) module.version,
              if (module.isOnlineType4) tr('在线接口'),
              if (module.loginRequired) tr('需登录 · 已下线'),
              if (module.bundled) tr('内置站源'),
              if (_store.source == module.id) tr('当前站源'),
              if (!_store.configLoaded && module.id != hongguoSourceId)
                tr('未载入配置'),
              if (!enabled) tr('已禁用'),
              if (module.description.isNotEmpty) module.description,
            ].join(' · '),
      // 内置红果原版不能删除：不显示卸载按钮（后端同样拒绝）；
      // 同名替换版可卸载，卸载后恢复内置原版。
      actions: [
        if (_installedSort == _InstalledSort.defaultOrder &&
            ordered.length > 1) ...[
          FocusRing(
            radius: 20,
            child: IconButton.outlined(
              visualDensity: VisualDensity.compact,
              tooltip: tr('上移'),
              onPressed: _guard(
                () => _moveInstalled(ordered, index, -1),
                allowed: canManage && index > 0,
              ),
              icon: const Icon(Icons.keyboard_arrow_up_rounded, size: 18),
            ),
          ),
          FocusRing(
            radius: 20,
            child: IconButton.outlined(
              visualDensity: VisualDensity.compact,
              tooltip: tr('下移'),
              onPressed: _guard(
                () => _moveInstalled(ordered, index, 1),
                allowed: canManage && index < ordered.length - 1,
              ),
              icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 18),
            ),
          ),
        ],
        if (!(module.id == hongguoSourceId && module.bundledOriginal))
          FocusRing(
            radius: 20,
            child: IconButton.outlined(
              visualDensity: VisualDensity.compact,
              tooltip: tr('卸载'),
              onPressed: _guard(
                () => _uninstallInstalled(module, ordered),
                allowed: canManage,
              ),
              icon: const Icon(Icons.delete_outline_rounded, size: 18),
            ),
          ),
      ],
      trailing: Switch(
        focusNode: _installedFocus.nodeFor(module.id),
        value: enabled,
        // 未变身时红果是唯一站源，不能关掉；但旧版遗留的
        // 关闭状态必须能开回来，否则无站源死路。
        // 不要求站源当前可用：清除配置后的已装模块也要能禁用。
        // busy 拦切换保焦，不禁用正聚焦开关。
        onChanged:
            canManage &&
                (module.id != hongguoSourceId || _store.transformed || !enabled)
            ? _busy
                  ? (_) {}
                  : (value) => _toggleInstalled(module, value)
            : null,
      ),
    );
  }

  Future<void> _toggleInstalled(SourceModule module, bool value) async {
    final repository = _repository;
    // 311 乐观更新：拇指立刻动，落盘失败回滚；暂停下载后台走不阻塞。
    setState(() => _pendingSwitches[module.id] = value);
    try {
      await saveSetting(context, () async {
        await _store.setSourceEnabled(module.id, value);
      });
    } finally {
      if (mounted) setState(() => _pendingSwitches.remove(module.id));
    }
    if (!value && repository.supportsDownloads) {
      unawaited(
        repository
            .controlDownloads('pauseSource', id: module.id)
            .catchError((_) {}),
      );
    }
  }

  Future<void> _uninstallInstalled(
    SourceModule module,
    List<SourceModule> ordered,
  ) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('卸载 {0}？', [module.name])),
        content: Text(
          [
            tr('卸载后这个站源就不能用了，追剧、观看记录和已下载视频保留，重新安装后恢复显示。'),
            if (module.bundled) tr('这是内置站源，卸载后会恢复随包内置的版本。'),
          ].join('\n'),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: FilledButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: TextButton(
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('卸载')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    final idsBefore = [for (final item in ordered) item.id];
    await _run(() async {
      await _repository.uninstallModule(module.id);
      _show(tr('{0} 已卸载', [module.name]));
    });
    // 落相邻模块开关（不是其卸载钮），无存活落导出行；
    // _run 末尾 _refresh 异步重建，还焦有界重试等挂上。
    if (mounted) {
      _installedFocus.refocusAfterRemoval(
        idsBefore: idsBefore,
        removedId: module.id,
        fallback: _exportFocus,
      );
    }
  }

  /// 一键卸载全部：二次确认；内置红果原版不删（同名替换版卸载后
  /// 恢复内置原版），追剧/历史/收藏/下载记录保留，重新安装后恢复。
  /// 当前站源被卸载时自动切回红果，不留无站源死路。逐个卸载，
  /// 单个失败不中断其余，最后汇总结果。
  Future<void> _uninstallAllInstalled(List<SourceModule> installed) async {
    final targets = [
      for (final module in installed)
        if (!(module.id == hongguoSourceId && module.bundledOriginal)) module,
    ];
    if (targets.isEmpty) {
      _show(tr('没有可卸载的模块，内置红果不能删除'));
      return;
    }
    final currentGone = targets.any((module) => module.id == _store.source);
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('卸载全部 {0} 个模块？', [targets.length])),
        content: Text(
          [
            tr('内置红果保留不删；同名替换版卸载后恢复内置原版。'),
            tr('追剧、观看历史、收藏和已下载视频都保留，重新安装模块后恢复显示。'),
            if (currentGone) tr('当前站源在卸载之列，卸载后自动切回红果。'),
            tr('此操作不能撤销，建议先一键导出全部备份。'),
          ].join('\n'),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: FilledButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: TextButton(
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('全部卸载')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    await _run(() async {
      var done = 0;
      final failed = <String>[];
      for (final module in targets) {
        try {
          await _repository.uninstallModule(module.id);
          done++;
        } catch (_) {
          failed.add(module.name);
        }
      }
      if (currentGone) {
        await _store.setSource(hongguoSourceId).catchError((Object _) {});
      }
      _show(
        failed.isEmpty
            ? tr('已卸载全部 {0} 个模块，内置红果与记录保留', [done])
            : tr('已卸载 {0} 个，{1} 个失败：{2}', [
                done,
                failed.length,
                failed.join('、'),
              ]),
      );
    });
    // 全部卸载后列表只剩红果，焦点悬空时落导出行。
    if (mounted) refocusIfLost(_exportFocus);
  }

  /// 合并页输入框填入在线仓库 index.json：切换仓库并刷新。
  Future<void> _setIndexAddress(String address) async {
    final previous = _store.preferences.getString('moduleIndexUrl');
    final previousLoaded =
        _store.preferences.getBool('moduleIndexLoaded') ?? false;
    await _store.preferences.setString('moduleIndexUrl', address);
    await _store.preferences.setBool('moduleIndexLoaded', true);
    if (mounted) setState(() {});
    await _loadIndex();
    if (_indexError != null) {
      // 坏仓库不落盘：回滚到原仓库并重载。
      if (previous == null) {
        await _store.preferences.remove('moduleIndexUrl');
      } else {
        await _store.preferences.setString('moduleIndexUrl', previous);
      }
      await _store.preferences.setBool('moduleIndexLoaded', previousLoaded);
      if (mounted) setState(() {});
      final error = _indexError;
      if (previousLoaded) {
        await _loadIndex();
      } else if (mounted) {
        setState(() {
          _index = null;
          _indexLoadedUrl = null;
          _indexError = null;
        });
      }
      throw error!;
    }
    await _store.setConfigLoaded(true);
  }

  /// 未载入仓库时的一键默认仓库（309 路E）：变身后仓库
  /// 地址只在关于页「点击复制」，TV 无粘贴、遥控手打长
  /// 地址是死路；这里直接点选载入（走 _setIndexAddress
  /// 同一条校验/回滚链），扫码/手填自定义地址仍保留。
  /// 本页签本身变身后才出现，门控语义不变。
  /// 默认仓库载入：busy 保焦（_guard noop 不禁用正聚焦
  /// 钮，此前 onPressed:null 掉焦，310 审计）；成功后
  /// 本段被目录整段替换、钮节点拆除，焦点落目录首动作，
  /// 失败回滚本段保留、焦点仍在钮上可重试。
  Future<void> _loadDefaultRepository(String url) async {
    setState(() => _loadingDefaultRepo = true);
    try {
      await _run(() async {
        await _setIndexAddress(url);
        _show(tr('在线仓库已切换'));
      });
    } finally {
      if (mounted) setState(() => _loadingDefaultRepo = false);
    }
    if (mounted && _indexUrl != null) _landAfterDefaultRepo();
  }

  void _landAfterDefaultRepo({int attempt = 0}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !focusIsLost()) return;
      if (focusNodeAttached(_catalogFocus) && _catalogFocus.canRequestFocus) {
        _catalogFocus.requestFocus();
        return;
      }
      if (attempt < 10) {
        _landAfterDefaultRepo(attempt: attempt + 1);
        return;
      }
      final group = _groupFocus[_tabs.index];
      if (focusNodeAttached(group) && group.canRequestFocus) {
        group.requestFocus();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  List<Widget> _defaultRepositorySections() {
    Widget button(String label, String url, FocusNode node) => FocusRing(
      radius: 20,
      child: OutlinedButton.icon(
        focusNode: node,
        onPressed: _guard(
          () => unawaited(_loadDefaultRepository(url)),
          allowed: _canInstall,
        ),
        icon: const Icon(Icons.cloud_download_rounded, size: 18),
        label: Text(label),
      ),
    );
    return [
      Text(tr('在线仓库'), style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 8),
      Text(
        tr('一键载入默认仓库，不用复制粘贴或手打地址；自定义仓库在上方输入或扫码填入。'),
        style: Theme.of(context).textTheme.bodyMedium,
      ),
      const SizedBox(height: 8),
      Wrap(
        spacing: 9,
        runSpacing: 9,
        children: [
          button(tr('官方仓库'), officialModuleIndexUrl, _defaultRepoOfficialFocus),
          button(
            tr('xg-modules 个人仓库'),
            personalModuleIndexUrl,
            _defaultRepoPersonalFocus,
          ),
        ],
      ),
    ];
  }

  /// 合并页：一个输入框（影视接口/在线仓库自动识别）+
  /// 在线仓库区 + 本地资源/站点，共用一页。
  Widget _combinedTab() => VodConfigPage(
    store: _store,
    embedded: true,
    onIndexAddress: _setIndexAddress,
    onClear: _clearIndex,
    indexLoaded: _indexUrl != null,
    middleSections: _indexUrl == null || _loadingDefaultRepo
        ? _defaultRepositorySections()
        : [
            Text(tr('模块'), style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            for (final section in _catalogSections()) ...[
              section,
              const SizedBox(height: 8),
            ],
          ],
  );

  /// 清除接口：在线仓库模块一并消失，不再默认显示。
  Future<void> _clearIndex() async {
    await _store.preferences.remove('moduleIndexUrl');
    await _store.preferences.remove('moduleIndexLoaded');
    _indexGeneration++;
    if (mounted) {
      setState(() {
        _index = null;
        _indexLoadedUrl = null;
        _indexError = null;
      });
    }
  }

  List<Widget> _catalogSections() {
    final enabled = _canInstall;
    final installed = {for (final module in _modules ?? const []) module.id};
    final missing = _missingSources(_store, _repository);
    final listed = _index?.entries ?? const <ModuleIndexEntry>[];
    final installedVersions = {
      for (final module in _modules ?? const <SourceModule>[])
        module.id: module.version,
    };
    final loginHidden = listed.where((e) => e.loginRequired).length;
    final visible = _showLoginModules
        ? listed
        : listed.where((e) => !e.loginRequired).toList();
    final entries = [...visible]
      ..sort(
        (a, b) => (missing.containsKey(a.id) ? 0 : 1).compareTo(
          missing.containsKey(b.id) ? 0 : 1,
        ),
      );
    return [
      if (loginHidden > 0)
        SettingsCard(
          children: [
            SettingsTile(
              icon: Icons.lock_outline_rounded,
              title: tr('显示需登录模块'),
              subtitle: _showLoginModules
                  ? tr('{0} 个需登录模块已显示，标注已下线、不可安装', [loginHidden])
                  : tr('{0} 个需登录模块已隐藏', [loginHidden]),
              onTap: () => _setShowLoginModules(!_showLoginModules),
              trailing: Switch(
                value: _showLoginModules,
                onChanged: _setShowLoginModules,
              ),
            ),
          ],
        ),
      // 批量安装/打包不带需登录模块：单卡标了不可安装，
      // 打开显示开关后也不能从批量入口绕过去装上。
      if (entries.any((e) => !e.loginRequired))
        SettingsCard(
          children: [
            SettingsTile(
              focusNode: _catalogFocus,
              busy: _busy,
              icon: Icons.download_rounded,
              title: tr('安装全部站源'),
              subtitle: tr('在线仓库共 {0} 个，已装 {1} 个', [
                entries.where((e) => !e.loginRequired).length,
                entries
                    .where((e) => !e.loginRequired && installed.contains(e.id))
                    .length,
              ]),
              enabled: enabled,
              onTap: enabled
                  ? () => _installAll([
                      for (final e in entries)
                        if (!e.loginRequired) e,
                    ])
                  : null,
            ),
            SettingsTile(
              busy: _busy,
              icon: Icons.archive_rounded,
              title: tr('一键下载打包'),
              subtitle: tr('整仓 {0} 个模块打成一个整包落热加载目录，换机拷一个文件恢复', [
                entries.where((e) => !e.loginRequired).length,
              ]),
              enabled: enabled,
              onTap: enabled
                  ? () => _packRepo([
                      for (final e in entries)
                        if (!e.loginRequired) e,
                    ])
                  : null,
            ),
          ],
        ),
      if (_indexError ?? _error case final error?) _Note(error),
      if (_index == null || _modules == null)
        const _Loading()
      else if (listed.isEmpty)
        _Note(tr('仓库里还没有站点。'))
      else if (entries.isEmpty && listed.isNotEmpty)
        _Note(tr('这里的模块都需登录，已隐藏；打开上面的开关可查看。'))
      else
        for (final entry in entries)
          _IndexCard(
            entry: entry,
            records: missing[entry.id],
            installedVersion: installedVersions[entry.id],
            // busy 保焦：安装中不禁用正聚焦的安装/下载钮。
            onInstall: _guard(() => _installIndexed(entry), allowed: enabled),
            onDownload: _guard(() => _download(entry), allowed: enabled),
          ),
    ];
  }

  /// 热加载：.zip 站源包扫描安装，本地文件/下载地址也在此。
  Widget _hotLoadTab() {
    final enabled = _canInstall;
    final files = _archives;
    final installed = {for (final module in _modules ?? const []) module.id};
    final directories = _directories;
    final installedCount = _modules?.length;
    return _list([
      _Note(
        Platform.isAndroid
            ? tr(
                '这里扫描整个 Candy 目录里的 .zip 模块包，进这个页签会自动扫描；老包放在 Candy 根目录、py/js 或其它子目录哪一层都能找到，新包请统一放下面这个 modules 目录。Python/JS 爬虫放进 Candy 根目录的 py、js 文件夹，在「模块 › 仓库与接口」点「本地资源」载入。已安装的站点在应用内部目录里，不会出现在这里。',
              )
            : tr(
                '这里扫描 Candy 文件夹里的 .zip 模块包（下载文件夹与文档文件夹下的 Candy 两个位置都扫，老包不丢），进这个页签会自动扫描；老包放在 Candy 文件夹、py/js 或其它子目录哪一层都能找到，新包请统一放下面这个 modules 文件夹。Python/JS 爬虫放进 Candy 文件夹的 py、js 子文件夹，在「模块 › 仓库与接口」点「本地资源」载入。已安装的站点在应用内部目录里，不会出现在这里。',
              ),
      ),
      GroupCard(
        children: [
          SettingsTile(
            busy: _busy,
            icon: Icons.folder_open_rounded,
            title: tr('选择本地文件'),
            subtitle: tr('安装 .zip 站源包'),
            enabled: enabled,
            onTap: enabled ? _installFile : null,
          ),
          SettingsTile(
            busy: _busy,
            icon: Icons.link_rounded,
            title: tr('输入下载地址'),
            subtitle: tr('从地址下载 .zip 站源包安装'),
            enabled: enabled,
            onTap: enabled ? _installAddress : null,
          ),
        ],
      ),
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
            focusNode: _scanFocus,
            busy: _scanningArchives,
            icon: Icons.refresh_rounded,
            title: tr('扫描目录'),
            subtitle: _scanningArchives
                ? tr('正在读取…')
                : files == null
                ? tr('还没扫描')
                : tr('发现 {0} 个模块包', [files.length]),
            onTap: _scanArchives,
          ),
          SettingsTile(
            icon: Icons.folder_open_rounded,
            title: Platform.isAndroid
                ? tr('默认扫描目录（点按复制完整路径）')
                : tr('热加载扫描目录（点按复制完整路径）'),
            // 完整磁盘路径显示、整行点按即复制主目录；
            // PC 双目录时第二行明示旧落点也扫描。
            subtitle: directories == null
                ? (Platform.isAndroid ? androidModuleArchivePath : tr('正在读取…'))
                : directories.scanPaths.length > 1
                ? tr('{0}\n旧位置 {1} 也会扫描', [
                    directories.archivePath,
                    directories.scanPaths.last,
                  ])
                : directories.archivePath,
            onTap: directories == null && !Platform.isAndroid
                ? null
                : () => _copyPath(
                    directories?.archivePath ?? androidModuleArchivePath,
                  ),
          ),
        ],
      ),
      if (_archiveError case final error?) _Note(error),
      if (files != null && files.isEmpty)
        _Note(
          installedCount == null || installedCount == 0
              ? tr('扫描目录里还没有 .zip 模块包。')
              : tr('扫描目录里还没有 .zip 模块包。已安装的 {0} 个站点在应用内部目录，不在这里，所以扫不到。', [
                  installedCount,
                ]),
        )
      else if (files != null) ...[
        _archiveToolbar(files, enabled),
        SettingsCard(
          children: [
            for (final file in files)
              SettingsTile(
                key: ValueKey('archive-${file.location}'),
                focusNode: _archiveFocus.nodeFor(file.location),
                busy: _busy,
                title: file.name,
                subtitle: [
                  // PC 双目录同名包靠完整路径区分。
                  if (!Platform.isAndroid) file.location,
                  if (file.inCandyRoot)
                    tr('Candy 根目录（兼容老包）')
                  else if (file.directoryLabel.isNotEmpty)
                    file.directoryLabel,
                  file.sizeLabel,
                  if (file.modifiedLabel.isNotEmpty) file.modifiedLabel,
                  if (installed.contains(_archiveId(file))) tr('已安装，会覆盖更新'),
                ].join(' · '),
                enabled: enabled,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.system_update_alt_rounded),
                      tooltip: tr('安装'),
                      onPressed: _guard(
                        () => _installArchive(file),
                        allowed: enabled,
                      ),
                    ),
                    Checkbox(
                      value: _archiveSelected.contains(file.location),
                      // busy 拦勾选保焦，不禁用正聚焦复选框。
                      onChanged: enabled && _busy
                          ? (_) {}
                          : enabled
                          ? (value) => setState(() {
                              if (value == true) {
                                _archiveSelected.add(file.location);
                              } else {
                                _archiveSelected.remove(file.location);
                              }
                            })
                          : null,
                    ),
                  ],
                ),
                onTap: enabled
                    ? () => setState(() {
                        if (!_archiveSelected.remove(file.location)) {
                          _archiveSelected.add(file.location);
                        }
                      })
                    : null,
              ),
          ],
        ),
      ],
    ]);
  }

  Future<void> _copyPath(String path) async {
    await Clipboard.setData(ClipboardData(text: path));
    _show(tr('路径已复制：{0}', [path]));
  }

  List<ModuleArchiveFile> _selectedArchives(List<ModuleArchiveFile> files) => [
    for (final file in files)
      if (_archiveSelected.contains(file.location)) file,
  ];

  Widget _archiveToolbar(List<ModuleArchiveFile> files, bool enabled) {
    final selected = _selectedArchives(files);
    final allSelected = files.isNotEmpty && selected.length == files.length;
    Widget button(IconData icon, String label, VoidCallback? onPressed) =>
        FocusRing(
          radius: 20,
          child: OutlinedButton.icon(
            onPressed: onPressed,
            icon: Icon(icon, size: 18),
            label: Text(label),
          ),
        );
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Wrap(
        spacing: 9,
        runSpacing: 9,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          button(
            allSelected ? Icons.deselect_rounded : Icons.select_all_rounded,
            allSelected ? tr('取消全选') : tr('全选'),
            // busy 保焦：删除/安装中不禁用正聚焦工具钮。
            _guard(
              () => setState(() {
                if (allSelected) {
                  _archiveSelected.clear();
                } else {
                  _archiveSelected.addAll(files.map((f) => f.location));
                }
              }),
              allowed: enabled,
            ),
          ),
          Text(tr('已选 {0} 个', [selected.length])),
          button(
            Icons.system_update_alt_rounded,
            tr('安装所选'),
            _guard(
              () => _installArchives(selected),
              allowed: enabled && selected.isNotEmpty,
            ),
          ),
          button(
            Icons.delete_outline_rounded,
            tr('删除所选'),
            _guard(
              () => _deleteArchives(selected),
              allowed: enabled && selected.isNotEmpty,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _deleteArchives(List<ModuleArchiveFile> files) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(tr('删除这 {0} 个模块包？', [files.length])),
        content: Text(
          tr('只删除目录里的 .zip 文件，已安装的模块不受影响。\n{0}', [
            files.map((file) => file.name).join('\n'),
          ]),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: FilledButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: TextButton(
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(tr('删除')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true) return;
    await _run(() async {
      var deleted = 0;
      final failures = <String>[];
      for (final file in files) {
        try {
          await deleteModuleArchive(file);
          deleted++;
          _archiveSelected.remove(file.location);
        } catch (failure) {
          failures.add(tr('{0}：{1}', [file.name, failure]));
        }
      }
      _show(
        [
          tr('已删除 {0} 个模块包', [deleted]),
          if (failures.isNotEmpty)
            tr('{0} 个失败：{1}', [failures.length, failures.join(tr('；'))]),
        ].join(tr('，')),
      );
      await _scanArchives();
    });
    // 删除所选后工具钮禁用、已删行消失：落相邻存活包行，
    // 无存活落扫描目录行，不掉 scope/不复用删除钮。
    if (mounted && files.isNotEmpty) {
      final survivors = _archives ?? const <ModuleArchiveFile>[];
      // 多选删除相邻按存活列表算：落第一个存活包行。
      refocusIfLost(
        survivors.isEmpty
            ? _scanFocus
            : _archiveFocus.nodeFor(survivors.first.location),
      );
    }
  }

  String _archiveId(ModuleArchiveFile file) {
    final base = file.name.toLowerCase().endsWith('.zip')
        ? file.name.substring(0, file.name.length - 4)
        : file.name;
    final dash = base.lastIndexOf('-');
    return dash > 0 ? base.substring(0, dash) : base;
  }

  Future<void> _installArchive(ModuleArchiveFile file) => _run(() async {
    if (file.size > moduleArchiveMaxBytes) {
      throw AppFailure(tr('安装包过大，请拆成多个整包或逐个导入模块包'));
    }
    final bytes = await readModuleArchiveBytes(file);
    if (_isModuleBundle(bytes)) {
      final count = await installModuleArchiveBytes(
        _repository,
        _store,
        bytes,
        name: file.name,
      );
      _show(tr('已安装 {0} 个模块', [count]));
      await _scanArchives();
      return;
    }
    final module = await _prepareArchive(file);
    await _install(module);
  });

  Future<SourceModule> _prepareArchive(ModuleArchiveFile file) async {
    final bytes = await readModuleArchiveBytes(file);
    if (bytes.length > 8 * 1024 * 1024) {
      throw AppFailure(tr('模块包超过 8MB，已跳过'));
    }
    final temp = File(
      path_lib.join(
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
            child: FilledButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: TextButton(
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error,
              ),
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
          if (file.size > moduleArchiveMaxBytes) {
            throw AppFailure(tr('安装包过大，请拆成多个整包或逐个导入模块包'));
          }
          final bytes = await readModuleArchiveBytes(file);
          if (_isModuleBundle(bytes)) {
            succeeded += await installModuleArchiveBytes(
              _repository,
              _store,
              bytes,
              name: file.name,
              canContinue: () => !_store.locked && _store.profileEpoch == epoch,
            );
            continue;
          }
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
    // busy 保焦：对比中不禁用正聚焦钮。
    onPressed: _indexUrl == null
        ? null
        : _busy
        ? () {}
        : _compare,
  );

  // 热加载页签内已有「扫描目录」行（同为重新扫描），顶部只给在线仓库刷新。
  Widget? _refreshButton() => switch (_tabs.index) {
    2 => BarButton(
      icon: Icons.refresh_rounded,
      tooltip: tr('刷新仓库'),
      onPressed: _index == null && _indexError == null ? null : _loadIndex,
    ),
    _ => null,
  };

  Widget _tabBar() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: TabBar(
      controller: _tabs,
      isScrollable: true,
      tabAlignment: TabAlignment.start,
      labelStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
      unselectedLabelStyle: const TextStyle(
        fontSize: 14,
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
          children: _store.transformed
              ? [_runtimeTab(), _installedTab(), _combinedTab(), _hotLoadTab()]
              : [_installedTab()],
        ),
      ),
    ],
  );

  Widget _content() => !_store.transformed
      ? _installedTab()
      : switch (_tabs.index) {
          0 => _runtimeTab(),
          1 => _installedTab(),
          2 => _combinedTab(),
          _ => _hotLoadTab(),
        };

  void _select(int index) => _tabs.index = index;

  FocusNode? _detailTarget({required bool resume}) {
    final last = _detailScope.focusedChild;
    // 切页签后 focusedChild 还指着上一签已拆掉的节点（详情
    // KeyedSubtree 换签重建）：只看 canRequestFocus 会 reveal
    // 落空、焦点停分组列进不去（与设置页同病，残留 P1）。
    if (resume &&
        last != null &&
        last.canRequestFocus &&
        focusNodeAttached(last)) {
      return last;
    }
    final first = FocusTraversalGroup.of(
      context,
    ).findFirstFocus(_detailScope, ignoreCurrentFocus: true);
    return first == _detailScope || !focusNodeAttached(first) ? null : first;
  }

  KeyEventResult _onGroupsKey(KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final primary = FocusManager.instance.primaryFocus;
    // 分组上下循环（4 项全可见，同步落焦连按逐格），左键
    // 退页有出口，不再靠全局几何遍历串详情/首尾不绕回。
    if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown) {
      final at = _groupFocus.indexOf(primary ?? _groupFocus.first);
      if (at < 0) return KeyEventResult.ignored;
      final delta = key == LogicalKeyboardKey.arrowDown ? 1 : -1;
      focusSync(_groupFocus[(at + delta) % _groupFocus.length]);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft && _groupFocus.contains(primary)) {
      Navigator.of(context).maybePop();
      return KeyEventResult.handled;
    }
    // 右键与 OK（select/gameButtonA/ENTER 型）都进详情，
    // 与设置页同口径；此前 OK 只重选当前签、进不了详情。
    if (key != LogicalKeyboardKey.arrowRight &&
        key != LogicalKeyboardKey.select &&
        key != LogicalKeyboardKey.gameButtonA &&
        key != LogicalKeyboardKey.enter &&
        key != LogicalKeyboardKey.space &&
        key != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    if (!_groupFocus.contains(primary)) return KeyEventResult.ignored;
    final target = _detailTarget(resume: true);
    if (target == null) return KeyEventResult.ignored;
    revealFocus(target, fallback: () => focusSync(_groupFocus[_tabs.index]));
    return KeyEventResult.handled;
  }

  KeyEventResult _onDetailKey(KeyEvent event) {
    // 显式分区：详情头行（对比/刷新）→ 当前签内容逐行
    // （运行时/已安装/影视配置/热加载各行控件），行内逐格、
    // 上下相邻行最近列，左边缘回分组列；表外焦点回落
    // remotePageKey 先滚再找，不串分组列。
    final detailContext = _detailScope.context ?? context;
    final result = tvSectionKey(
      detailContext,
      event,
      onLeftEdge: () => focusSync(_groupFocus[_tabs.index]),
    );
    return result == KeyEventResult.ignored
        ? remotePageKey(
            detailContext,
            event,
            onLeftEdge: () => focusSync(_groupFocus[_tabs.index]),
          )
        : result;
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
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                ),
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
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                    ),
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

  // 301 BACK 直接退：详情持焦也一次退页，不再先回分组列
  // 两段返回（弹窗等浮层是上层路由，BACK 先关层不受影响）。
  Widget _television() => Scaffold(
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
              onKeyEvent: (_, event) => _onDetailKey(event),
              // 段表标记：扫码字段上下/左边缘交本段表（310）。
              child: FocusSectionMarker(
                child: FocusScope(node: _detailScope, child: _detail()),
              ),
            ),
          ),
        ],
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

enum _RuntimeStatus { bundled, notOnPlatform, missing }

class _RuntimeInfo {
  const _RuntimeInfo({
    required this.name,
    required this.icon,
    required this.color,
    required this.purpose,
    required this.status,
    this.sites,
  });
  final String name;
  final IconData icon;
  final Color color;
  final String purpose;
  final _RuntimeStatus status;

  /// 当前有多少已装站点在用这个引擎；与站点无关的引擎为 null。
  final int? sites;
}

/// 模块窄行：一行一条——左侧图标、名称（+一行小字状态），
/// 右侧状态/操作。版本、标识、完整描述在点开的详情里，不占行高。
class _ModuleCard extends StatelessWidget {
  const _ModuleCard({
    super.key,
    required this.name,
    required this.adult,
    required this.icon,
    required this.iconColor,
    this.subtitle,
    this.subtitleColor,
    this.trailing,
    this.actions = const [],
  });
  final String name;
  final bool adult;
  final IconData icon;
  final Color iconColor;
  final String? subtitle;
  final Color? subtitleColor;
  final Widget? trailing;

  /// 右侧紧凑操作（图标按钮等），排在状态控件之前。
  final List<Widget> actions;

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
    final row = Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
      child: Row(
        children: [
          SettingsIconBadge(icon: icon, color: iconColor),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                DefaultTextStyle.merge(
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                  child: _ModuleTitle(name, adult: adult),
                ),
                if (subtitle case final subtitle? when subtitle.isNotEmpty)
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color:
                          subtitleColor ?? theme.colorScheme.onSurfaceVariant,
                      height: 1.3,
                    ),
                  ),
              ],
            ),
          ),
          ...actions,
          ?trailing,
        ],
      ),
    );
    final content = row;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (focused) {
        if (focused && television) _reveal(context);
      },
      child: GroupCard(children: [content]),
    );
  }
}

/// 按类型给模块行配图标/色：type4 在线接口单独云图标，
/// 不与 JS 爬虫混；其余按运行时，与运行时页签同一口径。
(IconData, Color) _moduleIcon(SourceModule? module, String name) {
  if (module?.isOnlineType4 ?? false) {
    return (Icons.cloud_outlined, const Color(0xFF30D158));
  }
  return switch (module?.runtime) {
    'catvod-python' => (Icons.terminal_rounded, const Color(0xFF0A84FF)),
    'catvod-js' => (Icons.javascript_rounded, const Color(0xFFFFD60A)),
    _ => (settingsIconFor(name), settingsIconColor(name)),
  };
}

ButtonStyle _cardButton(ColorScheme colors, {bool primary = false}) =>
    FilledButton.styleFrom(
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      backgroundColor: primary ? colors.primaryContainer : null,
      foregroundColor: primary ? colors.onPrimaryContainer : null,
    );

class _IndexCard extends StatelessWidget {
  const _IndexCard({
    required this.entry,
    required this.records,
    required this.onInstall,
    this.onDownload,
    this.installedVersion,
  });
  final ModuleIndexEntry entry;
  final String? records;
  final String? installedVersion;
  final VoidCallback? onInstall;
  final VoidCallback? onDownload;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final (icon, iconColor) = _moduleIcon(null, entry.name);
    return _ModuleCard(
      name: entry.name,
      adult: entry.adult,
      icon: icon,
      iconColor: iconColor,
      subtitle: entry.loginRequired
          ? tr('需登录 · 已下线')
          : records != null
          ? tr('待恢复：{0}', [records])
          : [
              if (entry.version.isNotEmpty) entry.version,
              if (entry.description.isNotEmpty) entry.description,
            ].join(' · '),
      subtitleColor: entry.loginRequired
          ? colors.error
          : records != null
          ? colors.primary
          : null,
      trailing: FocusRing(
        radius: 20,
        child: FilledButton.tonalIcon(
          style: _cardButton(colors, primary: true),
          onPressed: entry.loginRequired ? null : onInstall,
          icon: const Icon(Icons.download_rounded),
          label: Text(
            entry.loginRequired
                ? tr('需登录')
                : installedVersion == null
                ? tr('安装')
                : isNewerModuleVersion(entry.version, installedVersion!)
                ? tr('更新')
                : tr('重装'),
          ),
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: IconButton.outlined(
            visualDensity: VisualDensity.compact,
            tooltip: tr('下载到本地'),
            onPressed: entry.loginRequired ? null : onDownload,
            icon: const Icon(Icons.save_alt_rounded, size: 18),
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
    if (!adult) {
      return Text(text, maxLines: 1, overflow: TextOverflow.ellipsis);
    }
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Row(
      spacing: 8,
      children: [
        Flexible(
          child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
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
  const _ModuleDetails({required this.module, required this.install});
  final SourceModule module;
  final bool install;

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
                module.isAndroidSpider
                    ? tr('这是 FongMi Python 爬虫（内置引擎）：第三方代码可访问网络与本机文件，仅装信任来源。')
                    : tr('这是 FongMi JS 爬虫：它可访问任意公网网站（内网与本地地址已禁止），请只安装你信任的来源。'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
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
    // 滚到顶/底再按交回外层移焦到关闭钮，不吞键困死
    // （296 P2 日志公告滚不到底同类）。
    if (step < 0 && position.pixels <= 0) return KeyEventResult.ignored;
    if (step > 0 && position.pixels >= position.maxScrollExtent - 1) {
      return KeyEventResult.ignored;
    }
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
    actions: [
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

class _ModuleDialog extends StatelessWidget {
  const _ModuleDialog({required this.module, required this.install});
  final SourceModule module;
  final bool install;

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
          child: FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr('取消')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: TextButton(
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: Text(module.installed ? tr('更新') : tr('安装')),
          ),
        ),
      ] else ...[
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

class _AddressDialog extends StatefulWidget {
  const _AddressDialog({required this.store});
  final LocalStore store;

  @override
  State<_AddressDialog> createState() => _AddressDialogState();
}

class _AddressDialogState extends State<_AddressDialog> {
  final _controller = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final address = _controller.text.trim();
    // TV 空/无效地址不关弹窗：写明后果、保留已输入可改，
    // 不让用户对着消失的弹窗猜装没装上。手机口径不变。
    if (AppScope.of(context).television &&
        !address.startsWith('http://') &&
        !address.startsWith('https://')) {
      setState(() => _error = tr('地址无效，未安装：已装模块不受影响，已输入保留，可改后再下一步'));
      return;
    }
    Navigator.pop(context, address);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('从地址安装')),
    content: FormTextField(
      controller: _controller,
      autofocus: true,
      url: true,
      // 309 TV 手动输入+扫码钮载入，不走逐格键盘；
      // 手机提交回填走确定逻辑直接下一步。
      scanStore: widget.store,
      scanTitle: tr('发送模块地址到糖果'),
      scanHint: tr('粘贴模块 zip 或配置地址，点发送后电视自动安装。仅安装信任的模块。'),
      scanPlaceholder: 'https://…/module.zip',
      scanValidate: isValidConfigPushUrl,
      scanInvalidMessage: tr('地址不对，填 http 或 https 开头的地址'),
      decoration: InputDecoration(
        hintText: 'https://…/module.zip',
        errorText: _error,
        errorMaxLines: 2,
      ),
      onChanged: (_) {
        if (_error != null) setState(() => _error = null);
      },
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      if (AppScope.of(context).television)
        ScanInputButton(
          store: widget.store,
          filled: true,
          title: tr('发送模块地址到糖果'),
          hint: tr('粘贴模块 zip 或配置地址，点发送后填入电视，再点下一步安装。仅安装信任的模块。'),
          placeholder: 'https://…/module.zip',
          validate: isValidConfigPushUrl,
          invalidMessage: tr('地址不对，填 http 或 https 开头的地址'),
          onSubmit: (text) async {
            _controller.text = text;
            if (mounted) setState(() => _error = null);
            return tr('已填入电视，请点下一步安装');
          },
        ),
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
  const _CompareSelection({this.install = const [], this.download = const []});
  final List<ModuleIndexEntry> install;
  final List<ModuleIndexEntry> download;
}

/// 对比结果对话框：逐项勾选，默认只勾「本地没有」的模块，
/// 已安装的默认不勾，做到差异化安装。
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
    required this.localDigests,
    this.installedPath = '',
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
  final Map<String, String> localDigests;

  /// 已安装模块的应用内部目录，只用于界面说明（不是热加载扫描目录）。
  final String installedPath;

  @override
  State<_CompareDialog> createState() => _CompareDialogState();
}

class _CompareDialogState extends State<_CompareDialog> {
  final _selectedOnline = <String>{};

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

  void _toggle(String key, bool value) => setState(() {
    final id = key.substring(7);
    value ? _selectedOnline.add(id) : _selectedOnline.remove(id);
  });

  bool _on(String key) => _selectedOnline.contains(key.substring(7));

  void _selectAllMissing() => setState(() {
    _selectedOnline
      ..clear()
      ..addAll([for (final entry in widget.added) entry.id]);
  });

  void _clear() => setState(_selectedOnline.clear);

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
    final downloadCount = _downloadEntries.length;
    return AlertDialog(
      title: Text(tr('在线与本地模块对比')),
      content: SizedBox(
        width: 520,
        height: MediaQuery.sizeOf(context).height * 0.6,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              tr('在线 {0} 个，已安装 {1} 个，版本一致 {2} 个', [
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
              tr('默认只勾还没安装的模块；冲突和「在线已移除」不会自动处理，勾选后才写盘。'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            Text(
              widget.installedPath.isEmpty
                  ? tr('已安装站点在应用内部目录里，不是 .zip 包，热加载页签扫不到它们。')
                  : tr('已安装站点在应用内部目录 {0} 里，不是 .zip 包，热加载页签扫不到它们。', [
                      widget.installedPath,
                    ]),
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
                Text(tr('已选 {0} 项', [installCount])),
              ],
            ),
            Expanded(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _group(
                      tr('在线新增（还没安装）'),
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
                                        '${pair.local.name} · 已安装 ${pair.local.version} → 在线 ${pair.online.version}',
                                    subtitle: tr('勾选后会用在线版本覆盖已安装的'),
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
                                    subtitle:
                                        tr('已安装 {0} / 在线 {1}，勾选会覆盖已安装的改动', [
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
                      tr('已安装更新（已安装版本更高）'),
                      widget.localAhead.isEmpty
                          ? _info(tr('没有本地更新的模块'))
                          : Column(
                              children: [
                                for (final pair in widget.localAhead)
                                  _info(
                                    '${pair.local.name} · 已安装 ${pair.local.version} 高于在线 ${pair.online.version}',
                                  ),
                              ],
                            ),
                    ),
                    _group(
                      tr('在线已移除（已安装保留）'),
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
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        // 计数归零拦动作保焦，不禁用正聚焦钮掉 scope。
        BusyButton(
          filled: false,
          busy: downloadCount == 0,
          autofocus: downloadCount > 0,
          onPressed: () => Navigator.pop(
            context,
            _CompareSelection(download: _downloadEntries),
          ),
          child: Text(tr('下载选中（{0}）', [downloadCount])),
        ),
        BusyButton(
          filled: false,
          busy: installCount == 0,
          onPressed: () => Navigator.pop(
            context,
            _CompareSelection(install: _installEntries),
          ),
          child: Text(tr('安装选中（{0}）', [installCount])),
        ),
        FocusRing(
          radius: 20,
          child: TextButton(
            // 两计数都为零时下载钮不 autofocus，首焦给关闭，
            // 不让弹窗打开焦点悬空（296 P2 弹窗首焦）。
            autofocus: downloadCount == 0,
            onPressed: () => Navigator.pop(context),
            child: Text(tr('关闭')),
          ),
        ),
      ],
    );
  }
}
