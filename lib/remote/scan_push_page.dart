import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app_language.dart';
import '../local_store.dart';
import '../sync/full_sync.dart' show collectFullSync;
import '../sync/record_merge.dart';
import '../ui/app_scope.dart';
import '../ui/settings/settings_rows.dart';
import '../ui/widgets/focus_ring.dart';
import '../ui/widgets/form_text_field.dart';
import '../ui/widgets/group_card.dart';
import '../ui/widgets/page_header.dart';
import '../ui/widgets/tv_focus_sections.dart';
import 'push_client.dart';
import 'remote_protocol.dart';
import 'remote_server.dart';

/// 扫码推送页（305，取代旧手机遥控页）。
///
/// TV/PC：显示一次性二维码等待手机推送（配置地址、播放
/// 记录/收藏/设置、py/js 脚本），BACK 返回还焦入口。
/// 手机：扫 TV/PC 二维码直达推送（也可手动粘贴推送地址
/// 兜底），覆盖接收端数据前明示确认；无配对、无遥控
/// 面板、无推剧播放，旧配对令牌已作废需重新扫码。
class ScanPushPage extends StatefulWidget {
  const ScanPushPage({super.key, required this.store, this.configPush = false});

  final LocalStore store;

  /// 从影视配置「扫码推送」进入：本机就是接收端（TV/电脑版），
  /// 进页自动开启接收并把推送二维码放最前，不用先找开关。
  final bool configPush;

  @override
  State<ScanPushPage> createState() => _ScanPushPageState();
}

class _ScanPushPageState extends State<ScanPushPage> {
  Timer? _qrTicker;
  var _configUrlIndex = 0;
  ScanPushTarget? _target;
  var _busy = false;
  String? _result;
  String? _error;
  final _pushUrl = TextEditingController();
  final _manualUrl = TextEditingController();

  /// 接收开关焦点节点：非管理员/锁定空态切回管理员/解锁
  /// 后还焦用。autofocus 只在开关首挂时生效，空态说明
  /// 文字被拆后焦点掉回 scope，必须显式还焦。
  final _receiverSwitchFocus = FocusNode(debugLabel: 'scan-push-receiver');

  /// TV 显式段表节点（305 F2）：接收开关/无权限说明/地址
  /// 胶囊/刷新二维码/发送端字段与钮逐行登记，左键行内走、
  /// 左边缘停住，不再几何最近邻斜跳到下一卡。
  final _receiverEmptyFocus = FocusNode(debugLabel: 'scan-push-empty');
  final _refreshQrFocus = FocusNode(debugLabel: 'scan-push-refresh-qr');
  final _chipNodes = <int, FocusNode>{};
  final _manualUrlFocus = FocusNode(debugLabel: 'scan-push-manual-url');
  final _connectFocus = FocusNode(debugLabel: 'scan-push-connect');
  final _syncFocus = FocusNode(debugLabel: 'scan-push-sync');
  final _onlyConfigFocus = FocusNode(debugLabel: 'scan-push-only-config');
  final _onlyRecordsFocus = FocusNode(debugLabel: 'scan-push-only-records');
  final _pushUrlFocus = FocusNode(debugLabel: 'scan-push-push-url');
  final _pushConfigFocus = FocusNode(debugLabel: 'scan-push-push-config');
  final _disconnectFocus = FocusNode(debugLabel: 'scan-push-disconnect');

  FocusNode _chipNode(int index) => _chipNodes.putIfAbsent(
    index,
    () => FocusNode(debugLabel: 'scan-push-chip-$index'),
  );

  /// 上一帧接收卡的 canManage：跃迁时焦点接管判据。
  bool? _canManage;

  /// canManage 接管重试定时器：落焦成功/离页即取消，
  /// 不留悬挂定时器。
  final _canManageTimers = <Timer>[];

  bool get _television =>
      AppScope.formFactorOf(context) == FormFactor.television;

  bool get _window => AppScope.formFactorOf(context) == FormFactor.window;

  /// 接收管理资格三端一致（305 P1-2）：非管理员/锁定
  /// 一律不显示二维码、开关禁用。此前 PC/手机恒可管理，
  /// 二维码摆出来扫了也推不进（服务端验管理员），是死入口。
  bool get _canManageNow => widget.store.profile.admin && !widget.store.locked;

  /// 配置入口临时开启标记（305 P2-8）：离页恢复原开关，
  /// 不落盘；用户手动拨过开关则以手动落盘状态为准。
  var _autoSession = false;
  var _autoTelevision = false;
  var _receiverTouched = false;

  /// 相机扫码只放开 Android/iOS。Windows/Linux 无
  /// mobile_scanner 插件；macOS 有插件且已注册，但本机
  /// 没配 NSCameraUsageDescription 与相机 entitlement，
  /// 一旦真调相机 TCC 会直接杀进程——所以 macOS 也不
  /// 放开，与 PC 一样走手动地址推送 + 拖放/导入等价
  /// 路径，不摆点了没反应（或点了被杀）的假扫码钮。
  /// 日后要放开 macOS 扫码，必须先补 Info.plist 相机
  /// 用途说明 + entitlement 再改这里。
  bool get _canScan => Platform.isAndroid || Platform.isIOS;

  void _onStoreChanged() {
    if (!mounted) return;
    if (_canManageNow != _canManage) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    widget.store.addListener(_onStoreChanged);
    // 二维码过期文案每秒刷新，进页已过期自动换新码，
    // 不让用户对着死码扫。
    _qrTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (RemoteReceiver.instance.running &&
          RemoteReceiver.instance.configTokenExpired) {
        RemoteReceiver.instance.refreshConfigToken();
      }
      if (!mounted) return;
      if (widget.configPush &&
          (_television || _window) &&
          _canManageNow &&
          !RemoteReceiver.instance.running) {
        // TV/电脑配置入口点「扫码推送」即明确要接收：临时
        // 开启、二维码直接出现，离页恢复原开关不落盘
        // （305 P2-8）。手机配置入口不自动开，手机不被
        // 变成接收端，接收开关手动开才开。
        _autoSession = true;
        _autoTelevision = _television;
        unawaited(
          RemoteReceiver.instance.enableForSession(
            widget.store,
            television: _television,
          ),
        );
      }
    });
  }

  @override
  void didUpdateWidget(covariant ScanPushPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store) {
      oldWidget.store.removeListener(_onStoreChanged);
      widget.store.addListener(_onStoreChanged);
    }
  }

  @override
  void dispose() {
    if (_autoSession && !_receiverTouched) {
      unawaited(
        RemoteReceiver.instance.endSession(
          widget.store,
          television: _autoTelevision,
        ),
      );
    }
    widget.store.removeListener(_onStoreChanged);
    for (final timer in _canManageTimers) {
      timer.cancel();
    }
    _receiverSwitchFocus.dispose();
    _receiverEmptyFocus.dispose();
    _refreshQrFocus.dispose();
    for (final node in _chipNodes.values) {
      node.dispose();
    }
    _manualUrlFocus.dispose();
    _connectFocus.dispose();
    _syncFocus.dispose();
    _onlyConfigFocus.dispose();
    _onlyRecordsFocus.dispose();
    _pushUrlFocus.dispose();
    _pushConfigFocus.dispose();
    _disconnectFocus.dispose();
    _qrTicker?.cancel();
    _pushUrl.dispose();
    _manualUrl.dispose();
    super.dispose();
  }

  // ---------- 发送端（手机扫码 / PC 手动地址） ----------

  Future<void> _scan() async {
    final raw = await Navigator.of(
      context,
    ).push<String>(MaterialPageRoute(builder: (_) => const _ScannerPage()));
    if (!mounted || raw == null) return;
    if (raw == _ScannerPage.manualSentinel) {
      setState(() => _error = tr('在下方粘贴接收设备二维码下的推送地址，同样可以推送'));
      return;
    }
    await _connect(raw);
  }

  Future<void> _connect(String raw) async {
    final target = parseScanPushUrl(raw);
    if (target == null) {
      setState(() => _error = tr('这不是糖果扫码推送二维码，请扫接收设备「扫码推送」页上的二维码'));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _result = null;
    });
    final client = ScanPushClient(target);
    try {
      await client.verify();
      if (mounted) {
        setState(() => _target = target);
        _landSenderLater(_syncFocus);
      }
    } catch (failure) {
      if (mounted) {
        setState(() => _error = tr('连不上接收设备：{0}。确认同一 Wi-Fi 后重新扫码', [failure]));
      }
    } finally {
      client.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 手机当前接口能否推给接收端：本地文件接口只在本机
  /// 有效，推过去接收端也读不到。
  String get _pushableVodAddress {
    final address = widget.store.vodConfigAddress;
    return isValidConfigPushUrl(address) ? address : '';
  }

  Future<bool> _confirm(String title, String content, String action) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(content),
        actions: [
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
              child: Text(action),
            ),
          ),
        ],
      ),
    );
    return confirmed == true && mounted;
  }

  /// 同步方式确认：默认合并，整包覆盖显式选。取消 null。
  Future<RecordImportMode?> _confirmSyncMode(
    String title,
    String content,
  ) async {
    final mode = await showDialog<RecordImportMode>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(content),
        actions: [
          FocusRing(
            radius: 20,
            child: FilledButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () =>
                  Navigator.pop(context, RecordImportMode.overwrite),
              child: Text(tr('整包覆盖')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () => Navigator.pop(context, RecordImportMode.merge),
              child: Text(tr('合并同步')),
            ),
          ),
        ],
      ),
    );
    return mounted ? mode : null;
  }

  /// 执行一次推送：成功令牌作废、清目标提示重新扫码；
  /// 失败保留目标可改了重试（令牌过期前有效）。
  Future<void> _runPush(Future<String> Function(ScanPushClient) work) async {
    final target = _target;
    if (target == null || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _result = null;
    });
    final client = ScanPushClient(target);
    try {
      final message = await work(client);
      if (mounted) {
        setState(() {
          _target = null;
          _result = tr('{0}。二维码已失效，下次推送重新扫码', [message]);
        });
        _landSenderLater(_manualUrlFocus);
      }
    } on ScriptExistsOnReceiver {
      rethrow;
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      client.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pushConfigUrl(String url) async {
    if (!isValidConfigPushUrl(url)) {
      setState(() => _error = tr('接口地址不对，填 http 或 https 开头的 json 接口地址'));
      return;
    }
    final ok = await _confirm(
      tr('推送接口到接收设备？'),
      tr('接收设备将载入这个接口，换接口后旧接口站点消失。'),
      tr('推送'),
    );
    if (!ok) return;
    await _runPush((client) => client.pushConfig(url.trim()));
  }

  Future<void> _sync({required bool vod, required bool backup}) async {
    final address = _pushableVodAddress;
    final mode = await _confirmSyncMode(
      tr('同步到接收设备？'),
      [
        if (backup)
          tr(
            '「合并同步」（默认）：本机管理员的观看记录与收藏按剧合并到接收设备'
            '（同剧取较新记录、收藏取并集、已删的不带回），接收设备的用户、设置和其他记录保留；'
            'mihomo订阅与Python/JS脚本镜像推过去一模一样，接收设备独有的脚本会被删除。'
            '「整包覆盖」：接收设备上的用户、播放记录、收藏与设置将被本机的覆盖'
            '（接收设备显示形态保留）；若本机设了管理员密码，接收端恢复后用那个密码登录。',
          ),
        if (vod && address.isNotEmpty)
          tr('接口：合并时接收设备已有不同接口会保留它自己的、为空才载入本机的；整包覆盖按本机的载入，旧接口站点消失。'),
        if (vod && address.isEmpty) tr('本机当前没有可推送的接口地址，本次只同步记录。'),
      ].join(),
    );
    if (mode == null) return;
    await _runPush((client) async {
      // 备份带模块清单：接收端缺的模块之后能在设置「数据中心」
      // 里补装，不带清单站源开关指向不存在的站。
      var modules = const <String>[];
      if (backup) {
        try {
          modules = [
            for (final module in await AppScope.of(
              context,
            ).repository.modules())
              module.id,
          ];
        } catch (_) {}
      }
      return client.syncToReceiver(
        vodConfig: vod && address.isNotEmpty ? address : null,
        backup: backup
            ? await widget.store.exportBackup(modules: modules)
            : null,
        mode: mode,
        // 312完全同步: mihomo订阅+py/js脚本镜像推过去一模一样。
        fullSync: backup
            ? await collectFullSync(
                widget.store,
                AppScope.of(context).repository,
              )
            : null,
      );
    });
  }

  Future<void> _pushScript() async {
    final List<PlatformFile> picked;
    try {
      picked = await FilePicker.pickFiles(
        dialogTitle: tr('选择要推送的 Python/JS 爬虫文件'),
      );
    } catch (failure) {
      if (mounted) setState(() => _error = tr('选择文件失败：{0}', [failure]));
      return;
    }
    if (picked.isEmpty || !mounted) return;
    final file = picked.first;
    if (scriptPushIsPython(file.name) == null) {
      setState(() => _error = tr('只收 .py 或 .js 爬虫文件：{0}', [file.name]));
      return;
    }
    final bytes = await file.readAsBytes();
    if (!mounted) return;
    if (bytes.isEmpty || bytes.length > scriptPushMaxBytes) {
      setState(() => _error = tr('脚本文件为空或超过 16MB，已拒绝'));
      return;
    }
    Future<void> send(bool overwrite) => _runPush(
      (client) => client.pushScript(
        name: file.name,
        bytes: bytes,
        overwrite: overwrite,
      ),
    );
    try {
      await send(false);
    } on ScriptExistsOnReceiver catch (exists) {
      if (!mounted) return;
      final ok = await _confirm(
        tr('覆盖已有脚本？'),
        tr('接收设备已有同名脚本 {0}（含旧位置同名副本），继续会覆盖主目录文件，旧副本仍被遮蔽；删除时将一并删除全部副本。', [
          exists.name,
        ]),
        tr('覆盖推送'),
      );
      if (ok) await send(true);
    }
  }

  /// 发送端形态切换后 TV 落焦：连接钮/推送钮被拆焦点悬空，
  /// 落新形态首项；焦点已在真实节点不抢。手机/PC 鼠标
  /// 口径不动。
  void _landSenderLater(FocusNode node) {
    if (!_television) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || pageRouteCovered(context)) return;
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null && primary is! FocusScopeNode) return;
      if (focusNodeAttached(node) && node.canRequestFocus) {
        revealFocus(node);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// canManage 跃迁后焦点接管（305 F2）：变可管理落接收
  /// 开关，变不可管理落无权限说明（TV）/发送端首项
  /// （PC）；解锁弹窗关闭竞态下限时重试，焦点已在真实
  /// 节点（用户已移走/弹窗内）不抢。此前只认 TV
  /// false→true 一次，true→false 开关禁用焦点掉 scope。
  void _landAfterCanManageChange(bool canManage, {required bool takeOver}) {
    const delays = [
      Duration.zero,
      Duration(milliseconds: 250),
      Duration(milliseconds: 700),
    ];
    for (final timer in _canManageTimers) {
      timer.cancel();
    }
    _canManageTimers.clear();
    for (final (attempt, delay) in delays.indexed) {
      _canManageTimers.add(
        Timer(delay, () {
          if (!mounted || pageRouteCovered(context)) return;
          final primary = FocusManager.instance.primaryFocus;
          // 跃迁前焦点在接收卡：开关禁用后框架焦点历史会回落
          // 到上一个真实节点（发送端连接钮等），那不是用户
          // 移焦，必须接管；跃迁前焦点在发送端则只在悬空时
          // 接管，不抢用户正在用的字段。
          if (!takeOver && primary != null && primary is! FocusScopeNode) {
            return;
          }
          final targets = canManage
              ? [_receiverSwitchFocus]
              : [
                  if (_television) _receiverEmptyFocus,
                  _manualUrlFocus,
                  _connectFocus,
                  _syncFocus,
                ];
          // 首选目标还没挂载（跃迁同帧空态/开关未建）时等
          // 下一轮，不先落发送端把首选的 autofocus 顶掉；
          // 最后一轮才退链。
          final first = targets.first;
          if (!focusNodeAttached(first) && attempt < delays.length - 1) {
            return;
          }
          for (final node in targets) {
            if (focusNodeAttached(node) && node.canRequestFocus) {
              revealFocus(node);
              for (final timer in _canManageTimers) {
                timer.cancel();
              }
              _canManageTimers.clear();
              return;
            }
          }
        }),
      );
    }
  }

  /// TV 段表行序与页面卡片序一致：接收卡（开关→无权限
  /// 说明/地址胶囊→刷新）→发送卡（地址+连接 / 同步→
  /// 只推两钮→接口地址+推送→断开）。禁用/未挂载节点由
  /// tvNodeTableKey 过滤，左边缘停住不斜跳。
  List<List<FocusNode?>> _tvSections() {
    final receiver = RemoteReceiver.instance;
    final canManage = _canManageNow;
    return [
      [_receiverSwitchFocus],
      if (!canManage) [_receiverEmptyFocus],
      if (canManage && receiver.running && receiver.configUrls.length > 1)
        [for (var i = 0; i < receiver.configUrls.length; i++) _chipNode(i)],
      if (canManage && receiver.running && receiver.configUrls.isNotEmpty)
        [_refreshQrFocus],
      if (_target == null)
        [_manualUrlFocus, _connectFocus]
      else ...[
        [_syncFocus],
        [_onlyConfigFocus, _onlyRecordsFocus],
        [_pushUrlFocus, _pushConfigFocus],
        [_disconnectFocus],
      ],
    ];
  }

  // ---------- 页面 ----------

  @override
  Widget build(BuildContext context) {
    // TV 形态显式段表逐格走（305 F2，接收开关首焦已有
    // autofocus）；手机/PC 不接。BACK 由路由返回，焦点
    // 还给入口（壳层还焦口径）。
    final television = _television;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => television
          ? tvNodeTablePageKey(
              context,
              event,
              _tvSections(),
              leftEdgeIgnored: true,
            )
          : KeyEventResult.ignored,
      child: _page(context),
    );
  }

  Widget _page(BuildContext context) => Scaffold(
    body: SafeArea(
      bottom: false,
      child: PageContentCap(
        child: ListView(
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            PageHeader(title: tr('扫码推送'), showBack: true),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 16,
                children: [
                  // TV/PC 与影视配置扫码入口：本机接收卡最前；
                  // 手机以扫码推送为主，接收卡在后。
                  if (_television || widget.configPush || _window) ...[
                    _receiverCard(context),
                    if (_window) _pcImportCard(context),
                    // TV 发送半边（305 P2-4）：遥控键盘手填
                    // 手机/电脑推送地址推配置与记录，闭环
                    // 不再只有接收。
                    _senderCard(context),
                  ] else ...[
                    _senderCard(context),
                    _receiverCard(context),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );

  /// 本机接收状态：TV/PC 是主卡片，手机上是附带开关
  /// （另一台手机扫码推到本机时开）。
  Widget _receiverCard(BuildContext context) {
    final receiver = RemoteReceiver.instance;
    final colors = Theme.of(context).colorScheme;
    // 非管理员/锁定（三端一致）：二维码是能改本机配置
    // 的凭证，不能展示给当前用户看；接收开关禁用并空态
    // 说明，切回管理员未锁定才能管理（305 P1-2）。
    final canManage = _canManageNow;
    if ((_television || _window) &&
        _canManage != null &&
        canManage != _canManage) {
      final primary = FocusManager.instance.primaryFocus;
      final takeOver =
          primary == null ||
          primary is FocusScopeNode ||
          primary == _receiverSwitchFocus ||
          primary == _receiverEmptyFocus ||
          primary == _refreshQrFocus ||
          _chipNodes.values.contains(primary);
      _landAfterCanManageChange(canManage, takeOver: takeOver);
    }
    _canManage = canManage;
    return ListenableBuilder(
      listenable: receiver,
      builder: (context, _) {
        final configUrls = receiver.configUrls;
        final configIndex = configUrls.isEmpty
            ? 0
            : _configUrlIndex.clamp(0, configUrls.length - 1);
        return GroupCard(
          padding: const EdgeInsets.all(16),
          children: [
            Row(
              spacing: 12,
              children: [
                Icon(Icons.qr_code_2_rounded, color: colors.primary),
                Expanded(
                  child: Text(
                    _television || _window ? tr('等待手机扫码推送') : tr('本机接收推送'),
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                FocusRing(
                  radius: 999,
                  child: Switch(
                    focusNode: _receiverSwitchFocus,
                    // TV 进页焦点先落接收开关，遥控上下可达刷新。
                    autofocus: _television && canManage,
                    value: receiver.running,
                    onChanged: canManage
                        ? (enabled) {
                            _receiverTouched = true;
                            unawaited(
                              receiver.setEnabled(
                                widget.store,
                                enabled: enabled,
                                television: _television,
                              ),
                            );
                          }
                        : null,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (_autoSession && !_receiverTouched && receiver.sessionEnabled)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  tr('本次从影视配置进入已临时开启接收，离开本页自动恢复原开关状态；手动拨开关则按开关状态保持。'),
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            if (!canManage)
              if (_television)
                // TV 无权限空态落点：开关禁用时焦点停说明
                // 文字，不掉 scope 让六键全死。
                FocusRing(
                  radius: 12,
                  scale: 1,
                  child: Focus(
                    focusNode: _receiverEmptyFocus,
                    autofocus: true,
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Text(
                        widget.store.locked
                            ? tr('本机已锁定，二维码不显示；解锁管理员后可管理扫码推送。')
                            : tr('当前用户不是管理员，二维码不显示；切到管理员后可管理扫码推送。'),
                        style: TextStyle(
                          fontSize: 13,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                )
              else
                Text(
                  widget.store.locked
                      ? tr('本机已锁定，二维码不显示；解锁管理员后可管理扫码推送。')
                      : tr('当前用户不是管理员，二维码不显示；切到管理员后可管理扫码推送。'),
                  style: TextStyle(
                    fontSize: 13,
                    color: colors.onSurfaceVariant,
                  ),
                )
            else if (receiver.running) ...[
              if (configUrls.isNotEmpty) ...[
                Text(
                  tr(
                    '手机连同一 Wi-Fi，用糖果「设置 › 数据中心 › 扫码推送」扫码，可推接口配置、播放记录/收藏/设置与 py/js 脚本文件',
                  ),
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 10),
                Center(
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: QrImageView(
                      data: configUrls[configIndex],
                      version: QrVersions.auto,
                      size: 220,
                      backgroundColor: Colors.white,
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  configUrls[configIndex],
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.onSurfaceVariant,
                  ),
                ),
                // 多网卡多地址：第一个排错网段时手机扫了也连
                // 不上，给可切换的备用地址（点选换二维码）。
                if (configUrls.length > 1) ...[
                  const SizedBox(height: 8),
                  Text(
                    tr('扫不开就换一个地址再扫：'),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (var i = 0; i < configUrls.length; i++)
                        FocusRing(
                          radius: 999,
                          child: ChoiceChip(
                            focusNode: _chipNode(i),
                            label: Text(
                              Uri.parse(configUrls[i]).authority,
                              style: const TextStyle(fontSize: 12),
                            ),
                            selected: i == configIndex,
                            onSelected: (_) =>
                                setState(() => _configUrlIndex = i),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    tr('备用地址：{0}', [
                      [
                        for (var i = 0; i < configUrls.length; i++)
                          if (i != configIndex) configUrls[i],
                      ].join(' / '),
                    ]),
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                Text(
                  receiver.configTokenExpired
                      ? tr('二维码已过期，点刷新二维码重新生成')
                      : tr('二维码 5 分钟内有效，成功推送后立即失效；旧配对已作废，每次推送重新扫码'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: receiver.configTokenExpired
                        ? colors.error
                        : colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                Center(
                  child: FocusRing(
                    radius: 20,
                    child: OutlinedButton.icon(
                      focusNode: _refreshQrFocus,
                      onPressed: receiver.refreshConfigToken,
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: Text(tr('刷新二维码')),
                    ),
                  ),
                ),
                if (receiver.configStatus.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    receiver.configStatus,
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 13, color: colors.primary),
                  ),
                ],
              ] else
                Text(
                  tr('没有局域网地址，无法生成二维码。确认已连 Wi-Fi/网线后重开接收。'),
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: colors.error),
                ),
            ] else
              Text(
                _television
                    // 接收开关与旧手机遥控共用同一偏好键：
                    // 以前在电视关过遥控，升级后扫码推送也
                    // 沿用关闭，必须当场说明，不然用户只看到
                    // 没二维码、不知要重开（305 自查 F3）。
                    ? tr('接收已关闭，手机扫码将连不上本机。若以前关过手机遥控，升级后扫码推送也沿用关闭，打开上方开关即可。')
                    : tr('开启后，另一台手机可以扫码把配置、记录设置与脚本推到本机。'),
                style: TextStyle(fontSize: 13, color: colors.onSurfaceVariant),
              ),
          ],
        );
      },
    );
  }

  /// PC 等价导入路径说明：不用扫码也能导入脚本与恢复
  /// 记录，入口都在现有页面，不摆假按钮。
  Widget _pcImportCard(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return GroupCard(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          tr('电脑导入（不用扫码）'),
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 6),
        Text(
          tr(
            '把 .json 配置、.py/.js 爬虫或 .zip 模块包拖进窗口即可导入；也可以在影视配置页粘贴接口地址载入、点「添加 Python/JS 爬虫」选文件；播放记录与设置在设置「数据中心」里导出/恢复。下方可手动填接收设备推送地址，把本机的配置、记录设置与脚本推到接收设备。',
          ),
          style: TextStyle(fontSize: 13, color: colors.onSurfaceVariant),
        ),
      ],
    );
  }

  /// 发送端：扫码（手机）/手动地址（PC 与 TV 遥控键盘，
  /// 305 P2-4）→ 推送项。TV 无文件选择，脚本推送只在
  /// 手机/PC 显示，TV 推配置与记录设置并明示。
  Widget _senderCard(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final target = _target;
    final admin = widget.store.profile.admin && !widget.store.locked;
    final hasVod = _pushableVodAddress.isNotEmpty;
    return GroupCard(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          _television ? tr('推送到手机/电脑') : tr('推送到电视/电脑'),
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 4),
        Text(
          target == null
              ? _television
                    ? tr(
                        '在手机/电脑打开「扫码推送」开启接收，把它二维码下的推送地址用遥控键盘填到下方连接，可推接口配置与记录设置；脚本文件请用手机/电脑推送。旧配对已作废，每次推送重新连接。',
                      )
                    : tr('在接收设备打开「扫码推送」，扫屏幕二维码后选择要推送的内容。旧配对已作废，每次推送重新扫码。')
              : tr('已连上接收设备 {0}，选择要推送的内容；推送成功后二维码失效。', [target.address]),
          style: TextStyle(fontSize: 13, color: colors.onSurfaceVariant),
        ),
        if (_error != null) ...[
          const SizedBox(height: 8),
          Text(_error!, style: TextStyle(color: colors.error, fontSize: 13)),
        ],
        if (_result != null) ...[
          const SizedBox(height: 8),
          Text(_result!, style: TextStyle(color: colors.primary, fontSize: 13)),
        ],
        const SizedBox(height: 12),
        if (target == null) ...[
          if (_canScan && !_television)
            BusyButton(
              busy: _busy,
              onPressed: () => unawaited(_scan()),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 8,
                children: [
                  const Icon(Icons.qr_code_scanner_rounded),
                  Text(tr('扫一扫')),
                ],
              ),
            ),
          if (_canScan && !_television) const SizedBox(height: 12),
          Row(
            spacing: 8,
            children: [
              Expanded(
                child: FormTextField(
                  focusNode: _manualUrlFocus,
                  controller: _manualUrl,
                  url: true,
                  ascii: true,
                  autoScheme: false,
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: _television
                        ? tr('填接收设备推送地址（二维码下方那串）')
                        : tr('或粘贴推送地址（二维码下方那串）'),
                    hintText: 'http://192.168.1.8:48768/config?t=…',
                  ),
                ),
              ),
              BusyButton(
                focusNode: _connectFocus,
                busy: _busy,
                outlined: true,
                onPressed: () => unawaited(_connect(_manualUrl.text)),
                child: Text(tr('连接')),
              ),
            ],
          ),
        ] else ...[
          BusyButton(
            focusNode: _syncFocus,
            busy: _busy,
            enabled: admin,
            onPressed: () => unawaited(_sync(vod: true, backup: true)),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 8,
              children: [
                if (_busy)
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  const Icon(Icons.sync_rounded),
                Text(_busy ? tr('推送中，接收设备载入可能要一会…') : tr('一键同步接口、记录与设置')),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Row(
            spacing: 8,
            children: [
              Expanded(
                child: BusyButton(
                  focusNode: _onlyConfigFocus,
                  outlined: true,
                  busy: _busy,
                  enabled: hasVod,
                  onPressed: () =>
                      unawaited(_pushConfigUrl(_pushableVodAddress)),
                  child: Text(tr('只推我的接口')),
                ),
              ),
              Expanded(
                child: BusyButton(
                  focusNode: _onlyRecordsFocus,
                  outlined: true,
                  busy: _busy,
                  enabled: admin,
                  onPressed: () => unawaited(_sync(vod: false, backup: true)),
                  child: Text(tr('只同步记录设置')),
                ),
              ),
            ],
          ),
          if (!admin) ...[
            const SizedBox(height: 6),
            Text(
              _television
                  ? tr('当前用户不是管理员，不能同步记录与设置；可只推接口，或切到管理员再一键同步。')
                  : tr('当前用户不是管理员，不能同步记录与设置；可只推接口/脚本，或切到管理员再一键同步。'),
              style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            ),
          ],
          const SizedBox(height: 8),
          Row(
            spacing: 8,
            children: [
              Expanded(
                child: FormTextField(
                  focusNode: _pushUrlFocus,
                  controller: _pushUrl,
                  url: true,
                  ascii: true,
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: tr('或粘贴接口地址推送'),
                    hintText: 'https://…/config.json',
                  ),
                ),
              ),
              BusyButton(
                focusNode: _pushConfigFocus,
                busy: _busy,
                outlined: true,
                onPressed: () => unawaited(_pushConfigUrl(_pushUrl.text)),
                child: Text(tr('推送')),
              ),
            ],
          ),
          if (!_television) ...[
            const SizedBox(height: 8),
            BusyButton(
              outlined: true,
              busy: _busy,
              onPressed: () => unawaited(_pushScript()),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 8,
                children: [
                  const Icon(Icons.upload_file_rounded),
                  Text(tr('推送脚本文件（.py/.js）')),
                ],
              ),
            ),
            const SizedBox(height: 4),
            Text(
              tr(
                '脚本保存到接收设备 Candy/py 或 Candy/js 并刷新本地资源；当前接口不是本地资源时不自动换接口，在接收设备影视配置页点「本地资源」载入。',
              ),
              style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            ),
          ],
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              focusNode: _disconnectFocus,
              // busy 时真禁用（305 P3）：此前 noop 看着可点。
              onPressed: _busy
                  ? null
                  : () {
                      setState(() => _target = null);
                      _landSenderLater(_manualUrlFocus);
                    },
              child: Text(_television ? tr('断开，重新连接') : tr('断开，重新扫码')),
            ),
          ),
        ],
      ],
    );
  }
}

/// 相机扫码页：只认糖果扫码推送二维码；权限被拒/无相机
/// 明示并给手动粘贴地址兜底，不困死在取景框。
class _ScannerPage extends StatefulWidget {
  const _ScannerPage();

  static const manualSentinel = '\x00manual';

  @override
  State<_ScannerPage> createState() => _ScannerPageState();
}

class _ScannerPageState extends State<_ScannerPage> {
  final _controller = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
  );
  var _handled = false;
  String? _hint;
  DateTime? _hintAt;

  @override
  void dispose() {
    unawaited(_controller.dispose());
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_handled) return;
    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue;
      if (raw == null || raw.isEmpty) continue;
      if (parseScanPushUrl(raw) != null) {
        _handled = true;
        Navigator.pop(context, raw);
        return;
      }
      final now = DateTime.now();
      if (_hintAt == null ||
          now.difference(_hintAt!) > const Duration(seconds: 2)) {
        _hintAt = now;
        setState(() => _hint = tr('这不是糖果扫码推送二维码，请扫接收设备「扫码推送」页上的二维码'));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(tr('扫码推送'))),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
            errorBuilder: (context, error) {
              final denied =
                  error.errorCode == MobileScannerErrorCode.permissionDenied;
              return ColoredBox(
                color: Colors.black,
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 16,
                      children: [
                        Text(
                          denied
                              ? tr(
                                  '相机权限被拒绝，无法扫码。可在系统设置里允许糖果使用相机后重试，或改用手动粘贴推送地址。',
                                )
                              : tr('相机不可用，无法扫码。可改用手动粘贴推送地址。'),
                          textAlign: TextAlign.center,
                          style: const TextStyle(color: Colors.white),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.pop(
                            context,
                            _ScannerPage.manualSentinel,
                          ),
                          child: Text(tr('手动粘贴推送地址')),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
          Positioned(
            left: 24,
            right: 24,
            bottom: 40,
            child: Column(
              spacing: 12,
              children: [
                Text(
                  _hint ?? tr('对准接收设备屏幕上的二维码'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    shadows: [Shadow(blurRadius: 8)],
                  ),
                ),
                OutlinedButton(
                  onPressed: () =>
                      Navigator.pop(context, _ScannerPage.manualSentinel),
                  child: Text(tr('手动粘贴推送地址')),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
