import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../../android_spiders.dart';
import '../../app_language.dart';
import '../../catvod_configs.dart';
import '../../core_bridge.dart';
import '../../local_config_paths.dart';
import '../../local_resources.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../smart_load.dart';
import '../../source_modules.dart';
import '../../remote/scan_push_page.dart';
import '../app_scope.dart';
import '../modules/module_install.dart';
import '../settings/settings_rows.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';
import '../widgets/scan_input_dialog.dart';
import '../../remote/remote_protocol.dart' show isValidConfigPushUrl;
import '../../remote/remote_server.dart' show RemoteReceiver;
import 'vod_config_loader.dart';

/// TV/pad 遥控形态：弹窗首焦只给遥控，手机不自动弹键盘、
/// PC 不抢鼠标焦点（autofocus 门控同口径）。
bool _remoteForm(BuildContext context) {
  final form = AppScope.formFactorOf(context);
  return form == FormFactor.television || form == FormFactor.pad;
}

/// 影视配置（参考 FongMi 设置里的点播接口）：只有一个当前接口。
/// 输入 FongMi 影视接口地址（或粘贴配置 JSON）载入，接口里的站点
/// 由内置 Python / JS 引擎运行；下面是这个接口对应的站点，
/// 只能启用/禁止。换接口后旧接口的站点消失、不保留。
class VodConfigPage extends StatefulWidget {
  const VodConfigPage({
    super.key,
    required this.store,
    this.embedded = false,
    this.middleSections = const [],
    this.onIndexAddress,
    this.onClear,
    this.indexLoaded = false,
  });
  final LocalStore store;

  /// 内嵌在模块页「仓库与接口」页签时为 true：不套第二层
  /// AppBar（页签标题已标明），刷新接口按钮挪进按钮行。
  final bool embedded;

  /// 合并页的在线仓库区（当前仓库/诊断/仓库模块），插在
  /// 输入框与本地资源之间，与影视配置共用一页一个输入框。
  final List<Widget> middleSections;

  /// 输入的是在线仓库 index.json 时交给模块页切换仓库；
  /// 为空时只按影视接口载入（独立打开的影视配置页）。
  final Future<void> Function(String address)? onIndexAddress;

  /// 清除接口时一并清除已载入的在线仓库模块列表。
  final Future<void> Function()? onClear;

  /// 已载入在线仓库（309）：决定「清除接口」钮是否出现。
  /// 不能再拿 middleSections 非空代替——未载入时中段是
  /// 一键默认仓库区，没有可清的东西。
  final bool indexLoaded;

  @override
  State<VodConfigPage> createState() => _VodConfigPageState();
}

class _VodConfigPageState extends State<VodConfigPage> {
  final _controller = TextEditingController();
  List<SourceModule>? _sites;
  List<CatvodSite> _unsupported = const [];
  List<String> _history = const [];
  LocalResourceScan? _localScan;
  String _error = '';
  var _busy = false;
  final _pendingSwitches = <String, bool>{};
  var _installing = false;
  var _cancelRequested = false;
  // 当前 busy 是否可停（302 F）：载入接口/本地扫描可停，
  // 清除等短操作不可停，停止钮只在可停时出现不做假按钮。
  var _cancellableBusy = false;
  var _done = 0;
  var _total = 0;
  var _current = '';

  LocalStore get _store => widget.store;
  AppRepository get _repository => AppScope.of(context).repository;
  // busy 与真禁用分开（296 P1）：_canManage 只管权限，
  // busy 时控件保焦拦动作，不禁用正聚焦控件掉焦。
  bool get _canManage => _store.profile.admin && !_store.locked;

  VoidCallback? _guard(VoidCallback action) => !_canManage
      ? null
      : _busy
      ? () {}
      : action;

  // 删项还焦落点：本地爬虫/历史接口落相邻行，无存活落
  // 添加/载入钮；清除接口后清除钮消失、输入框已空载入钮
  // 禁用（302 F：落禁用钮焦点悬空），改落常启用的
  // 「本地资源」钮。
  final _localFocus = RemovalFocus();
  final _historyFocus = RemovalFocus();
  final _applyFocus = FocusNode(debugLabel: 'vod-apply');
  final _localResourcesFocus = FocusNode(debugLabel: 'vod-local-resources');
  final _addPythonFocus = FocusNode(debugLabel: 'vod-add-python');

  /// 历史接口不列本地资源默认地址：它由「本地资源」按钮载入，
  /// 配置输入框保持空白、不显示这个地址。
  List<String> get _visibleHistory => [
    for (final address in _store.catvodImportHistory)
      if (!isLocalConfigUrl(address)) address,
  ];

  @override
  void initState() {
    super.initState();
    _history = _visibleHistory;
    // 当前接口是本地资源时输入框保持空白，不显示本机默认地址。
    _controller.text = isLocalConfigUrl(_store.vodConfigAddress)
        ? ''
        : _store.vodConfigAddress.isNotEmpty
        ? _store.vodConfigAddress
        : (_history.isEmpty ? '' : _history.first);
    _controller.addListener(_onInputChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _reloadLocalScan();
      await _reload();
      // 订阅站点静默刷新（Go 侧 24 小时节流），有更新再刷列表。
      if (_store.profile.admin && !_store.locked) {
        try {
          final items = await _repository.catvodRefresh(force: false);
          if (items.any((item) => item['updated'] == true)) await _reload();
        } catch (_) {}
      }
    });
  }

  static bool _isIndexAddress(String input) {
    final uri = Uri.tryParse(input);
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.path.toLowerCase().endsWith('/index.json');
  }

  void _onInputChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _controller.removeListener(_onInputChanged);
    _controller.dispose();
    _localFocus.dispose();
    _historyFocus.dispose();
    _applyFocus.dispose();
    _localResourcesFocus.dispose();
    _addPythonFocus.dispose();
    super.dispose();
  }

  /// 当前接口的站点 = 已装爬虫站点，按配置顺序排。
  Future<void> _reload() async {
    try {
      final modules = await _repository.modules();
      final order = _store.sourceOrder;
      final sites =
          [
            for (final module in modules)
              if (module.isCatvod) module,
          ]..sort((a, b) {
            final ai = order.indexOf(a.id);
            final bi = order.indexOf(b.id);
            if (ai != bi) {
              if (ai < 0) return 1;
              if (bi < 0) return -1;
              return ai.compareTo(bi);
            }
            return a.name.compareTo(b.name);
          });
      if (mounted) setState(() => _sites = sites);
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    }
  }

  Future<void> _reloadLocalScan() async {
    try {
      final scan = await scanLocalResources();
      if (mounted) setState(() => _localScan = scan);
    } catch (_) {}
  }

  void _show(String message) {
    if (!mounted || message.isEmpty) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _toggle(String siteId, bool value) async {
    final repository = _repository;
    setState(() => _pendingSwitches[siteId] = value);
    try {
      await saveSetting(context, () async {
        await _store.setSourceEnabled(siteId, value);
      });
    } finally {
      if (mounted) setState(() => _pendingSwitches.remove(siteId));
    }
    if (!value && repository.supportsDownloads) {
      unawaited(
        repository
            .controlDownloads('pauseSource', id: siteId)
            .catchError((_) {}),
      );
    }
  }

  /// 载入接口：装新接口全部可运行站点，移除旧接口的站点。
  Future<void> _apply({LocalResourceScan? local, String? inputOverride}) async {
    final input = (inputOverride ?? _controller.text).trim();
    if (input.isEmpty || _busy) return;
    // 合并页一个输入框自动识别：index.json 是在线仓库，
    // 其余按影视接口载入，相同功能不再两个入口。
    final onIndex = widget.onIndexAddress;
    if (onIndex != null && local == null && _isIndexAddress(input)) {
      setState(() {
        _busy = true;
        _cancellableBusy = true;
        _cancelRequested = false;
        _error = '';
      });
      try {
        await onIndex(input);
        if (_cancelRequested) {
          if (mounted) {
            setState(() => _error = tr('已停止等待：在线仓库列表以当前显示为准'));
          }
        } else {
          _show(tr('在线仓库已切换'));
        }
      } catch (failure) {
        if (mounted) setState(() => _error = '$failure');
      } finally {
        if (mounted) {
          setState(() {
            _busy = false;
            _cancellableBusy = false;
          });
        }
      }
      return;
    }
    setState(() {
      _busy = true;
      _cancellableBusy = true;
      _cancelRequested = false;
      _error = '';
    });
    try {
      final isUrl = input.startsWith('http://') || input.startsWith('https://');
      // 本地文件路径（选文件填入或手输）：绝对路径/file:// 直接
      // 用；相对路径（config.json、py/config.json、./config.json）
      // 以 Candy 目录为基准解析，不要求写完整路径。config 里的
      // 相对 api/ext（./py/甲.py、py/甲.py、../modules/包.zip）
      // 以 config.json 所在目录为基准，由核心解析并校验允许
      // 范围与存在性；粘贴 JSON 无基准，相对路径站点标注不支持。
      final isLocalFile = !isUrl && isLocalConfigInput(input);
      var address = input;
      if (isLocalFile) {
        final rootPaths = await localResourceRootPaths();
        final resolved = resolveLocalConfigInput(
          input,
          rootPaths.first,
          rootPaths: rootPaths,
        );
        if (resolved == null) {
          if (mounted) {
            setState(
              () => _error = tr(
                '相对路径「{0}」超出了 Candy 目录，已拒绝；请把配置文件放进 Candy 目录内再用相对路径载入',
                [input],
              ),
            );
          }
          return;
        }
        address = resolved;
      }
      final sites = await _repository.catvodSites(
        url: isUrl || isLocalFile ? address : '',
        text: isUrl || isLocalFile ? '' : input,
      );
      if (!mounted) return;
      // 拉站点阶段点「停止载入」：请求回来即停，不进安装，
      // 当前接口原样保留（302 F busy 全程有停止入口）。
      if (_cancelRequested) {
        setState(() => _error = tr('已取消载入，当前接口未切换'));
        return;
      }
      if (sites.isEmpty) {
        setState(() => _error = tr('这个接口没有站点，已保留当前接口'));
        return;
      }
      // 配置里 key 重复的站点只装第一份：同 id 并发安装会互相覆盖，
      // 计数/顺序也会重复。
      final seenIds = <String>{};
      final supported = [
        for (final site in sites)
          if (site.supported && seenIds.add(androidSpiderSiteId(site.key)))
            site,
      ];
      if (supported.isEmpty) {
        setState(() {
          _unsupported = sites;
          _error = tr('这个接口没有本机可运行的站点，已保留当前接口');
        });
        return;
      }
      // 订阅（plugins/cms）条目可选装：400 条不一次性全装，
      // 限制级默认不预选；取消则保留当前接口不动。
      var selected = supported;
      if (sites.any((site) => site.subscription)) {
        // 已载入的同一订阅刷新时不重复弹框：按已装条目
        // 自动勾选，换订阅/首次载入才弹选择。
        Set<String>? picked;
        if (input == _store.vodConfigAddress) {
          final installedIds = {
            for (final module in await _repository.modules()) module.id,
          };
          final already = {
            for (final site in sites)
              if (site.subscription &&
                  installedIds.contains(androidSpiderSiteId(site.key)))
                site.key,
          };
          if (already.isNotEmpty) picked = already;
        }
        if (!mounted) return;
        picked ??= await showDialog<Set<String>>(
          context: context,
          builder: (_) => _SubscriptionPickerDialog(sites: sites),
        );
        if (!mounted) return;
        if (picked == null) {
          setState(() => _error = tr('已取消载入订阅，当前接口未切换'));
          return;
        }
        selected = [
          for (final site in supported)
            if (!site.subscription || picked.contains(site.key)) site,
        ];
        if (selected.isEmpty) {
          setState(() => _error = tr('没有勾选要安装的条目，当前接口未切换'));
          return;
        }
      }
      final installedBefore = await _repository.modules();
      if (!mounted) return;
      if (_cancelRequested) {
        setState(() => _error = tr('已取消载入，当前接口未切换'));
        return;
      }
      setState(() {
        _installing = true;
        _done = 0;
        _total = selected.length;
        _current = '';
      });
      var succeeded = 0;
      final failures = <String>[];
      final marked = <String>[];
      var next = 0;
      // 6 路并发安装（同旧导入）：单站 90 秒超时跳过，失败不中断整批。
      Future<void> worker() async {
        while (!_cancelRequested) {
          final index = next++;
          if (index >= selected.length) return;
          final site = selected[index];
          if (mounted) setState(() => _current = site.name);
          try {
            final module = await _repository
                .prepareCatvod(site)
                .timeout(const Duration(seconds: 90));
            await applyModuleInstall(_repository, _store, module);
            succeeded++;
            if (module.error.isNotEmpty) {
              marked.add('${site.name}：${module.error}');
            }
          } on TimeoutException {
            failures.add('${site.name}：${tr('安装超时，已跳过')}');
          } catch (failure) {
            failures.add('${site.name}：$failure');
          }
          if (mounted) setState(() => _done++);
        }
      }

      await Future.wait([
        for (var i = 0; i < 6 && i < selected.length; i++) worker(),
      ]);
      if (!mounted) return;
      final cancelled = _cancelRequested && _done < selected.length;
      if (succeeded == 0) {
        // 全部失败不换接口：旧站点保留，免得一次坏接口清空。
        setState(
          () => _error = tr('接口载入失败，已保留当前接口：{0}', [
            failures.take(3).join(tr('；')),
          ]),
        );
        return;
      }
      // 换接口旧站消失：不在新接口可运行集合里的爬虫站点全部移除。
      // 本地扫描不完整（scanError）时例外：未扫到的站可能
      // 只是目录暂时读不了，禁止当删掉的站清理。
      var removed = 0;
      final removeFailures = <String>[];
      if (!cancelled) {
        if (!(local?.scanError ?? false)) {
          final keepIds = {
            for (final site in selected) androidSpiderSiteId(site.key),
          };
          for (final stale in replacedCatvodSites(
            installed: installedBefore,
            currentSiteIds: keepIds,
          )) {
            try {
              await _repository.uninstallModule(stale.id);
              removed++;
            } catch (failure) {
              removeFailures.add('${stale.name}：$failure');
            }
          }
        }
        // 本地资源地址落盘只存无令牌基地址：带令牌的地址
        // 重启即失效，存下来只会被原样复用吃 403；识别与
        // 刷新都认基地址，实际请求时生成当前地址。
        await _store.setVodConfigAddress(
          isLocalConfigUrl(input)
              ? localConfigUrl
              : isUrl || isLocalFile
              ? input
              : '',
        );
        await _store.setConfigLoaded(true);
        try {
          await _store.setSourceOrder([
            for (final site in selected) androidSpiderSiteId(site.key),
          ]);
        } catch (_) {}
      }
      // 取消时不切换当前接口（旧站保留、地址不变），只记历史方便重试。
      if ((isUrl || isLocalFile) && !isLocalConfigUrl(input)) {
        await _store.addCatvodImportHistory(input);
      }
      if (!mounted) return;
      setState(() {
        _history = _visibleHistory;
        _unsupported = [
          for (final site in sites)
            if (!site.supported) site,
        ];
      });
      await _reload();
      _show(
        [
          if (local != null)
            tr('本地资源：Python 爬虫 {0} 个，JS 爬虫 {1} 个', [
              local.pythonCount,
              local.jsCount,
            ]),
          tr('已载入 {0} 个站点', [succeeded]),
          if (local?.scanError ?? false) tr('部分本地目录不可读，已保留未扫到的已装站点'),
          if (removed > 0) tr('旧接口 {0} 个站点已消失', [removed]),
          if (cancelled)
            tr('已取消，当前接口未切换，剩余 {0} 个未安装', [selected.length - _done]),
          if (removeFailures.isNotEmpty)
            tr('{0} 个旧站移除失败：{1}', [
              removeFailures.length,
              removeFailures.take(5).join(tr('；')),
            ]),
          if (marked.isNotEmpty)
            tr('{0} 个校验失败已保留标注：{1}', [
              marked.length,
              marked.take(5).join(tr('；')),
            ]),
          if (failures.isNotEmpty)
            tr('{0} 个失败：{1}', [
              failures.length,
              failures.take(5).join(tr('；')),
            ]),
        ].join(tr('，')),
      );
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _cancellableBusy = false;
          _installing = false;
          _current = '';
        });
      }
    }
  }

  /// 本地资源：点按重新扫描 Candy/py 与 Candy/js 两目录
  /// 生成配置再载入（刷新+载入一步，热加载：新放的爬虫
  /// 进来、删掉的消失），不再另设长按/刷新按钮。载入提示
  /// 报 Python/JS 个数，与载入 FongMi 接口同口径。
  /// 刷新已保存的当前接口（不是输入框里未载入的改动）；
  /// 本地资源不把默认地址填进输入框，保持空白。
  void _refreshInterface() {
    if (isLocalConfigUrl(_store.vodConfigAddress)) {
      _loadLocalResources();
    } else {
      _controller.text = _store.vodConfigAddress;
      _apply();
    }
  }

  Future<void> _loadLocalResources() async {
    if (!_canManage || _busy) return;
    // 默认地址只用于载入，不填进配置输入框，输入框保持空白。
    _controller.clear();
    setState(() {
      _busy = true;
      _cancellableBusy = true;
      _cancelRequested = false;
      _error = '';
    });
    LocalResourceScan scan;
    try {
      scan = await refreshLocalResources();
    } catch (failure) {
      if (mounted) {
        setState(() {
          _busy = false;
          _cancellableBusy = false;
          _error = tr('本地资源服务启动失败：{0}', [failure]);
        });
      }
      return;
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _cancellableBusy = false;
      _localScan = scan;
    });
    if (_cancelRequested) {
      _show(tr('已取消载入本地资源，当前接口未切换'));
      return;
    }
    if (scan.sites.isEmpty) {
      if (!scan.readable || scan.scanError) {
        // 扫不到不等于删空：没权限/部分目录不可读时保留
        // 已装站，明确提示，不标记失效更不卸载。
        _show(tr('本地资源目录不可读（可能没有全部文件访问权限），已保留已装站点。'));
        return;
      }
      // 确认删空：标记残留本地站失效（不删数据），与启动
      // 热加载同口径。
      await markConfirmedEmptyLocalSitesInvalid(_repository, scan, _store);
      await _reload();
      _show(
        tr(
          '本地资源为空：还没有 Python/JS 爬虫文件。点「添加 Python 爬虫」或「添加 JS 爬虫」添加文件，或把文件放进 {0}/py 与 {0}/js 后点「本地资源」刷新载入。',
          [scan.rootPath],
        ),
      );
      return;
    }
    await _apply(local: scan, inputOverride: scan.configUrl);
  }

  /// 本地资源列表管理：删掉爬虫文件后重新扫描；当前接口是
  /// 本地资源时同步站点（删掉的站消失），删空则标记对应站点失效。
  Future<void> _deleteLocalSite(SmartLoadSite site) async {
    if (!_canManage || _busy) return;
    final idsBefore = [
      for (final item in _localScan?.sites ?? const <SmartLoadSite>[]) item.key,
    ];
    // 同名查全部扫描目录（305 P2-5）：主目录遮蔽旧目录
    // 同名副本，只删主目录旧脚本会复活成站点；一并删。
    final copies = localScriptCopies(
      _localScan?.effectiveRootPaths ?? [site.path],
      isPython: site.isPython,
      name: p.basename(site.relativePath),
    );
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('删除本地爬虫？')),
        content: Text(
          copies.length > 1
              ? tr('文件 {0} 在 {1} 个位置都有副本，将全部删除，对应站点随之消失，不会复活。', [
                  site.relativePath,
                  copies.length,
                ])
              : tr('文件 {0} 会被删除，对应站点随之消失。', [site.relativePath]),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(tr('删除')),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    try {
      final targets = copies.isEmpty ? [File(site.path)] : copies;
      for (final target in targets) {
        if (await target.exists()) await target.delete();
      }
    } catch (failure) {
      _show(tr('删除失败：{0}', [failure]));
      return;
    }
    await _reloadLocalScan();
    void refocus() => _localFocus.refocusAfterRemoval(
      idsBefore: idsBefore,
      removedId: site.key,
      fallback: _addPythonFocus,
    );
    if (!isLocalConfigUrl(_store.vodConfigAddress)) {
      _show(tr('已删除 {0}', [site.name]));
      refocus();
      return;
    }
    final scan = _localScan;
    if (scan != null && scan.sites.isNotEmpty) {
      await _loadLocalResources();
      refocus();
      return;
    }
    // 删空走与启动/点本地资源相同的标记失效口径（不删
    // 数据）；helper 没认出本地站（旧记录 configUrl 缺失
    // 等）时兜底标记刚删的这一站失效。scanError 时 helper
    // 不动其他站，但用户刚亲手删的这一站照常标记。
    var removed = 0;
    if (scan != null) {
      removed = await markConfirmedEmptyLocalSitesInvalid(
        _repository,
        scan,
        _store,
      );
    }
    if (removed == 0) {
      try {
        await _store.setSourceEnabled(androidSpiderSiteId(site.key), false);
      } catch (_) {}
    }
    await _reload();
    _show(
      tr(
        '本地资源为空：还没有 Python/JS 爬虫文件。点「添加 Python 爬虫」或「添加 JS 爬虫」添加文件，或把文件放进 {0}/py 与 {0}/js 后点「本地资源」刷新载入。',
        [scan?.rootPath ?? ''],
      ),
    );
    refocus();
  }

  /// APP 内管理 py/js：选文件导入到 Candy/py 或 Candy/js，
  /// 可多选；不按扩展名过滤选择器——部分安卓文件管理器按
  /// MIME 过滤会把 .py/.js 藏掉大半（整夹只剩几个），改为
  /// 全文件可选、回来按扩展名筛，非对应扩展名报失败跳过。
  /// 同名先确认覆盖；导入后自动载入本地资源（新爬虫立即
  /// 成为站点，不再停在「未载入」等手动点）。
  Future<void> _addLocalFiles({required bool isPython}) async {
    if (!_canManage || _busy) return;
    final extension = isPython ? 'py' : 'js';
    // 安卓优先用应用内文件浏览器：系统选择器会停在上次子目录、
    // 按 MIME 藏文件，整夹五十多个只显示几个；应用内浏览直接
    // 列目录全部 .py/.js，可多选、可全选本夹。读不了存储
    // （没给全部文件访问）时回退系统选择器。
    var picked = <({String name, Future<List<int>> Function() read})>[];
    if (Platform.isAndroid) {
      final browsed = await showDialog<List<File>>(
        context: context,
        builder: (_) => LocalFileBrowser(extension: extension),
      );
      if (!mounted) return;
      if (browsed != null) {
        if (browsed.isEmpty) return;
        picked = [
          for (final file in browsed)
            (name: p.basename(file.path), read: () => file.readAsBytes()),
        ];
      }
    }
    try {
      if (picked.isEmpty) {
        final systemPicked = await FilePicker.pickFiles(
          dialogTitle: tr(isPython ? '选择 Python 爬虫文件（可多选）' : '选择 JS 爬虫文件（可多选）'),
        );
        picked = [
          for (final file in systemPicked)
            (name: file.name, read: file.readAsBytes),
        ];
      }
    } on PlatformException catch (error) {
      _show(
        error.code == 'explorer_not_found'
            ? tr('当前设备没有系统文件管理器')
            : tr('添加失败：{0}', [error]),
      );
      return;
    } catch (failure) {
      _show(tr('添加失败：{0}', [failure]));
      return;
    }
    if (picked.isEmpty || !mounted) return;
    final matching = [
      for (final file in picked)
        if (file.name.toLowerCase().endsWith('.$extension')) file,
    ];
    final skipped = picked.length - matching.length;
    if (matching.isEmpty) {
      _show(tr('所选文件里没有 .{0} 爬虫文件，已跳过 {1} 个', [extension, skipped]));
      return;
    }
    final rootPaths = await localResourceRootPaths();
    final rootPath = rootPaths.first;
    final existing = [
      for (final file in matching)
        if (localScriptCopies(
          rootPaths,
          isPython: isPython,
          name: file.name,
        ).isNotEmpty)
          file.name,
    ];
    if (existing.isNotEmpty && mounted) {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(tr('覆盖已有爬虫？')),
          content: Text(
            tr('{0} 已存在（含旧位置同名副本），继续会覆盖主目录文件，旧副本仍被遮蔽；删除时将一并删除全部副本。', [
              existing.join(tr('、')),
            ]),
          ),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('取消')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('覆盖')),
            ),
          ],
        ),
      );
      if (accepted != true || !mounted) return;
    }
    var added = 0;
    final addedNames = <String>[];
    final failures = <String>[];
    for (final file in matching) {
      try {
        await writeLocalResourceFile(
          rootPath: rootPath,
          isPython: isPython,
          fileName: file.name,
          bytes: await file.read(),
        );
        added++;
        addedNames.add(file.name);
      } catch (failure) {
        failures.add('${file.name}：$failure');
      }
    }
    await _reloadLocalScan();
    // 落盘后校验真进扫描（305 F1）：没进的报错不报成功。
    final scanAfterAdd = _localScan;
    if (scanAfterAdd != null) {
      for (final name in addedNames) {
        if (!scanContainsLocalScript(
          scanAfterAdd,
          isPython: isPython,
          name: name,
        )) {
          failures.add('$name：${tr('已保存但本地资源扫描未确认到它（目录可能不可读），请点「本地资源」刷新确认')}');
        }
      }
    }
    if (added > 0) {
      // 自动载入：不管当前接口是不是本地资源，添加完直接
      // 切换载入，站点立刻可用，不停在「未载入」。
      if (skipped > 0 || failures.isNotEmpty) {
        _show(
          [
            if (skipped > 0) tr('已跳过 {0} 个非 .{1} 文件', [skipped, extension]),
            if (failures.isNotEmpty)
              tr('{0} 个失败：{1}', [
                failures.length,
                failures.take(3).join(tr('；')),
              ]),
          ].join(tr('，')),
        );
      }
      await _loadLocalResources();
      return;
    }
    _show(
      [
        if (skipped > 0) tr('已跳过 {0} 个非 .{1} 文件', [skipped, extension]),
        if (failures.isNotEmpty)
          tr('{0} 个失败：{1}', [failures.length, failures.take(3).join(tr('；'))]),
      ].join(tr('，')),
    );
  }

  /// 本地爬虫行与模块管理行同形：删除（描边图标钮）+ 启用开关
  /// 并排在一行，不再本地列表只删、下面站点区再重复列一遍开关。
  Widget _localSiteRow(SmartLoadSite site) {
    final siteId = androidSpiderSiteId(site.key);
    SourceModule? installed;
    for (final module in _sites ?? const <SourceModule>[]) {
      if (module.id == siteId) {
        installed = module;
        break;
      }
    }
    final enabled = _pendingSwitches[siteId] ?? _store.sourceEnabled(siteId);
    return SettingsTile(
      key: ValueKey('local-site-${site.key}'),
      focusNode: _localFocus.nodeFor(site.key),
      // 行可聚焦作删项还焦落点；点按/OK 切换启用与行尾
      // 开关同效（310：此前空动作，TV 落焦按 OK 无反应像
      // 死钮，与听歌音源行同口径）。busy/无权限保焦不动作。
      onTap: _canManage && SourceSite.isAvailable(siteId)
          ? _guard(() => _toggle(siteId, !enabled))
          : () {},
      busy: _busy,
      icon: site.isPython ? Icons.terminal_rounded : Icons.javascript_rounded,
      iconColor: site.isPython
          ? const Color(0xFF0A84FF)
          : const Color(0xFFFFD60A),
      title: site.name,
      subtitle: [
        site.relativePath,
        if (installed == null)
          tr('未载入')
        else if (installed.error.isNotEmpty)
          tr('校验失败：{0}', [installed.error])
        else if (!enabled)
          tr('已禁用'),
      ].join(' · '),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          FocusRing(
            radius: 20,
            child: IconButton.outlined(
              visualDensity: VisualDensity.compact,
              tooltip: tr('删除'),
              icon: const Icon(Icons.delete_outline_rounded, size: 18),
              onPressed: _guard(() => _deleteLocalSite(site)),
            ),
          ),
          Switch(
            value: enabled,
            // busy 拦切换保焦，不禁用正聚焦开关。
            onChanged: _busy && _canManage && SourceSite.isAvailable(siteId)
                ? (_) {}
                : _canManage && SourceSite.isAvailable(siteId)
                ? (value) => _toggle(siteId, value)
                : null,
          ),
        ],
      ),
    );
  }

  Future<void> _clear() async {
    final sites = _sites ?? const <SourceModule>[];
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('清除影视配置？')),
        content: Text(
          tr('当前接口和它的 {0} 个站点都会消失，追剧、观看记录和已下载视频保留。', [sites.length]),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(tr('清除')),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    setState(() {
      _busy = true;
      _cancellableBusy = false;
    });
    try {
      var failures = 0;
      for (final site in sites) {
        try {
          await _repository.uninstallModule(site.id);
        } catch (_) {
          failures++;
        }
      }
      if (failures > 0) {
        // 没清干净就保留当前接口地址，别报已清除却留着站点。
        if (mounted) {
          setState(() => _error = tr('{0} 个站点清除失败，已保留当前接口', [failures]));
        }
        await _reload();
        return;
      }
      await _store.setVodConfigAddress('');
      await _store.setConfigLoaded(false);
      await widget.onClear?.call();
      _controller.clear();
      if (!mounted) return;
      setState(() => _unsupported = const []);
      await _reload();
      _show(tr('影视配置已清除'));
      // 清除钮随地址清空消失、载入钮因输入框空而禁用：
      // 焦点落常启用的本地资源钮，不落禁用钮悬空。
      refocusIfLost(_localResourcesFocus);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  (IconData, Color) _siteIcon(SourceModule site) {
    if (site.isOnlineType4) {
      return (Icons.cloud_outlined, const Color(0xFF30D158));
    }
    return switch (site.runtime) {
      'catvod-python' => (Icons.terminal_rounded, const Color(0xFF0A84FF)),
      _ => (Icons.javascript_rounded, const Color(0xFFFFD60A)),
    };
  }

  String _siteKind(SourceModule site) => sourceModuleTypeLabel(site);

  Widget _siteRow(SourceModule site) {
    final (icon, color) = _siteIcon(site);
    final enabled = _pendingSwitches[site.id] ?? _store.sourceEnabled(site.id);
    // 整行可点/可聚焦（TV 遥控与触控都一样），不只开关一小块；
    // 校验失败的站点更要能禁止，不能把开关灰掉。
    return SwitchTile(
      key: ValueKey('vod-site-${site.id}'),
      busy: _busy,
      icon: icon,
      iconColor: color,
      title: site.name,
      subtitle: site.error.isNotEmpty
          ? tr('校验失败：{0}', [site.error])
          : _siteKind(site),
      value: enabled,
      onChanged: _canManage && SourceSite.isAvailable(site.id)
          ? (value) => _toggle(site.id, value)
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final sites = _sites;
    // 当前接口是本地资源时，站点已在上方本地资源列表里带删除+
    // 开关列全，下面站点区不再重复列同一批；只留本地列表没有的
    // 站点与不支持站点（如残留/异常），全重复则整区隐藏。
    final localActive = isLocalConfigUrl(_store.vodConfigAddress);
    final localSiteIds = {
      for (final site in _localScan?.sites ?? const <SmartLoadSite>[])
        androidSpiderSiteId(site.key),
    };
    final localSiteKeys = {
      for (final site in _localScan?.sites ?? const <SmartLoadSite>[]) site.key,
    };
    final visibleSites = sites == null || !localActive
        ? sites
        : [
            for (final site in sites)
              if (!localSiteIds.contains(site.id)) site,
          ];
    final visibleUnsupported = !localActive
        ? _unsupported
        : [
            for (final site in _unsupported)
              if (!localSiteKeys.contains(site.key)) site,
          ];
    final showSitesSection =
        sites == null ||
        sites.isEmpty ||
        (visibleSites?.isNotEmpty ?? false) ||
        visibleUnsupported.isNotEmpty;
    // 载入中拦截返回：中途离开会让安装在后台继续、结果无处提示；
    // 要停先点「停止载入」。
    return PopScope(
      canPop: !_busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          // BACK 被拦时把焦点送到停止钮（302 F）：六键
          // 用户不用在整页找停止入口，OK 即停；不可停的
          // 短 busy 落载入钮说明状态。
          if (_applyFocus.context?.mounted ?? false) {
            _applyFocus.requestFocus();
          }
          _show(
            _installing
                ? tr('正在载入 {0}/{1}，点「停止载入」可取消', [_done, _total])
                : _cancellableBusy
                ? tr('正在载入，点「停止载入」可取消')
                : tr('读取中…'),
          );
        }
      },
      child: ListenableBuilder(
        listenable: _store,
        builder: (context, _) => Scaffold(
          appBar: widget.embedded
              ? null
              : AppBar(
                  title: Text(tr('影视配置')),
                  actions: [
                    if (_store.vodConfigAddress.isNotEmpty)
                      IconButton(
                        tooltip: tr('刷新接口'),
                        icon: const Icon(Icons.refresh_rounded),
                        onPressed: _guard(_refreshInterface),
                      ),
                    const SizedBox(width: 8),
                  ],
                ),
          body: LayoutBuilder(
            builder: (_, constraints) {
              final side = ((constraints.maxWidth - 720) / 2).clamp(
                16.0,
                double.infinity,
              );
              return ListView(
                padding: EdgeInsets.fromLTRB(side, 12, side, 32),
                children: [
                  Text(
                    Platform.isIOS
                        ? tr(
                            '输入 FongMi 影视接口，站点由内置 JS 引擎运行（iOS 不支持 Python 爬虫，Java jar 站点已不支持）。换接口后旧接口的站点消失、不保留；下面只能启用或禁止站点。仅载入信任的接口。',
                          )
                        : tr(
                            '输入 FongMi 影视接口，站点由内置 Python / JS 引擎运行（Java jar 站点已不支持）。换接口后旧接口的站点消失、不保留；下面只能启用或禁止站点。爬虫是第三方代码，可访问网络与本机文件，仅载入信任的接口。',
                          ),
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 16),
                  FormTextField(
                    controller: _controller,
                    multiline: true,
                    // 手机/PC 多行键盘粘贴相对路径/JSON 不变；
                    // TV 手动输入+扫码钮载入（309 定版，不走逐格
                    // 键盘），扫码回填直接自动载入。
                    url: true,
                    onSubmitted: (_) {
                      if (_canManage && !_busy) unawaited(_apply());
                    },
                    scanStore: _store,
                    scanTitle: tr('推送影视配置到糖果'),
                    scanHint: tr(
                      '粘贴影视 json 接口或仓库 index 地址，点发送后填入电视。仅载入信任的接口，换接口后旧接口站点消失。',
                    ),
                    scanPlaceholder: 'https://…/config.json',
                    scanValidate: isValidConfigPushUrl,
                    scanInvalidMessage: tr(
                      '接口地址不对，填 http 或 https 开头的 json 接口地址',
                    ),
                    decoration: InputDecoration(
                      labelText: widget.onIndexAddress == null
                          ? tr('点播接口')
                          : tr('接口 / 仓库地址'),
                      hintText: widget.onIndexAddress == null
                          ? tr(
                              'https://…/config.json、Candy 相对路径（如 config.json、py/config.json）或粘贴 JSON',
                            )
                          : tr('影视接口 config.json 或在线仓库 index.json'),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 9,
                    runSpacing: 9,
                    children: [
                      FocusRing(
                        radius: 20,
                        child: FilledButton.icon(
                          focusNode: _applyFocus,
                          // busy 全程保焦可聚焦：可停时是停止钮，
                          // 不可停时 noop 说明状态，不因输入框
                          // 空被禁用掉焦（BACK 还焦也落得上）。
                          onPressed: _busy
                              ? _cancellableBusy
                                    ? () => setState(
                                        () => _cancelRequested = true,
                                      )
                                    : () {}
                              : !_canManage || _controller.text.trim().isEmpty
                              ? null
                              : _apply,
                          icon: Icon(
                            _busy && _cancellableBusy
                                ? Icons.stop_rounded
                                : Icons.download_rounded,
                            size: 18,
                          ),
                          label: Text(
                            _busy && _cancellableBusy
                                ? _cancelRequested
                                      ? tr('正在停止…')
                                      : tr('停止载入')
                                : _busy
                                ? tr('读取中…')
                                : tr('载入接口'),
                          ),
                        ),
                      ),
                      // 扫码首选（303）：TV 原地弹窗扫码自动载入，
                      // 不再跳推送页；手机/PC 保留扫码推送页。
                      if (AppScope.of(context).television)
                        ScanInputButton(
                          store: _store,
                          filled: true,
                          enabled: _canManage,
                          busy: _busy,
                          title: tr('推送影视配置到糖果'),
                          hint: tr(
                            '粘贴影视 json 接口地址，点发送后电视自动载入。仅载入信任的接口，换接口后旧接口站点消失。',
                          ),
                          placeholder: 'https://…/config.json',
                          validate: isValidConfigPushUrl,
                          invalidMessage: tr(
                            '接口地址不对，填 http 或 https 开头的 json 接口地址',
                          ),
                          onSubmit: (url) async {
                            _controller.text = url;
                            if (mounted) {
                              setState(() {
                                _busy = true;
                                _cancellableBusy = true;
                                _cancelRequested = false;
                              });
                            }
                            try {
                              final onIndex = widget.onIndexAddress;
                              if (onIndex != null && _isIndexAddress(url)) {
                                await onIndex(url);
                                return tr('在线仓库已切换');
                              }
                              final message = await loadVodConfigUrl(
                                _repository,
                                _store,
                                url,
                                shouldCancel: () =>
                                    RemoteReceiver
                                        .instance
                                        .scanCancelRequested ||
                                    _cancelRequested,
                              );
                              await _reload();
                              return message;
                            } finally {
                              if (mounted) {
                                setState(() {
                                  _busy = false;
                                  _cancellableBusy = false;
                                });
                              }
                            }
                          },
                          onResult: _show,
                        )
                      else
                        FocusRing(
                          radius: 20,
                          child: OutlinedButton.icon(
                            onPressed: _guard(
                              () => Navigator.of(context).push(
                                MaterialPageRoute<void>(
                                  builder: (_) => ScanPushPage(
                                    store: _store,
                                    configPush: true,
                                  ),
                                ),
                              ),
                            ),
                            icon: const Icon(Icons.qr_code_2_rounded, size: 18),
                            label: Text(tr('扫码推送')),
                          ),
                        ),
                      FocusRing(
                        radius: 20,
                        child: OutlinedButton.icon(
                          focusNode: _localResourcesFocus,
                          onPressed: _guard(_loadLocalResources),
                          icon: const Icon(Icons.folder_open_rounded, size: 18),
                          label: Text(tr('本地资源')),
                        ),
                      ),
                      if (widget.embedded && _store.vodConfigAddress.isNotEmpty)
                        FocusRing(
                          radius: 20,
                          child: OutlinedButton.icon(
                            onPressed: _guard(_refreshInterface),
                            icon: const Icon(Icons.refresh_rounded, size: 18),
                            label: Text(tr('刷新接口')),
                          ),
                        ),
                      if (_store.vodConfigAddress.isNotEmpty ||
                          widget.indexLoaded)
                        FocusRing(
                          radius: 20,
                          child: OutlinedButton.icon(
                            onPressed: _guard(_clear),
                            icon: const Icon(
                              Icons.delete_outline_rounded,
                              size: 18,
                            ),
                            label: Text(tr('清除接口')),
                          ),
                        ),
                    ],
                  ),
                  if (_installing) ...[
                    const SizedBox(height: 12),
                    LinearProgressIndicator(
                      value: _total == 0 ? null : _done / _total,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      tr('正在载入 {0}/{1}{2}', [
                        _done,
                        _total,
                        _current.isEmpty ? '' : ' · $_current',
                      ]),
                      style: theme.textTheme.labelLarge,
                    ),
                  ],
                  if (_busy && _cancelRequested && !_installing) ...[
                    const SizedBox(height: 12),
                    Text(
                      tr('正在停止，当前请求结束后取消，当前接口保留…'),
                      style: theme.textTheme.labelLarge,
                    ),
                  ],
                  if (_error.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Text(
                      _error,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ],
                  if (widget.middleSections.isNotEmpty) ...[
                    const SizedBox(height: 20),
                    ...widget.middleSections,
                  ],
                  const SizedBox(height: 20),
                  Text(
                    _localScan == null
                        ? tr('本地资源')
                        : tr('本地资源（Python {0} · JS {1}）', [
                            _localScan!.pythonCount,
                            _localScan!.jsCount,
                          ]),
                    style: theme.textTheme.titleSmall,
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 9,
                    runSpacing: 9,
                    children: [
                      FocusRing(
                        radius: 20,
                        child: OutlinedButton.icon(
                          focusNode: _addPythonFocus,
                          onPressed: _guard(
                            () => _addLocalFiles(isPython: true),
                          ),
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: Text(tr('添加 Python 爬虫')),
                        ),
                      ),
                      FocusRing(
                        radius: 20,
                        child: OutlinedButton.icon(
                          onPressed: _guard(
                            () => _addLocalFiles(isPython: false),
                          ),
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: Text(tr('添加 JS 爬虫')),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (_localScan == null || _localScan!.sites.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        tr(
                          '还没有爬虫文件：点上方「添加 Python 爬虫」或「添加 JS 爬虫」添加文件，或把 Python 爬虫放进 Candy/py、JS 爬虫放进 Candy/js，点「本地资源」刷新载入。',
                        ),
                      ),
                    )
                  else
                    GroupCard(
                      children: [
                        for (final site in _localScan!.sites)
                          _localSiteRow(site),
                      ],
                    ),
                  // 热加载扫描到的用户 config：点选填入相对路径，
                  // 确认后点「载入接口」按本地文件载入，config 里
                  // 的相对 api/ext 以它所在目录为基准解析。
                  if (_localScan != null && _localScan!.configs.isNotEmpty) ...[
                    const SizedBox(height: 20),
                    Text(tr('Candy 里的配置文件'), style: theme.textTheme.titleSmall),
                    const SizedBox(height: 8),
                    GroupCard(
                      children: [
                        for (final config in _localScan!.configs)
                          SettingsTile(
                            key: ValueKey('vod-config-${config.relativePath}'),
                            busy: _busy,
                            icon: Icons.description_outlined,
                            title: config.relativePath,
                            subtitle: switch (config.kind) {
                              'subscription' => tr(
                                '{0}插件订阅 · {1} 条{2} · 点选后载入可选装',
                                [
                                  config.name.isEmpty
                                      ? ''
                                      : '${config.name} · ',
                                  config.siteCount,
                                  config.adultCount > 0
                                      ? tr('（含限制级 {0} 条，默认不装）', [
                                          config.adultCount,
                                        ])
                                      : '',
                                ],
                              ),
                              'plugin' => tr('idj 插件{0} · 点选后载入安装', [
                                config.name.isEmpty ? '' : ' · ${config.name}',
                              ]),
                              'multiRepo' => tr('多仓配置 · {0} 个仓库 · 载入后逐个选', [
                                config.siteCount,
                              ]),
                              'lives' => tr('只有直播源 · 糖果已不支持直播'),
                              _ => tr('{0} 个站点 · 相对路径以配置文件所在目录为基准', [
                                config.siteCount,
                              ]),
                            },
                            onTap: () {
                              // 填绝对路径（305 P1-3）：只填相对
                              // 路径会按主目录/猜兄弟目录解析，
                              // 旧目录 config 在 mac 容器/Win
                              // 重定向下找不到或载错文件。
                              _controller.value = TextEditingValue(
                                text: config.path,
                                selection: TextSelection.collapsed(
                                  offset: config.path.length,
                                ),
                              );
                            },
                          ),
                      ],
                    ),
                  ],
                  if (_history.isNotEmpty) ...[
                    const SizedBox(height: 20),
                    Text(tr('历史接口'), style: theme.textTheme.titleSmall),
                    const SizedBox(height: 8),
                    GroupCard(
                      children: [
                        for (final address in _history)
                          SettingsTile(
                            key: ValueKey('vod-history-$address'),
                            focusNode: _historyFocus.nodeFor(address),
                            busy: _busy,
                            icon: Icons.history_rounded,
                            title: address,
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (address == _store.vodConfigAddress)
                                  const Icon(Icons.check_rounded, size: 20),
                                IconButton(
                                  tooltip: tr('删除'),
                                  icon: const Icon(Icons.delete_outline),
                                  onPressed: _guard(() async {
                                    final idsBefore = [..._history];
                                    await _store.removeCatvodImportHistory(
                                      address,
                                    );
                                    if (mounted) {
                                      setState(
                                        () => _history = _visibleHistory,
                                      );
                                    }
                                    // 落相邻历史行（不是其删除钮），
                                    // 无存活落载入钮。
                                    _historyFocus.refocusAfterRemoval(
                                      idsBefore: idsBefore,
                                      removedId: address,
                                      fallback: _applyFocus,
                                    );
                                  }),
                                ),
                              ],
                            ),
                            // 点选只填入输入框，确认后点「载入接口」才换接口，
                            // 避免误触直接把当前站点全换掉。
                            onTap: () {
                              _controller.value = TextEditingValue(
                                text: address,
                                selection: TextSelection.collapsed(
                                  offset: address.length,
                                ),
                              );
                            },
                          ),
                      ],
                    ),
                  ],
                  if (showSitesSection) ...[
                    const SizedBox(height: 24),
                    Text(
                      visibleSites == null
                          ? tr('站点')
                          : tr('站点（{0} 个）', [visibleSites.length]),
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 8),
                    if (visibleSites == null)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 24),
                        child: Center(child: CircularProgressIndicator()),
                      )
                    else if (visibleSites.isEmpty && visibleUnsupported.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Text(tr('还没有站点，输入接口后点「载入接口」。')),
                      )
                    else
                      GroupCard(
                        children: [
                          for (final site in visibleSites) _siteRow(site),
                          for (final site in visibleUnsupported)
                            SettingsTile(
                              icon: Icons.block_rounded,
                              title: site.name,
                              subtitle: site.reason,
                            ),
                        ],
                      ),
                  ],
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// 应用内文件浏览器（安卓）：直接列目录，全部 .py/.js 都显示、
/// 可多选、可全选本夹，不受系统选择器子目录记忆与 MIME
/// 过滤影响。返回选中文件；取消/BACK 返回空表（302 F：
/// 此前 BACK 返回 null 被调用方当「系统选择器」回退，
/// 按返回反而弹出系统选择器）；只有点「系统选择器」
/// 返回 null，调用方才回退。[rootPath] 供用例注入临时目录。
class LocalFileBrowser extends StatefulWidget {
  const LocalFileBrowser({
    super.key,
    required this.extension,
    this.rootPath = '/storage/emulated/0',
  });
  final String extension;
  final String rootPath;

  @override
  State<LocalFileBrowser> createState() => _LocalFileBrowserState();
}

class _LocalFileBrowserState extends State<LocalFileBrowser> {
  String get _root => widget.rootPath;
  late String _path = _root;
  // 空目录/读不了时的落点与首项落点（302 F 空目录无落点）。
  final _cancelFocus = FocusNode(debugLabel: 'file-browser-cancel');
  final _firstEntryFocus = FocusNode(debugLabel: 'file-browser-first');
  List<Directory> _dirs = const [];
  List<File> _files = const [];
  final _selected = <String>{};
  String _error = '';
  var _loading = true;

  @override
  void initState() {
    super.initState();
    _load(_path);
  }

  @override
  void dispose() {
    _cancelFocus.dispose();
    _firstEntryFocus.dispose();
    super.dispose();
  }

  Future<void> _load(String path) async {
    setState(() => _loading = true);
    try {
      final entities = await Directory(path).list().toList();
      final dirs = <Directory>[];
      final files = <File>[];
      for (final entity in entities) {
        final name = p.basename(entity.path);
        if (name.startsWith('.')) continue;
        if (entity is Directory) {
          dirs.add(entity);
        } else if (entity is File &&
            name.toLowerCase().endsWith('.${widget.extension}')) {
          files.add(entity);
        }
      }
      int byName(FileSystemEntity a, FileSystemEntity b) => p
          .basename(a.path)
          .toLowerCase()
          .compareTo(p.basename(b.path).toLowerCase());
      dirs.sort(byName);
      files.sort(byName);
      if (!mounted) return;
      setState(() {
        _path = path;
        _dirs = dirs;
        _files = files;
        _error = '';
        _loading = false;
      });
      // 进空目录正聚焦行被拆、焦点悬空：落取消钮；
      // 非空且焦点丢了落首项。有真实焦点不抢。
      if (_remoteForm(context)) {
        refocusIfLost(
          dirs.isEmpty && files.isEmpty ? _cancelFocus : _firstEntryFocus,
        );
      }
    } catch (failure) {
      if (!mounted) return;
      setState(() {
        _error = '$failure';
        _loading = false;
      });
      if (_remoteForm(context)) refocusIfLost(_cancelFocus);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // BACK/点外 = 取消（空表），不返回 null 误触系统选择器。
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) Navigator.pop(context, <File>[]);
      },
      child: AlertDialog(
        title: Text(
          tr(
            widget.extension == 'py'
                ? '选择 Python 爬虫文件（可多选）'
                : '选择 JS 爬虫文件（可多选）',
          ),
        ),
        content: SizedBox(
          width: double.maxFinite,
          height: MediaQuery.sizeOf(context).height * 0.6,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _path,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall,
              ),
              Row(
                children: [
                  TextButton.icon(
                    onPressed: _path == _root
                        ? null
                        : () => _load(Directory(_path).parent.path),
                    icon: const Icon(Icons.arrow_upward_rounded),
                    label: Text(tr('上级目录')),
                  ),
                  TextButton(
                    onPressed: _files.isEmpty
                        ? null
                        : () => setState(
                            () => _selected.addAll(
                              _files.map((file) => file.path),
                            ),
                          ),
                    child: Text(tr('全选本夹 {0} 个', [_files.length])),
                  ),
                ],
              ),
              const Divider(height: 1),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _error.isNotEmpty
                    ? Center(
                        child: Text(
                          tr('读不了这个目录：{0}。请给糖果开「全部文件访问」，或用系统选择器。', [_error]),
                        ),
                      )
                    : _dirs.isEmpty && _files.isEmpty
                    ? Center(
                        child: Text(tr('这个文件夹里没有 .{0} 文件', [widget.extension])),
                      )
                    : ListView(
                        children: [
                          for (final (index, dir) in _dirs.indexed)
                            ListTile(
                              focusNode: index == 0 ? _firstEntryFocus : null,
                              autofocus: _remoteForm(context) && index == 0,
                              leading: const Icon(Icons.folder_rounded),
                              title: Text(p.basename(dir.path)),
                              trailing: const Icon(Icons.chevron_right_rounded),
                              onTap: () => _load(dir.path),
                            ),
                          for (final (index, file) in _files.indexed)
                            CheckboxListTile(
                              focusNode: _dirs.isEmpty && index == 0
                                  ? _firstEntryFocus
                                  : null,
                              autofocus:
                                  _remoteForm(context) &&
                                  _dirs.isEmpty &&
                                  index == 0,
                              value: _selected.contains(file.path),
                              title: Text(p.basename(file.path)),
                              secondary: Icon(
                                widget.extension == 'py'
                                    ? Icons.terminal_rounded
                                    : Icons.javascript_rounded,
                              ),
                              onChanged: (checked) => setState(() {
                                if (checked ?? false) {
                                  _selected.add(file.path);
                                } else {
                                  _selected.remove(file.path);
                                }
                              }),
                            ),
                        ],
                      ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr('系统选择器')),
          ),
          TextButton(
            focusNode: _cancelFocus,
            onPressed: () => Navigator.pop(context, <File>[]),
            child: Text(tr('取消')),
          ),
          FilledButton(
            onPressed: _selected.isEmpty
                ? null
                : () => Navigator.pop(context, [
                    for (final path in _selected) File(path),
                  ]),
            child: Text(tr('添加 {0} 个', [_selected.length])),
          ),
        ],
      ),
    );
  }
}

/// 订阅选择安装：plugins/cms 条目列出可选装，限制级默认
/// 不勾选并标注，漫画/小说/音乐/直播等不支持条目置灰
/// 说明原因；非订阅站点（混合配置的 sites）不在此列、
/// 照常载入。返回勾选的订阅条目 key 集合，取消返回 null。
class _SubscriptionPickerDialog extends StatefulWidget {
  const _SubscriptionPickerDialog({required this.sites});
  final List<CatvodSite> sites;

  @override
  State<_SubscriptionPickerDialog> createState() =>
      _SubscriptionPickerDialogState();
}

class _SubscriptionPickerDialogState extends State<_SubscriptionPickerDialog> {
  final _search = TextEditingController();
  late final List<CatvodSite> _entries = [
    for (final site in widget.sites)
      if (site.subscription) site,
  ];
  late final Set<String> _selected = {
    for (final site in _entries)
      if (site.supported && !site.adult) site.key,
  };

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final query = _search.text.trim().toLowerCase();
    final visible = [
      for (final site in _entries)
        if (query.isEmpty || site.name.toLowerCase().contains(query)) site,
    ];
    final adultCount = _entries.where((site) => site.adult).length;
    final unsupportedCount = _entries.where((site) => !site.supported).length;
    return AlertDialog(
      title: Text(tr('选择要安装的订阅条目')),
      content: SizedBox(
        width: 560,
        height: 520,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              tr('共 {0} 条，已勾选 {1} 条。限制级 {2} 条默认不装，勾选才会安装；不支持的 {3} 条已置灰。', [
                _entries.length,
                _selected.length,
                adultCount,
                unsupportedCount,
              ]),
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            FormTextField(
              controller: _search,
              // 手机打开订阅选择不自动弹键盘遮列表；TV/pad
              // 落搜索框可直接方向键/字母输入。
              autofocus: _remoteForm(context),
              decoration: InputDecoration(
                hintText: tr('搜索名称'),
                prefixIcon: const Icon(Icons.search_rounded),
                isDense: true,
              ),
              onChanged: (_) => setState(() {}),
            ),
            Row(
              children: [
                TextButton(
                  onPressed: () => setState(() {
                    _selected.addAll([
                      for (final site in visible)
                        if (site.supported && !site.adult) site.key,
                    ]);
                  }),
                  child: Text(tr('全选非限制级')),
                ),
                TextButton(
                  onPressed: () => setState(_selected.clear),
                  child: Text(tr('全不选')),
                ),
              ],
            ),
            Expanded(
              child: ListView.builder(
                itemCount: visible.length,
                itemBuilder: (context, index) {
                  final site = visible[index];
                  final typeLabel = switch (site.idjType) {
                    'video' => tr('视频'),
                    'shortdrama' => tr('短剧'),
                    'comic' => tr('漫画'),
                    'novel' => tr('小说'),
                    'music' => tr('音乐'),
                    'live' => tr('直播'),
                    _ => site.type == 4 ? tr('采集站') : '',
                  };
                  return CheckboxListTile(
                    dense: true,
                    value: _selected.contains(site.key),
                    onChanged: site.supported
                        ? (checked) => setState(() {
                            if (checked ?? false) {
                              _selected.add(site.key);
                            } else {
                              _selected.remove(site.key);
                            }
                          })
                        : null,
                    title: Text(
                      site.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      [
                        if (typeLabel.isNotEmpty) typeLabel,
                        if (site.version.isNotEmpty) site.version,
                        if (site.adult) tr('限制级'),
                        if (!site.supported) site.reason,
                      ].join(' · '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: site.adult
                          ? TextStyle(color: theme.colorScheme.error)
                          : null,
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('取消')),
        ),
        FilledButton(
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.pop(context, _selected),
          child: Text(tr('安装勾选的 {0} 条', [_selected.length])),
        ),
      ],
    );
  }
}
