import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../lan_migrate.dart';
import '../../local_store.dart';
import '../app_scope.dart';
import '../widgets/focus_ring.dart';

/// 换机迁移：旧设备发送 / 新设备接收，同一 Wi-Fi 下配对码对传。
Future<void> showLanMigrateDialog(
  BuildContext context, {
  required LocalStore store,
}) => showDialog<void>(
  context: context,
  builder: (_) => _LanMigrateDialog(store: store),
);

enum _Mode { send, receive }

class _LanMigrateDialog extends StatefulWidget {
  const _LanMigrateDialog({required this.store});
  final LocalStore store;

  @override
  State<_LanMigrateDialog> createState() => _LanMigrateDialogState();
}

class _LanMigrateDialogState extends State<_LanMigrateDialog> {
  var _mode = _Mode.send;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(tr('换机迁移')),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SegmentedButton<_Mode>(
              segments: [
                ButtonSegment(
                  value: _Mode.send,
                  icon: const Icon(Icons.upload_rounded),
                  label: Text(tr('旧设备发送')),
                ),
                ButtonSegment(
                  value: _Mode.receive,
                  icon: const Icon(Icons.download_rounded),
                  label: Text(tr('新设备接收')),
                ),
              ],
              selected: {_mode},
              onSelectionChanged: (values) =>
                  setState(() => _mode = values.first),
            ),
            const SizedBox(height: 16),
            if (_mode == _Mode.send)
              _SendView(store: widget.store)
            else
              _ReceiveView(store: widget.store),
          ],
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
}

class _SendView extends StatefulWidget {
  const _SendView({required this.store});
  final LocalStore store;

  @override
  State<_SendView> createState() => _SendViewState();
}

class _SendViewState extends State<_SendView> {
  LanMigrateServer? _server;
  StreamSubscription<LanMigrateServerState>? _subscription;
  Timer? _ticker;
  String? _error;
  var _state = LanMigrateServerState.waiting;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    try {
      final repository = AppScope.of(context).repository;
      final modules = [
        for (final module in await repository.modules()) module.id,
      ];
      final backup = await widget.store.exportBackup(modules: modules);
      final server = await LanMigrateServer.start(
        payload: sanitizeMigratePayload(backup),
      );
      if (!mounted) {
        await server.close();
        return;
      }
      setState(() => _server = server);
      _subscription = server.states.listen((state) {
        if (mounted) setState(() => _state = state);
      });
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    unawaited(_subscription?.cancel());
    unawaited(_server?.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (_error != null) return Text(_error!);
    final server = _server;
    if (server == null) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    final String status = switch (_state) {
      LanMigrateServerState.waiting => tr(
        '在新设备打开「设置 → 备份 → 换机迁移 → 新设备接收」，输入配对码即可。配对码 5 分钟内有效、只能用一次。',
      ),
      LanMigrateServerState.delivered => tr('已发送完成，可以关闭此窗口。'),
      LanMigrateServerState.expired => tr('配对码已过期，关闭后重新打开生成新码。'),
      LanMigrateServerState.locked => tr('配对码错误次数过多，已停止发送，关闭后重新打开生成新码。'),
    };
    final remaining = server.remaining;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(tr('配对码'), style: theme.textTheme.labelLarge),
        const SizedBox(height: 4),
        SelectableText(
          server.code,
          style: theme.textTheme.displayMedium?.copyWith(
            fontWeight: FontWeight.w700,
            letterSpacing: 10,
          ),
        ),
        if (_state == LanMigrateServerState.waiting) ...[
          const SizedBox(height: 4),
          Text(
            tr('剩余 {0}:{1}', [
              remaining.inMinutes,
              (remaining.inSeconds % 60).toString().padLeft(2, '0'),
            ]),
            style: theme.textTheme.bodySmall,
          ),
        ],
        const SizedBox(height: 12),
        Text(status, textAlign: TextAlign.center),
        if (server.endpoints.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text(
            tr('找不到设备时，在新设备手动填写：{0}', [server.endpoints.first]),
            style: theme.textTheme.bodySmall,
            textAlign: TextAlign.center,
          ),
        ],
        const SizedBox(height: 8),
        Text(
          tr('传输内容：追剧、观看记录、收藏与播放设置。不含账号密码与令牌，新设备需重新设置用户密码。'),
          style: theme.textTheme.bodySmall,
          textAlign: TextAlign.center,
        ),
      ],
    );
  }
}

class _ReceiveView extends StatefulWidget {
  const _ReceiveView({required this.store});
  final LocalStore store;

  @override
  State<_ReceiveView> createState() => _ReceiveViewState();
}

class _ReceiveViewState extends State<_ReceiveView> {
  final _code = TextEditingController();
  final _address = TextEditingController();
  var _busy = false;
  String? _message;

  @override
  void dispose() {
    _code.dispose();
    _address.dispose();
    super.dispose();
  }

  Future<void> _receive() async {
    final code = _code.text.trim();
    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
      setState(() => _message = tr('请输入旧设备显示的 6 位配对码'));
      return;
    }
    setState(() {
      _busy = true;
      _message = tr('正在同一 Wi-Fi 下寻找旧设备…');
    });
    try {
      final manual = parseLanMigrateAddress(_address.text);
      if (_address.text.trim().isNotEmpty && manual == null) {
        throw StateError(tr('手动地址格式应为局域网 IP:端口，如 192.168.1.5:12345'));
      }
      final LanMigratePeer peer;
      if (manual != null && manual.port != null) {
        peer = LanMigratePeer(
          name: manual.host,
          host: manual.host,
          port: manual.port!,
        );
      } else {
        var peers = await discoverLanMigratePeers();
        if (manual != null) {
          peers = peers.where((p) => p.host == manual.host).toList();
        }
        if (!mounted) return;
        if (peers.isEmpty) {
          throw StateError(tr('没有找到正在发送的旧设备，请确认旧设备已打开发送页且两台在同一 Wi-Fi'));
        }
        if (peers.length == 1) {
          peer = peers.first;
        } else {
          final picked = await showDialog<LanMigratePeer>(
            context: context,
            builder: (context) => SimpleDialog(
              title: Text(tr('选择旧设备')),
              children: [
                for (final candidate in peers)
                  TileFocus(
                    builder: (focusNode) => ListTile(
                      focusNode: focusNode,
                      title: Text(candidate.name),
                      subtitle: Text(candidate.address),
                      onTap: () => Navigator.pop(context, candidate),
                    ),
                  ),
              ],
            ),
          );
          if (picked == null || !mounted) return;
          peer = picked;
        }
      }
      setState(() => _message = tr('正在从 {0} 接收…', [peer.name]));
      final payload = await pullLanMigratePayload(
        host: peer.host,
        port: peer.port,
        code: code,
      );
      final data = widget.store.validateBackup(payload);
      if (!mounted) return;
      final modules = (data['modules'] as List?)?.length ?? 0;
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(tr('覆盖本机数据？')),
          content: Text(
            [
              tr('将用旧设备的用户、追剧、观看记录、收藏和播放设置替换本机数据；已下载视频保留。'),
              if (modules > 0) tr('包含 {0} 个模块清单，完成后可选择安装本机缺少的模块。', [modules]),
              tr('旧设备的用户密码不会传过来，迁移后请重新设置。'),
            ].join(),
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
                child: Text(tr('覆盖并迁移')),
              ),
            ),
          ],
        ),
      );
      if (accepted != true || !mounted) {
        setState(() => _message = tr('已取消，本机数据未改变。注意配对码已用过一次，需要时在旧设备重新生成。'));
        return;
      }
      await widget.store.importBackup(payload);
      if (!mounted) return;
      final navigator = Navigator.of(context);
      final messenger = ScaffoldMessenger.of(context);
      navigator.popUntil((route) => route.isFirst);
      messenger.showSnackBar(
        SnackBar(content: Text(tr('迁移完成，建议重启应用后检查追剧与记录'))),
      );
    } catch (failure) {
      if (mounted) setState(() => _message = '$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(tr('在旧设备打开「换机迁移 → 旧设备发送」，把 6 位配对码填到这里。')),
        const SizedBox(height: 12),
        TextField(
          controller: _code,
          autofocus: true,
          keyboardType: TextInputType.number,
          textInputAction: TextInputAction.done,
          inputFormatters: [
            FilteringTextInputFormatter.digitsOnly,
            LengthLimitingTextInputFormatter(6),
          ],
          decoration: InputDecoration(
            labelText: tr('6 位配对码'),
            border: const OutlineInputBorder(),
          ),
          onSubmitted: (_) => _busy ? null : _receive(),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _address,
          keyboardType: TextInputType.url,
          decoration: InputDecoration(
            labelText: tr('旧设备地址（选填，找不到时填）'),
            hintText: '192.168.1.5:12345',
            border: const OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        FocusRing(
          radius: 20,
          child: FilledButton(
            onPressed: _busy ? null : _receive,
            child: Text(_busy ? tr('接收中…') : tr('开始接收')),
          ),
        ),
        if (_message != null) ...[
          const SizedBox(height: 12),
          Text(_message!, textAlign: TextAlign.center),
        ],
      ],
    );
  }
}
