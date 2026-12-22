import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../app_scope.dart';
import '../v3/v3_tokens.dart';
import 'focus_ring.dart';

/// 遥控形态（TV/pad）撤销条：给单条删除（历史单删、
/// 追剧单删）用——SnackBar 的撤销钮六键够不着是假闭环，
/// 删除后焦点本就要落新首项，弹窗底部条「撤销」
/// autofocus 白边、左右在撤销/关闭间走、BACK/关闭/超时
/// 关条还焦 [returnFocus] 是正确口径。可逆切换（排行榜
/// 追剧开关）禁用本组件：autofocus 弹窗会抢走切换后应
/// 保住的焦点、barrier 挡点按（G 路排行榜回归），那类
/// 撤销走原钮再按一次。手机/PC 不用本组件，原
/// SnackBar 口径不变。
bool remoteUndoForm(BuildContext context) {
  final form = AppScope.formFactorOf(context);
  return form == FormFactor.television || form == FormFactor.pad;
}

Future<void> showUndoBar(
  BuildContext context, {
  required String message,
  required Future<void> Function() onUndo,
  FocusNode? returnFocus,
  Duration duration = const Duration(seconds: 8),
}) async {
  final previous = returnFocus ?? FocusManager.instance.primaryFocus;
  final undone = await showGeneralDialog<bool>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 180),
    pageBuilder: (dialogContext, _, _) =>
        _UndoBar(message: message, duration: duration),
    transitionBuilder: (_, animation, _, child) => FadeTransition(
      opacity: CurvedAnimation(parent: animation, curve: Curves.easeOut),
      child: child,
    ),
  );
  // 关条还焦：路由 scope 的 focusedChild 在原节点已拆
  // （历史删除后首项换人）时会落 scope 悬空，显式还到
  // 调用方给的存活节点；节点没了就不硬抢。
  if (previous != null && previous is! FocusScopeNode) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (previous.context?.mounted ?? false) {
        if (previous.canRequestFocus) previous.requestFocus();
      }
    });
  }
  if (undone == true) await onUndo();
}

class _UndoBar extends StatefulWidget {
  const _UndoBar({required this.message, required this.duration});
  final String message;
  final Duration duration;

  @override
  State<_UndoBar> createState() => _UndoBarState();
}

class _UndoBarState extends State<_UndoBar> {
  Timer? _timer;
  final _undoFocus = FocusNode(debugLabel: 'undo-bar-undo');

  @override
  void initState() {
    super.initState();
    _timer = Timer(widget.duration, () {
      if (mounted) Navigator.of(context).pop(false);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _undoFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.bottomCenter,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 28),
      child: Material(
        color: V3.bgCard,
        elevation: 8,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: const BorderSide(color: V3.glassCardBorder),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 10, 12, 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  widget.message,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: V3.textPrimary, fontSize: 15),
                ),
              ),
              const SizedBox(width: 16),
              FocusRing(
                radius: 999,
                child: FilledButton(
                  key: const ValueKey('undo-bar-undo'),
                  focusNode: _undoFocus,
                  autofocus: true,
                  onPressed: () => Navigator.of(context).pop(true),
                  child: Text(tr('撤销')),
                ),
              ),
              const SizedBox(width: 8),
              FocusRing(
                radius: 999,
                child: TextButton(
                  key: const ValueKey('undo-bar-close'),
                  onPressed: () => Navigator.of(context).pop(false),
                  child: Text(tr('关闭')),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
