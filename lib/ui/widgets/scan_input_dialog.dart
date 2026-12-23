import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../remote/remote_server.dart';
import 'explicit_zone_focus.dart';
import 'focus_ring.dart';

/// 扫码弹窗里点「键盘输入」的返回哨兵（309）：调用方据此
/// 切遥控键盘兜底，与成功消息/取消 null 三态分开。
const scanInputKeyboardFallback = '\u0000scan-keyboard';

/// 局域网扫码输入弹窗（303）：TV 显示二维码，手机连同一
/// Wi-Fi 扫开页面粘贴长地址提交，TV 自动处理。令牌一次
/// 性、5 分钟过期可刷新，关弹窗即失效；遥控键盘仍是兜底。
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

  /// 弹窗内留「键盘输入」兜底入口（309 扫码首选）：点它
  /// 返回 [scanInputKeyboardFallback]，调用方开遥控键盘；
  /// 接收未开启/无局域网地址时它成为首焦，不困在假码前。
  bool keyboardFallback = false,
}) async {
  final receiver = RemoteReceiver.instance;
  // 确保局域网服务在跑（尊重设置里手动关闭：关了就不开，
  // 弹窗里明说改用遥控键盘，不摆假二维码）。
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
    builder: (_) =>
        _ScanInputDialog(session: session, keyboardFallback: keyboardFallback),
  );
}

class _ScanInputDialog extends StatefulWidget {
  const _ScanInputDialog({
    required this.session,
    this.keyboardFallback = false,
  });
  final ScanInputSession? session;
  final bool keyboardFallback;

  @override
  State<_ScanInputDialog> createState() => _ScanInputDialogState();
}

class _ScanInputDialogState extends State<_ScanInputDialog> {
  final _receiver = RemoteReceiver.instance;
  Timer? _ticker;
  var _urlIndex = 0;
  var _popped = false;

  /// 动作行显式焦点（309 六键闭环）：刷新/键盘输入/取消
  /// 左右逐格、边缘停住，上键进网卡选择（多地址时）、
  /// 网卡下键回取消，不靠几何猜、不跳出弹窗。
  final _refreshNode = FocusNode(debugLabel: 'scan-refresh');
  final _keyboardNode = FocusNode(debugLabel: 'scan-keyboard');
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
    _keyboardNode.dispose();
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
    _actionNodes = [
      if (canScan) _refreshNode,
      if (widget.keyboardFallback) _keyboardNode,
      _cancelNode,
    ];
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _onRemoteKey(event),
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
                  tr('局域网接收未开启或没有局域网地址，无法扫码。请在「扫码推送」页开启接收，或改用遥控键盘输入'),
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
          if (widget.keyboardFallback)
            FocusRing(
              radius: 20,
              child: OutlinedButton.icon(
                focusNode: _keyboardNode,
                // 扫码首选、键盘兜底（309）：扫不了/不想扫
                // 一键切遥控键盘；扫码不可用时首焦落这里。
                // 提交中保焦拦动作，不中途抽走在途提交。
                autofocus: !canScan,
                onPressed: session != null && session.submitting
                    ? () {}
                    : () => Navigator.pop(context, scanInputKeyboardFallback),
                icon: const Icon(Icons.keyboard_rounded, size: 18),
                label: Text(tr('键盘输入')),
              ),
            ),
          FocusRing(
            radius: 20,
            child: TextButton(
              focusNode: _cancelNode,
              // 首焦取消防误触刷新作废已扫开的页面（扫码不可用
              // 且有键盘兜底时首焦给键盘，见上）。
              autofocus: canScan || !widget.keyboardFallback,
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
    return FocusRing(
      radius: 20,
      child: filled
          ? FilledButton.icon(
              onPressed: enabled ? () => _open(context) : null,
              icon: icon,
              label: label,
            )
          : OutlinedButton.icon(
              onPressed: enabled ? () => _open(context) : null,
              icon: icon,
              label: label,
            ),
    );
  }
}
