import 'package:flutter/material.dart';

import '../../app_flavor.dart';
import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../mihomo.dart';
import '../../resource_settings.dart';
import '../../resource_settings_editor.dart';
import '../../sync/full_sync.dart' show stampFullSyncMihomo;
import '../app_scope.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';
import '../widgets/paste_suffix_button.dart';
import '../widgets/scan_input_dialog.dart';
import '../../remote/remote_protocol.dart' show isValidConfigPushUrl;
import 'settings_rows.dart';

/// 代理内核 mihomo 设置页（网络与代理分组内）。
/// 下载内核、订阅、本地配置、开启/停止、选节点、测速、
/// 状态日志、自启；指定走内核的站源与站源单独代理共用
/// 一份设置（mode=mihomo），全局连接方式也可直接选内核。
class MihomoSettingsView extends StatefulWidget {
  const MihomoSettingsView({
    super.key,
    required this.store,
    required this.editor,
  });
  final LocalStore store;
  final ResourceSettingsEditor editor;

  @override
  State<MihomoSettingsView> createState() => _MihomoSettingsViewState();
}

class _MihomoSettingsViewState extends State<MihomoSettingsView> {
  MihomoStatus? _status;
  List<MihomoGroup> _groups = const [];
  String? _busy;
  String? _error;
  // 删除内核后删除行消失，焦点落下载/更新内核行不掉
  // scope（296 P1 删项还焦）。
  final _kernelFocus = FocusNode(debugLabel: 'mihomo-kernel');

  AppRepository get _repository => AppScope.of(context).repository;
  bool get _admin => widget.store.profile.admin;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refresh());
  }

  @override
  void dispose() {
    _kernelFocus.dispose();
    super.dispose();
  }

  /// 异步加载期无可聚焦项，加载完焦点常掉在 scope 上
  /// 整页按键失效：遥控形态焦点悬空时补落开启/停止代理
  /// 开关（当前状态项，不落状态卡的刷新图标钮），无开关
  /// 时才落首项；已有真实焦点（用户已操作）不抢。
  void _focusWhenLoaded() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final scope = AppScope.of(context);
      if (!scope.television &&
          AppScope.formFactorOf(context) != FormFactor.pad) {
        return;
      }
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null && primary is! FocusScopeNode) return;
      for (final title in [tr('开启代理'), tr('停止代理'), tr('一键开启代理')]) {
        FocusNode? found;
        void walk(Element element) {
          if (found != null) return;
          final widget = element.widget;
          if (widget is Text && widget.data == title) {
            final node = Focus.of(element);
            if (node.canRequestFocus && node is! FocusScopeNode) {
              found = node;
              return;
            }
          }
          element.visitChildElements(walk);
        }

        (context as Element).visitChildElements(walk);
        if (found != null) {
          revealFocus(found!);
          return;
        }
      }
      focusFirstInContent(context);
    });
  }

  Future<void> _refresh() async {
    try {
      final status = await _repository.mihomoStatus();
      if (!mounted) return;
      setState(() {
        _status = status;
        _error = null;
      });
      _focusWhenLoaded();
      if (status.running) await _loadGroups();
    } catch (failure) {
      if (mounted) {
        setState(() => _error = '$failure');
        _focusWhenLoaded();
      }
    }
  }

  Future<void> _loadGroups() async {
    try {
      final groups = await _repository.mihomoGroups();
      if (mounted && (groups.isNotEmpty || _groups.isEmpty)) {
        setState(() => _groups = groups);
      }
    } catch (_) {
      // 拉节点组失败保留旧列表，不清零。
      return;
    }
  }

  Future<void> _run(
    String key,
    Future<MihomoStatus> Function() action, {
    String? done,
  }) async {
    if (_busy != null) return;
    setState(() => _busy = key);
    try {
      final status = await action();
      if (!mounted) return;
      setState(() => _status = status);
      if (status.running) await _loadGroups();
      if (done != null && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(done)));
      }
    } catch (failure) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$failure')));
      }
      await _refresh();
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  String _size(int bytes) =>
      bytes <= 0 ? '' : '${(bytes / 1048576).toStringAsFixed(1)} MB';

  @override
  Widget build(BuildContext context) {
    final status = _status;
    return ListenableBuilder(
      listenable: Listenable.merge([widget.store, widget.editor]),
      // 子页容器不滚动，内容超高（节点/站源/日志）底部
      // 遥控永远够不到（282 自审 P0）：本页自带滚动，
      // 分屏子页与手机整页两种打开方式都可滚到底。
      builder: (context, _) => SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            if (_error != null)
              SettingsCard(
                children: [
                  SettingsTile(
                    title: tr('无法读取代理内核状态'),
                    subtitle: _error,
                    trailing: const Icon(Icons.refresh_rounded),
                    onTap: _refresh,
                  ),
                ],
              )
            else if (status == null)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()),
              )
            else ...[
              _statusCard(status),
              if (status.supported) _oneClickCard(status),
              if (status.supported) ...[
                _kernelCard(status),
                _configCard(status),
                if (status.running) _nodesCard(status),
                _sourcesCard(status),
                _logsCard(status),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _statusCard(MihomoStatus status) {
    final lines = <String>[
      tr('设备 {0} / {1}', [
        isTelevisionFlavor ? tr('电视') : status.platform,
        status.arch,
      ]),
      if (!status.supported)
        tr('iOS 沙盒禁止运行下载的内核，请改用手动代理')
      else if (status.kernelInstalled)
        tr('内核已安装 {0} · {1}', [
          status.kernelVersion.isEmpty ? '' : status.kernelVersion,
          _size(status.kernelSize),
        ])
      else
        tr('内核未安装'),
      if (status.supported)
        status.running ? tr('运行中 · 代理端口 {0}', [status.mixedPort]) : tr('未开启'),
      if (status.hasSubscription) tr('订阅 {0}', [status.subscriptionHost]),
      if (status.node.isNotEmpty) tr('当前节点 {0}', [status.node]),
      if (status.lastError.isNotEmpty) status.lastError,
    ];
    return SettingsCard(
      children: [
        SettingsTile(
          title: tr('代理内核 mihomo'),
          subtitle: lines.join('\n'),
          icon: Icons.hub_rounded,
          trailing: IconButton(
            icon: const Icon(Icons.refresh_rounded),
            // busy 拦动作保焦，不禁用正聚焦的刷新钮。
            color: _busy == null ? null : Theme.of(context).disabledColor,
            onPressed: _busy == null ? _refresh : () {},
          ),
        ),
        if (status.supported)
          SwitchTile(
            title: status.running ? tr('停止代理') : tr('开启代理'),
            subtitle: tr('开启后，连接方式或站源代理选了「mihomo 内核」的请求走内核'),
            value: status.running,
            busy: _busy != null,
            onChanged: _admin
                ? (value) => _run(
                    'power',
                    () => _repository.mihomoAction(
                      value ? 'mihomoStart' : 'mihomoStop',
                    ),
                  )
                : null,
          ),
        if (status.supported)
          SwitchTile(
            title: tr('自启'),
            subtitle: tr('打开软件时自动开启内核（需已下载内核并有配置）'),
            value: status.autoStart,
            busy: _busy != null,
            onChanged: _admin
                ? (value) => _run('autostart', () async {
                    final status = await _repository.mihomoAction(
                      'mihomoSaveSettings',
                      input: {
                        'mihomo': {'autoStart': value},
                      },
                    );
                    await stampFullSyncMihomo(widget.store);
                    return status;
                  })
                : null,
          ),
      ],
    );
  }

  /// 傻瓜式一键开启：填好订阅后点一下，下载内核（按
  /// 手机/电视架构自动区分）、转换订阅、启动、选最快
  /// 节点、开自启全自动，不用逐项操作。
  Widget _oneClickCard(MihomoStatus status) => SettingsCard(
    children: [
      SettingsTile(
        title: tr('一键开启代理'),
        subtitle: !status.hasSubscription && !status.configReady
            ? tr('先在下面填订阅地址（各种格式自动转换），再点这里')
            : tr('自动下载本机内核、更新转换订阅、启动并选最快节点'),
        icon: Icons.rocket_launch_rounded,
        value: _busy == 'oneclick' ? tr('开启中…') : null,
        enabled: _admin,
        busy: _busy != null,
        onTap: () => _run('oneclick', () async {
          final status = await _repository.mihomoAction('mihomoOneClick');
          await stampFullSyncMihomo(widget.store);
          return status;
        }, done: tr('代理已开启，已自动选最快节点')),
      ),
    ],
  );

  Widget _kernelCard(MihomoStatus status) => SettingsCard(
    children: [
      SettingsTile(
        focusNode: _kernelFocus,
        title: status.kernelInstalled ? tr('更新内核') : tr('下载内核'),
        subtitle: tr('按本机区分下载：手机 arm64、电视盒子 armv7/arm64 各下各的内核'),
        icon: Icons.download_rounded,
        value: _busy == 'download' ? tr('下载中…') : null,
        enabled: _admin,
        busy: _busy != null,
        onTap: () => _run(
          'download',
          () => _repository.mihomoAction('mihomoDownload'),
          done: tr('内核已安装'),
        ),
      ),
      if (status.kernelInstalled)
        SettingsTile(
          title: tr('删除内核'),
          icon: Icons.delete_outline_rounded,
          enabled: _admin && !status.running,
          busy: _busy != null,
          onTap: () async {
            await _run(
              'delete',
              () => _repository.mihomoAction('mihomoDeleteKernel'),
            );
            if (mounted) refocusIfLost(_kernelFocus);
          },
        ),
    ],
  );

  Widget _configCard(MihomoStatus status) => SettingsCard(
    children: [
      SettingsTile(
        title: tr('订阅地址'),
        subtitle: tr('支持 Clash YAML、Base64/节点链接、sing-box JSON，自动转换；仅保存在本机'),
        icon: Icons.link_rounded,
        value: status.hasSubscription ? tr('已设置') : tr('未设置'),
        enabled: _admin,
        busy: _busy != null,
        onTap: _editSubscription,
      ),
      SettingsTile(
        title: tr('更新订阅'),
        subtitle: tr('更新后自动测速并选中最快最稳节点，节点列表可选'),
        icon: Icons.sync_rounded,
        value: _busy == 'subscription' ? tr('更新中…') : null,
        enabled: _admin && status.hasSubscription,
        busy: _busy != null,
        onTap: () => _run(
          'subscription',
          () => _repository.mihomoAction('mihomoUpdateSubscription'),
          done: tr('订阅已更新'),
        ),
      ),
      SettingsTile(
        title: tr('本地配置'),
        subtitle: status.configSource == 'local'
            ? tr('当前配置来自本地配置')
            : tr('粘贴 Clash/mihomo YAML 配置'),
        icon: Icons.description_outlined,
        enabled: _admin,
        busy: _busy != null,
        onTap: _editLocalConfig,
      ),
    ],
  );

  Widget _nodesCard(MihomoStatus status) => SettingsCard(
    children: [
      SettingsTile(
        title: tr('自动测速选最快'),
        subtitle: tr('全部策略组测速 3 轮，选中最快最稳节点；下方也可手动选'),
        icon: Icons.speed_rounded,
        value: _busy == 'delay' ? tr('测速中…') : null,
        enabled: _groups.isNotEmpty,
        busy: _busy != null,
        onTap: _delayTest,
      ),
      for (final group in _groups)
        ValueTile<String>(
          title: group.name,
          subtitle: group.now.isEmpty ? null : tr('当前 {0}', [group.now]),
          options: {
            // 按延迟快到慢排，未测/超时沉底，方便手动选。
            for (final node
                in [...group.options]..sort((a, b) {
                  if ((a.delay > 0) != (b.delay > 0)) {
                    return a.delay > 0 ? -1 : 1;
                  }
                  return a.delay.compareTo(b.delay);
                }))
              node.name: node.delay > 0
                  ? '${node.name} · ${node.delay} ms'
                  : node.name,
          },
          value: group.options.any((node) => node.name == group.now)
              ? group.now
              : null,
          busy: _busy != null,
          onChanged: _admin
              ? (node) => _run(
                  'select',
                  () => _repository.mihomoAction(
                    'mihomoSelect',
                    input: {'source': group.name, 'query': node},
                  ),
                )
              : null,
        ),
    ],
  );

  Future<void> _delayTest() async {
    if (_busy != null) return;
    setState(() => _busy = 'delay');
    try {
      await _repository.mihomoAction('mihomoAutoSelect');
      await _refresh();
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(tr('已选中最快最稳节点'))));
      }
    } catch (failure) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$failure')));
      }
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  /// 指定走内核的站源：与站源单独代理同一份设置，开关即
  /// 把该站源代理方式设为 mihomo / 跟随全局。
  Widget _sourcesCard(MihomoStatus status) {
    final settings = widget.editor.settings;
    final groups = <String, String>{
      for (final site in widget.store.gatedSources(includeUnavailable: true))
        site.groupId: site.groupName,
    };
    if (settings == null || groups.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            tr('指定走内核的站源（模块与接口站同口径；全局连接方式选「mihomo 内核」则全部走内核）'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
        // 站点多时一站一行要划很久：改紧凑胶囊网格，点按开关。
        SiteCapsuleCard(
          summary: tr('已指定 {0} / {1} 个站源，点胶囊开关是否走内核', [
            groups.keys
                .where(
                  (group) => settings.sourceProxies[group]?.mode == 'mihomo',
                )
                .length,
            groups.length,
          ]),
          children: [
            for (final MapEntry(key: group, value: name) in groups.entries)
              SiteCapsule(
                label: name,
                selected: settings.sourceProxies[group]?.mode == 'mihomo',
                busy: widget.editor.saving,
                onTap: _admin
                    ? () => saveSetting(
                        context,
                        () => widget.editor.save(
                          settings.withSourceProxy(
                            group,
                            settings.sourceProxies[group]?.mode == 'mihomo'
                                ? null
                                : const SourceProxy('mihomo'),
                          ),
                        ),
                      )
                    : null,
              ),
          ],
        ),
      ],
    );
  }

  Widget _logsCard(MihomoStatus status) => SettingsCard(
    children: [
      SettingsTile(
        title: tr('运行日志'),
        subtitle: status.logs.isEmpty
            ? tr('暂无日志')
            : status.logs.reversed.take(30).join('\n'),
        icon: Icons.terminal_rounded,
      ),
    ],
  );

  Future<void> _editSubscription() async {
    // 预填当前订阅地址：恒空弹窗打开直接保存会覆盖清空
    // 已有订阅；清空保存仍可用（删光文本再保存即清订阅）。
    // 读回失败不开空弹窗（同理防误清），提示后停在原地。
    String initial;
    try {
      initial = await _repository.mihomoSubscriptionUrl();
    } catch (failure) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$failure')));
      }
      return;
    }
    if (!mounted) return;
    final address = await showDialog<String>(
      context: context,
      builder: (_) => _TextDialog(
        store: widget.store,
        title: '订阅地址',
        hint: 'https://…',
        initial: initial,
        url: true,
      ),
    );
    if (address == null || !mounted) return;
    await _run('save-subscription', () async {
      final status = await _repository.mihomoAction(
        'mihomoSaveSettings',
        input: {
          'mihomo': {'subscriptionUrl': address},
        },
      );
      await stampFullSyncMihomo(widget.store);
      return status;
    }, done: tr('订阅地址已保存，点「更新订阅」拉取配置'));
  }

  Future<void> _editLocalConfig() async {
    var initial = '';
    try {
      initial = await _repository.mihomoLocalConfig();
    } catch (failure) {
      // 读回失败不开空弹窗：打开直接保存会覆盖清空本地配置。
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$failure')));
      }
      return;
    }
    if (!mounted) return;
    final text = await showDialog<String>(
      context: context,
      builder: (_) => _TextDialog(
        title: '本地配置',
        hint: 'proxies:\n  - name: …',
        initial: initial,
        multiline: true,
      ),
    );
    if (text == null || !mounted) return;
    await _run('save-local', () async {
      final status = await _repository.mihomoAction(
        'mihomoSaveLocalConfig',
        input: {'message': text},
      );
      await stampFullSyncMihomo(widget.store);
      return status;
    }, done: tr('本地配置已保存'));
  }
}

class _TextDialog extends StatefulWidget {
  const _TextDialog({
    this.store,
    required this.title,
    required this.hint,
    this.initial = '',
    this.url = false,
    this.multiline = false,
  });
  final LocalStore? store;
  final String title, hint, initial;
  final bool url, multiline;

  @override
  State<_TextDialog> createState() => _TextDialogState();
}

class _TextDialogState extends State<_TextDialog> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    // 清空也保存（清订阅地址/本地配置），取消返回 null
    // （296 P2 清空输入无法保存清除）。
    Navigator.pop(context, _controller.text.trim());
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr(widget.title)),
    content: SizedBox(
      width: 520,
      child: FormTextField(
        controller: _controller,
        autofocus: true,
        url: widget.url,
        multiline: widget.multiline,
        // 309 TV 订阅地址手动输入+扫码钮；
        // 本地配置多行文本不扫码。
        scanStore: widget.url ? widget.store : null,
        scanTitle: tr('发送订阅地址到糖果'),
        scanHint: tr('粘贴订阅地址，点发送后填入电视并保存。'),
        scanPlaceholder: 'https://…',
        scanValidate: isValidConfigPushUrl,
        scanInvalidMessage: tr('地址不对，填 http 或 https 开头的地址'),
        onSubmitted: widget.multiline ? null : (_) => _submit(),
        decoration: InputDecoration(
          hintText: widget.hint,
          // 本地 YAML 长文本 PC/手机可见粘贴钮（310）；订阅
          // 地址 url 字段 FormTextField 已自动加，不重复。
          suffixIcon: widget.multiline && !AppScope.of(context).television
              ? PasteSuffixButton(controller: _controller, multiline: true)
              : null,
        ),
      ),
    ),
    actions: [
      if (widget.url && widget.store != null && AppScope.of(context).television)
        ScanInputButton(
          store: widget.store!,
          filled: true,
          title: tr('发送订阅地址到糖果'),
          hint: tr('粘贴订阅地址，点发送后填入电视，再点保存。'),
          placeholder: 'https://…',
          validate: isValidConfigPushUrl,
          invalidMessage: tr('地址不对，填 http 或 https 开头的地址'),
          onSubmit: (text) async {
            _controller.text = text;
            return tr('已填入电视，请点保存');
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
        child: FilledButton(onPressed: _submit, child: Text(tr('保存'))),
      ),
    ],
  );
}
