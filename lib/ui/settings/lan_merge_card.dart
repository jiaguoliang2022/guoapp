import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../remote/lan_merge.dart';
import '../../remote/remote_server.dart';
import '../../sync/full_sync.dart';
import '../../sync/record_merge.dart';
import '../app_scope.dart';
import '../mine/vod_config_loader.dart' show loadVodConfigUrl;
import '../modules/module_install.dart' show offerRestoredModules;
import '../widgets/focus_ring.dart';
import '../widgets/group_card.dart';
import 'settings_rows.dart';

/// 数据中心顶部「智能互联」卡（310 路 G）：同 Wi-Fi 自动
/// 发现对方糖果，点设备一次双向合并观看记录与收藏，
/// 无同步码/配对码。首次对方弹窗确认并记住，之后免
/// 确认；电视点手机、手机点电视两个方向都通。
///
/// 本卡打开期间本机临时开启接收并广播自己（不落盘开关，
/// 离开恢复原状态，与扫码推送配置入口同口径），所以
/// 两台都打开数据中心即可互相发现；电视本就自动接收。
class LanMergeCard extends StatefulWidget {
  const LanMergeCard({super.key, required this.store});

  final LocalStore store;

  @override
  State<LanMergeCard> createState() => _LanMergeCardState();
}

class _LanMergeCardState extends State<LanMergeCard> {
  final _headerFocus = FocusNode(debugLabel: 'lan-merge-header');
  List<LanMergeDevice> _devices = const [];
  Set<String> _prevDeviceIds = const {};
  var _discovering = false;
  var _merging = false;
  String? _status;
  bool? _television;
  var _generation = 0;
  // 发现循环取消信号：离页/重发现立即收尾，不留悬挂定时器。
  var _cancel = Completer<void>();

  LanMergeTrust get _trust => LanMergeTrust(widget.store.preferences);
  bool get _admin => widget.store.profile.admin && !widget.store.locked;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_television != null) return;
    _television = AppScope.of(context).television;
    // 打开数据中心即让本机可被发现（临时开启不落盘），
    // 并开始自动发现循环：傻瓜式不用点「搜索」。
    unawaited(
      RemoteReceiver.instance.enableForSession(
        widget.store,
        television: _television!,
      ),
    );
    unawaited(_discoverLoop(_generation, _cancel.future));
  }

  void _restartDiscovery() {
    if (!_cancel.isCompleted) _cancel.complete();
    _cancel = Completer<void>();
    _generation++;
    unawaited(_discoverLoop(_generation, _cancel.future));
  }

  @override
  void dispose() {
    _generation++;
    if (!_cancel.isCompleted) _cancel.complete();
    _headerFocus.dispose();
    final television = _television;
    if (television != null) {
      unawaited(
        RemoteReceiver.instance.endSession(
          widget.store,
          television: television,
        ),
      );
    }
    super.dispose();
  }

  /// 发现循环：每轮监听 3.5 秒、歇 2.5 秒再听，设备
  /// 上下线自动刷新列表；合并进行中暂停刷新防列表跳动。
  Future<void> _discoverLoop(int generation, Future<void> cancel) async {
    while (mounted && generation == _generation) {
      if (!_merging) {
        if (mounted) setState(() => _discovering = true);
        final devices = await LanMergeClient.discover(
          excludeId: _trust.deviceId,
          cancel: cancel,
        );
        if (!mounted || generation != _generation) return;
        setState(() {
          _devices = devices;
          _discovering = false;
        });
        // 设备行整批消失（对方关机/离网）时焦点落回卡头，
        // 不悬空等自救乱送（与同步卡异步行同口径）。
        final ids = {for (final device in devices) device.id};
        if (_prevDeviceIds.difference(ids).isNotEmpty) {
          refocusIfLost(_headerFocus);
        }
        _prevDeviceIds = ids;
      }
      // 可取消间隔：离页立即退出循环。
      final rested = Completer<void>();
      final timer = Timer(const Duration(milliseconds: 2500), () {
        if (!rested.isCompleted) rested.complete();
      });
      unawaited(
        cancel.then((_) {
          timer.cancel();
          if (!rested.isCompleted) rested.complete();
        }),
      );
      await rested.future;
      timer.cancel();
    }
  }

  Future<void> _merge(LanMergeDevice device) async {
    if (_merging) return;
    if (!_admin) {
      setState(() => _status = tr('需要管理员未锁定才能合并，请先切到管理员并解锁'));
      return;
    }
    if (!device.ready) {
      setState(
        () => _status = tr('「{0}」当前不能合并（需管理员未锁定），请在对方切到管理员并解锁', [device.name]),
      );
      return;
    }
    setState(() {
      _merging = true;
      _status = _trust.knows(device.id)
          ? tr('正在与「{0}」双向合并…', [device.name])
          : tr('正在与「{0}」双向合并，首次请在对方设备上点「允许并记住」…', [device.name]);
    });
    final client = LanMergeClient(device);
    try {
      final repository = AppScope.of(context).repository;
      final modules = [
        for (final module in await repository.modules()) module.id,
      ];
      final backup = await widget.store.exportBackup(modules: modules);
      final fullSync = await collectFullSync(widget.store, repository);
      // 回推令牌随请求带给对方，合并成功后才登记哈希：
      // 对方拒绝时它见过原文也进不来。
      final returnToken = newLanMergeToken();
      final reply = await client.merge(
        deviceId: _trust.deviceId,
        deviceName: lanMergeDeviceName(),
        backup: backup,
        vodConfig: widget.store.vodConfigAddress,
        fullSync: fullSync,
        token: _trust.tokenFor(device.id),
        returnToken: returnToken,
      );
      if (!mounted) return;
      widget.store.validateBackup(reply.backup);
      final parts = <String>[];
      final targetConfig = reply.fullSync?.vodConfig ?? reply.vodConfig.trim();
      if (targetConfig.isNotEmpty &&
          targetConfig != widget.store.vodConfigAddress) {
        try {
          parts.add(
            await loadVodConfigUrl(repository, widget.store, targetConfig),
          );
          await widget.store.setVodConfigAddress(
            targetConfig,
            updatedAt: reply.fullSync?.vodConfigUpdatedAt,
          );
        } catch (failure) {
          parts.add(tr('接口载入失败，已保留本机现状：{0}', [failure]));
        }
      } else if (targetConfig.isEmpty &&
          widget.store.vodConfigAddress.isNotEmpty) {
        parts.add(tr('对方无影视配置，已保留本机接口'));
      }
      final summary = await widget.store.importBackup(
        reply.backup,
        preserveDisplayMode: true,
        mode: RecordImportMode.merge,
        remoteConfigAddress: targetConfig,
      );
      // 双向记住：对方新发的令牌记下（我下次免确认），
      // 我发给对方的令牌登记哈希（对方回推免确认）。
      if (reply.token != null && reply.token!.isNotEmpty) {
        await _trust.rememberPeerToken(
          reply.deviceId,
          reply.deviceName,
          reply.token!,
        );
      }
      await _trust.recordIssuedToken(
        reply.deviceId,
        reply.deviceName,
        returnToken,
      );
      if (reply.fullSync != null) {
        // 最后镜像脚本/mihomo，前面失败不删脚本。
        parts.add(
          await applyFullSync(widget.store, repository, reply.fullSync!),
        );
      }
      if (!mounted) return;
      setState(() {
        _status = [
          reply.fullSync == null
              ? tr(
                  '已与「{0}」合并记录：观看记录 {1} 条、收藏 {2} 部；对方版本旧，配置/订阅/脚本未同步，请升级对方到312',
                  [device.name, summary?.history ?? 0, summary?.favorites ?? 0],
                )
              : tr('已与「{0}」完全同步：观看记录 {1} 条、收藏 {2} 部，配置/订阅/脚本两边一模一样（设置保留本机）', [
                  device.name,
                  summary?.history ?? 0,
                  summary?.favorites ?? 0,
                ]),
          ...parts,
        ].join(tr('；'));
      });
      unawaited(offerRestoredModules(context, widget.store));
    } catch (failure) {
      if (mounted) {
        setState(
          () => _status = failure.toString().contains('Timeout')
              ? tr('同步超时：对方可能已完成，请在对方确认后再点一次（重复同步不会丢数据）')
              : '$failure',
        );
      }
    } finally {
      client.close();
      if (mounted) setState(() => _merging = false);
    }
  }

  Future<void> _forget() async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('忘记已记住的设备？')),
        content: Text(tr('忘记后，与这些设备下次智能互联需要重新在对方确认。记录本身不受影响。')),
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
              child: Text(tr('忘记')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    await _trust.forgetAll();
    if (mounted) {
      setState(() => _status = tr('已忘记全部已记住的设备'));
      refocusIfLost(_headerFocus);
    }
  }

  @override
  Widget build(BuildContext context) {
    final trust = _trust;
    return SettingsCard(
      children: [
        SettingsTile(
          key: const ValueKey('lan-merge-header'),
          focusNode: _headerFocus,
          title: tr('智能互联'),
          subtitle: !_admin
              ? tr('需要管理员未锁定才能合并')
              : _status ??
                    tr(
                      '两台连同一 Wi-Fi 并打开糖果数据中心，点下方设备一次完全同步：记录、配置、mihomo订阅、Python/JS脚本两边一模一样，设置保留本机，无需同步码',
                    ),
          icon: Icons.devices_rounded,
          busy: _merging,
          // 点卡头立即重发现一轮（循环本身也在自动刷新）。
          onTap: _restartDiscovery,
        ),
        if (_merging)
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: LinearProgressIndicator(
              key: ValueKey('lan-sync-progress'),
              semanticsLabel: '同步中',
            ),
          ),
        if (_devices.isEmpty)
          SettingsTile(
            key: const ValueKey('lan-merge-empty'),
            title: _discovering ? tr('正在发现同 Wi-Fi 的设备…') : tr('还没发现其他设备'),
            subtitle: tr('确认另一台已打开糖果「设置 › 数据中心」且连同一 Wi-Fi'),
            icon: Icons.wifi_find_rounded,
            busy: _merging,
            onTap: _restartDiscovery,
          ),
        for (final device in _devices)
          SettingsTile(
            key: ValueKey('lan-merge-device-${device.id}'),
            title: device.name,
            subtitle: !device.ready
                ? tr('{0} · 对方需管理员解锁', [device.address])
                : trust.knows(device.id)
                ? tr('{0} · 已记住，点按直接双向合并', [device.address])
                : tr('{0} · 首次合并需在对方确认', [device.address]),
            icon: Icons.swap_horiz_rounded,
            busy: _merging,
            onTap: () => unawaited(_merge(device)),
          ),
        if (trust.hasRemembered)
          SettingsTile(
            key: const ValueKey('lan-merge-forget'),
            title: tr('忘记已记住的设备'),
            subtitle: tr('忘记后下次合并重新确认，记录不受影响'),
            icon: Icons.link_off_rounded,
            busy: _merging,
            onTap: () => unawaited(_forget()),
          ),
      ],
    );
  }
}
