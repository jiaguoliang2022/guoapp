import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../remote/remote_server.dart';
import 'explicit_zone_focus.dart';
import 'focus_ring.dart';

/// 局域网扫码输入弹窗（303）：TV 显示二维码，手机连同一
/// Wi-Fi 扫开页面粘贴长地址提交，TV 自动处理。令牌一次
/// 性、5 分钟过期可刷新，关弹窗即失效；TV 长地址手动输入+扫码载入（309 定版）。
/// 成功返回结果消息，取消/BACK 返回 null（原输入不丢，
/// 由调用方保留）。
Future<String?> showScanInputDialog(
  BuildContext context, {
  required LocalStore store,
  required String title,
  required String hint,
  required String placeholder,
  required Future<String> Function(String text) onSubmit,
  bool Function(String text)? validate,
  String invalidMessage = '',
}) async {
  final receiver = RemoteReceiver.instance;
  // 确保局域网服务在跑（尊重设置里手动关闭：关了就不开，
  // 弹窗里明说去开启接收，不摆假二维码）。
  await receiver.sync(store: store, television: true);
  if (!context.mounted) return null;
  final session = receiver.beginScanInput(
    title: title,
    hint: hint,
    placeholder: placeholder,
    onSubmit: onSubmit,
    validate: validate,
    invalidMessage: invalidMessage,
  );
  return showDialog<String>(
    context: context,
    builder: (_) => _ScanInputDialog(session: session),
  );
}

class _ScanInputDialog extends StatefulWidget {
  const _ScanInputDialog({required this.session});
  final ScanInputSession? session;

  @override
  State<_ScanInputDialog> createState() => _ScanInputDialogState();
}

class _ScanInputDialogState extends State<_ScanInputDialog> {
  final _receiver = RemoteReceiver.instance;
  Timer? _ticker;
  var _urlIndex = 0;
  var _popped = false;

  /// 动作行显式焦点（309 六键闭环）：刷新/取消
  /// 左右逐格、边缘停住，上键进网卡选择（多地址时）、
  /// 网卡下键回取消，不靠几何猜、不跳出弹窗。
  final _refreshNode = FocusNode(debugLabel: 'scan-refresh');
  final _cancelNode = FocusNode(debugLabel: 'scan-cancel');
  final _pool = FocusNodePool();
  List<FocusNode> _actionNodes = const [];
  List<FocusNode> _chipNodes = const [];

  KeyEventResult _onRemoteKey(KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final direction = arrowDirectionOf(event);
    if (direction == null) return KeyEventResult.ignored;
    final chipIndex = _chipNodes.indexWhere((node) => node.hasFocus);
    if (chipIndex >= 0) {
      switch (direction) {
        case TraversalDirection.left:
          if (chipIndex > 0) _chipNodes[chipIndex - 1].requestFocus();
        case TraversalDirection.right:
          if (chipIndex + 1 < _chipNodes.length) {
            _chipNodes[chipIndex + 1].requestFocus();
          }
        case TraversalDirection.down:
          _cancelNode.requestFocus();
        case TraversalDirection.up:
          break;
      }
      return KeyEventResult.handled;
    }
    final index = _actionNodes.indexWhere((node) => node.hasFocus);
    if (index < 0) return KeyEventResult.ignored;
    switch (direction) {
      case TraversalDirection.left:
        if (index > 0) _actionNodes[index - 1].requestFocus();
      case TraversalDirection.right:
        if (index + 1 < _actionNodes.length) {
          _actionNodes[index + 1].requestFocus();
        }
      case TraversalDirection.up:
        if (_chipNodes.isNotEmpty) _chipNodes.first.requestFocus();
      case TraversalDirection.down:
        break;
    }
    return KeyEventResult.handled;
  }

  @override
  void initState() {
    super.initState();
    _receiver.addListener(_onReceiver);
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  void _onReceiver() {
    final result = widget.session?.result;
    if (result != null && !_popped && mounted) {
      _popped = true;
      Navigator.pop(context, result);
      return;
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _refreshNode.dispose();
    _cancelNode.dispose();
    _pool.dispose();
    _receiver.removeListener(_onReceiver);
    final session = widget.session;
    if (session != null && !session.done) _receiver.endScanInput(session);
    super.dispose();
  }

  String get _countdown {
    final session = widget.session;
    if (session == null) return '';
    final left = session.expiresAt.difference(DateTime.now());
    if (left.isNegative) return tr('二维码已过期，点刷新二维码重新生成');
    final minutes = left.inMinutes;
    final seconds = left.inSeconds % 60;
    return tr('二维码 {0}:{1} 后过期，成功发送后立即失效', [
      minutes,
      seconds.toString().padLeft(2, '0'),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final session = widget.session;
    final urls = session == null
        ? const <String>[]
        : _receiver.scanInputUrls(session);
    final index = urls.isEmpty ? 0 : _urlIndex.clamp(0, urls.length - 1);
    final canScan = session != null && !session.done && urls.isNotEmpty;
    _chipNodes = urls.length > 1
        ? [for (var i = 0; i < urls.length; i++) _pool.node('scan-chip|$i')]
        : const [];
    _actionNodes = [if (canScan) _refreshNode, _cancelNode];
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _onRemoteKey(event),
      // 提交中 BACK/点遮罩不关弹窗裸跑（310 审计）：与
      // 「停止载入」钮同口径请求停止，等结果回弹窗再关，
      // 不假装已取消后台继续换接口。
      child: PopScope(
        canPop: !(session?.submitting ?? false),
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _receiver.requestScanCancel();
        },
        child: AlertDialog(
          scrollable: true,
          title: Text(tr('扫码输入')),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  tr('手机连同一 Wi-Fi，扫码后粘贴地址发送，电视自动处理，不用遥控器打字'),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium,
                ),
                const SizedBox(height: 16),
                if (session == null || urls.isEmpty)
                  Text(
                    tr(
                      '局域网接收未开启或没有局域网地址，无法扫码。请确认电视连上 Wi-Fi，并在「扫码推送」页开启接收后重新打开',
                    ),
                    textAlign: TextAlign.center,
                    style: TextStyle(color: theme.colorScheme.error),
                  )
                else ...[
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    // 定尺寸包裹：QrImageView 内部 LayoutBuilder
                    // 不支持内在尺寸，可滚动 AlertDialog 测高时
                    // 会抛断言（309 实测）。
                    child: SizedBox.square(
                      dimension: 230,
                      child: QrImageView(
                        data: urls[index],
                        version: QrVersions.auto,
                        size: 230,
                        backgroundColor: Colors.white,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    urls[index],
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (urls.length > 1) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 8,
                      children: [
                        for (var i = 0; i < urls.length; i++)
                          FocusRing(
                            radius: 999,
                            child: ChoiceChip(
                              focusNode: _chipNodes[i],
                              label: Text(
                                Uri.parse(urls[i]).authority,
                                style: const TextStyle(fontSize: 12),
                              ),
                              selected: i == index,
                              onSelected: (_) => setState(() => _urlIndex = i),
                            ),
                          ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 8),
                  Text(
                    _countdown,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      color: session.expired
                          ? theme.colorScheme.error
                          : theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (session.status.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      session.status,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ),
          actions: [
            if (canScan)
              FocusRing(
                radius: 20,
                child: OutlinedButton.icon(
                  focusNode: _refreshNode,
                  // 提交中保焦拦动作，不禁用正聚焦控件掉焦。
                  onPressed: session.submitting
                      ? () {}
                      : () => _receiver.refreshScanInput(session),
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: Text(tr('刷新二维码')),
                ),
              ),
            FocusRing(
              radius: 20,
              child: TextButton(
                focusNode: _cancelNode,
                // 首焦取消防误触刷新作废已扫开的页面。
                autofocus: true,
                onPressed: () {
                  // 载入中取消=请求停止并等结果，不假装已取消
                  // 后台继续换接口；停止后结果回弹窗再关。
                  if (session != null && session.submitting) {
                    _receiver.requestScanCancel();
                    return;
                  }
                  Navigator.pop(context);
                },
                child: Text(
                  session != null && session.submitting ? tr('停止载入') : tr('取消'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// TV 长地址字段旁的扫码钮：六键可达，成功后回调结果。
class ScanInputButton extends StatelessWidget {
  const ScanInputButton({
    super.key,
    required this.store,
    required this.title,
    required this.hint,
    required this.placeholder,
    required this.onSubmit,
    this.validate,
    this.invalidMessage = '',
    this.onResult,
    this.filled = false,
    this.enabled = true,
    this.busy = false,
    this.label = '扫码输入',
  });

  final LocalStore store;
  final String title;
  final String hint;
  final String placeholder;
  final Future<String> Function(String text) onSubmit;
  final bool Function(String text)? validate;
  final String invalidMessage;
  final void Function(String message)? onResult;
  final bool filled;
  final bool enabled;

  /// 忙碌轴（310）：载入中拦打开但保焦，与真禁用分开；
  /// 此前调用方 enabled:!busy 把正聚焦扫码钮禁用掉焦。
  final bool busy;
  final String label;

  Future<void> _open(BuildContext context) async {
    final result = await showScanInputDialog(
      context,
      store: store,
      title: title,
      hint: hint,
      placeholder: placeholder,
      onSubmit: onSubmit,
      validate: validate,
      invalidMessage: invalidMessage,
    );
    if (result == null || !context.mounted) return;
    if (onResult != null) {
      onResult!(result);
    } else {
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text(result)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final icon = const Icon(Icons.qr_code_2_rounded, size: 18);
    final label = Text(tr(this.label), maxLines: 1);
    final onPressed = !enabled
        ? null
        : busy
        ? () {}
        : () => _open(context);
    final button = filled
        ? FilledButton.icon(onPressed: onPressed, icon: icon, label: label)
        : OutlinedButton.icon(onPressed: onPressed, icon: icon, label: label);
    return FocusRing(
      radius: 20,
      child: busy && enabled ? Opacity(opacity: 0.55, child: button) : button,
    );
  }
}
