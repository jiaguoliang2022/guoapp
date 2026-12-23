import 'package:flutter/material.dart';

import '../app_language.dart';
import '../core_bridge.dart';
import '../local_store.dart';
import '../models.dart';
import 'app_scope.dart';
import 'settings/settings_page.dart';
import 'update_prompt.dart';
import 'widgets/focus_ring.dart';

/// 已确认注册完成的站源 id（跨重挂载保留，避免每次进壳都查一遍）。
final _registeredDeviceSources = <String>{};

/// 本次运行内用户明确「跳过进入」的站源 id：跳过只放行本次，
/// 不冒充已注册（下次启动仍会重试注册），也不在本会话内
/// 因 store 变化反复弹窗挡路。
final _skippedDeviceSources = <String>{};

/// 注册弹窗结果：注册成功 / 跳过进入 / 已禁用站源。
/// 三者都放行进壳，但只有注册成功记入已注册集。
enum _RegistrationOutcome { registered, skipped, disabled }

/// 设备注册门：只对门控后可见的站源（store.sources 口径：
/// 已变身+已载入配置+已启用+当前用户可用）拦截。未变身/未载入
/// 配置/被禁用/无权限的站源一律 fail-open 直接进入，弹窗里
/// 也不出现隐藏站源名。启动后新载入配置带出需注册的可见站源时，
/// 监听 store 变化补注册（不卸载已进入的内容）。
class DeviceRegistrationGate extends StatefulWidget {
  const DeviceRegistrationGate({
    super.key,
    required this.store,
    required this.child,
  });
  final LocalStore store;
  final Widget child;

  @override
  State<DeviceRegistrationGate> createState() => _DeviceRegistrationGateState();
}

class _DeviceRegistrationGateState extends State<DeviceRegistrationGate> {
  bool _ready = false;
  bool _checking = false;

  /// 当前可见且需注册、尚未确认注册的站源。
  List<SourceSite> get _unchecked => [
    for (final site in widget.store.sources)
      if (site.devices &&
          !_registeredDeviceSources.contains(site.id) &&
          !_skippedDeviceSources.contains(site.id))
        site,
  ];

  @override
  void initState() {
    super.initState();
    widget.store.addListener(_sourcesChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _open());
  }

  @override
  void dispose() {
    widget.store.removeListener(_sourcesChanged);
    super.dispose();
  }

  void _sourcesChanged() {
    if (_checking || _unchecked.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _open());
  }

  Future<void> _open() async {
    if (!mounted || _checking) return;
    _checking = true;
    try {
      final repository = AppScope.of(context).repository;
      final pending = <SourceSite>[];
      for (final site in _unchecked) {
        if (await repository.sourceDevices(site.id).catchError((_) => false)) {
          _registeredDeviceSources.add(site.id);
        } else {
          pending.add(site);
        }
      }
      var ready = pending.isEmpty;
      if (!ready && mounted) {
        await runStartupChecks(context, widget.store, checkModules: false);
        if (!mounted) return;
        final outcome = await showDialog<_RegistrationOutcome>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _RegistrationDialog(
            repository: repository,
            store: widget.store,
            sources: pending,
          ),
        );
        ready = outcome != null;
        if (outcome == _RegistrationOutcome.registered) {
          _registeredDeviceSources.addAll(pending.map((site) => site.id));
        } else if (outcome == _RegistrationOutcome.skipped) {
          _skippedDeviceSources.addAll(pending.map((site) => site.id));
        }
      }
      if (ready && mounted && !_ready) setState(() => _ready = true);
    } finally {
      _checking = false;
      // 检查期间新载入的可见站源补一轮（已进入时才补，
      // 初始拦截失败不循环弹窗）。
      if (mounted && _ready && _unchecked.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _open());
      }
    }
  }

  @override
  Widget build(BuildContext context) => _ready
      ? widget.child
      : const Scaffold(body: Center(child: CircularProgressIndicator()));
}

class _RegistrationDialog extends StatefulWidget {
  const _RegistrationDialog({
    required this.repository,
    required this.store,
    required this.sources,
  });
  final AppRepository repository;
  final LocalStore store;
  final List<SourceSite> sources;

  @override
  State<_RegistrationDialog> createState() => _RegistrationDialogState();
}

class _RegistrationDialogState extends State<_RegistrationDialog> {
  String? _error;

  @override
  void initState() {
    super.initState();
    _register();
  }

  Future<void> _register() async {
    if (_error != null) setState(() => _error = null);
    String error;
    try {
      var ready = true;
      for (final site in widget.sources) {
        ready =
            await widget.repository.sourceDevices(site.id, register: true) &&
            ready;
      }
      if (ready) {
        if (mounted) Navigator.pop(context, _RegistrationOutcome.registered);
        return;
      }
      error = tr('设备注册未完成，请重试');
    } catch (failure) {
      error = '$failure';
    }
    if (mounted) setState(() => _error = error);
  }

  Future<void> _openProxy() async {
    await openProxySettings(context, widget.store);
    if (mounted) await _register();
  }

  /// 出口一：跳过进入。注册失败不该把整个应用锁死在弹窗里
  /// （310 P0）——跳过后其他站源照常可用，该站源本次运行内
  /// 不再弹窗，下次启动重新注册。
  void _skip() => Navigator.pop(context, _RegistrationOutcome.skipped);

  /// 出口二：禁用这些站源后进入。禁用落盘失败（如非管理员）
  /// 明说原因留在弹窗，不假装已禁用放行后又被门拦回。
  Future<void> _disableSources() async {
    try {
      for (final site in widget.sources) {
        await widget.store.setSourceEnabled(site.id, false);
      }
    } catch (failure) {
      if (mounted) {
        setState(() => _error = tr('禁用站源失败：{0}', [failure]));
      }
      return;
    }
    if (mounted) Navigator.pop(context, _RegistrationOutcome.disabled);
  }

  @override
  Widget build(BuildContext context) {
    final error = _error;
    return PopScope(
      canPop: false,
      child: AlertDialog(
        title: Text(error == null ? tr('正在注册设备...') : tr('设备注册失败')),
        content: error == null
            ? Row(
                spacing: 16,
                children: [
                  const SizedBox.square(
                    dimension: 24,
                    child: CircularProgressIndicator(strokeWidth: 3),
                  ),
                  Flexible(
                    child: Text(
                      tr('正在注册{0}的设备，完成后自动进入', [
                        widget.sources.map((site) => site.name).join(tr('、')),
                      ]),
                    ),
                  ),
                ],
              )
            : Text(tr('{0}\n\n可以直接重试，或在网络设置中修改代理后重试；也可以跳过进入（该站源可能不可用，下次启动会再注册），或禁用该站源后进入。', [error])),
        actions: error == null
            ? null
            : [
                FocusRing(
                  radius: 20,
                  child: TextButton(
                    onPressed: _disableSources,
                    child: Text(tr('禁用站源')),
                  ),
                ),
                FocusRing(
                  radius: 20,
                  child: TextButton(
                    onPressed: _skip,
                    child: Text(tr('跳过进入')),
                  ),
                ),
                FocusRing(
                  radius: 20,
                  child: TextButton(
                    onPressed: _openProxy,
                    child: Text(tr('网络设置')),
                  ),
                ),
                FocusRing(
                  radius: 20,
                  child: FilledButton(
                    autofocus: true,
                    onPressed: _register,
                    child: Text(tr('重试')),
                  ),
                ),
              ],
      ),
    );
  }
}
