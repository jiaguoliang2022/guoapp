import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../theme/app_skin.dart';
import '../v3/v3_tokens.dart';
import 'focus_ring.dart';
import 'group_card.dart';
import 'pill_button.dart';
import 'motion/motion_widgets.dart';

class StatusView extends StatelessWidget {
  const StatusView({
    super.key,
    required this.title,
    this.message,
    this.icon = Icons.movie_filter_outlined,
    this.action,
    this.onAction,
    this.autofocus = false,
    this.actionFocusNode,
  }) : loading = false;

  StatusView.loading({super.key, String? title})
    : title = title ?? tr('正在加载'),
      message = null,
      icon = null,
      action = null,
      onAction = null,
      autofocus = false,
      actionFocusNode = null,
      loading = true;

  final String title;
  final String? message;
  final IconData? icon;
  final String? action;
  final VoidCallback? onAction;
  final bool autofocus;

  /// 动作钮显式焦点节点（TV 段表登记落点：分类下键进重试、
  /// 重试上键回分类，不靠 autofocus 后几何猜）。
  final FocusNode? actionFocusNode;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            FadeSwitcher(
              scale: true,
              child: loading
                  ? CircularProgressIndicator(
                      key: const ValueKey(true),
                      color: glassDarkOf(context)
                          ? V3.textPrimary
                          : theme.colorScheme.onSurface,
                    )
                  : Container(
                      key: const ValueKey(false),
                      width: 84,
                      height: 84,
                      decoration: BoxDecoration(
                        color: glassDarkOf(context)
                            ? V3.glassCard
                            : appSkinOf(context).chipFill,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: glassDarkOf(context)
                              ? V3.glassCardBorder
                              : appSkinOf(context).border,
                        ),
                      ),
                      child: Icon(
                        icon,
                        size: 40,
                        color: glassDarkOf(context)
                            ? V3.textSecondary
                            : theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
            ),
            const SizedBox(height: 20),
            Text(
              title,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium,
            ),
            if (message case final message?) ...[
              const SizedBox(height: 8),
              // 错误全文长按复制：方便发给维护者定位，不靠截图截断猜。
              // GestureDetector 不进焦点遍历，TV 六键落点不受影响。
              GestureDetector(
                onLongPress: () async {
                  await Clipboard.setData(ClipboardData(text: message));
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(tr('已复制错误信息'))),
                    );
                  }
                },
                child: Text(
                  message,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
            if (action case final action?) ...[
              const SizedBox(height: 24),
              FocusRing(
                radius: 999,
                child: PillButton(
                  label: action,
                  autofocus: autofocus,
                  focusNode: actionFocusNode,
                  onPressed: onAction,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
