import 'package:flutter/material.dart';

import '../../app_language.dart';
import 'focus_ring.dart';

/// 破坏性确认弹窗按钮（313）：默认焦点在取消，取消用主按钮
/// 白底+焦点环；删除/覆盖/清除等破坏钮红字透明底，不亮
/// 白底冒充已选中，遥控移过去才显焦点环。回车误按只取消。
List<Widget> destructiveConfirmActions(
  BuildContext context, {
  required String actionLabel,
  String? cancelLabel,
  bool destructive = true,
}) {
  final colors = Theme.of(context).colorScheme;
  return [
    FocusRing(
      radius: 20,
      child: FilledButton(
        autofocus: true,
        onPressed: () => Navigator.pop(context, false),
        child: Text(cancelLabel ?? tr('取消')),
      ),
    ),
    FocusRing(
      radius: 20,
      child: TextButton(
        style: destructive
            ? TextButton.styleFrom(foregroundColor: colors.error)
            : null,
        onPressed: () => Navigator.pop(context, true),
        child: Text(actionLabel),
      ),
    ),
  ];
}
