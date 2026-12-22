import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../app_scope.dart';
import '../theme/app_skin.dart';
import '../v3/v3_tokens.dart';
import 'bar_button.dart';
import 'group_card.dart';

class PageHeader extends StatelessWidget {
  const PageHeader({
    super.key,
    required this.title,
    this.actions = const [],
    this.onTitleTap,
    this.titleTooltip,
    this.showBack = false,
    this.onBack,
  });
  final String title;
  final List<Widget> actions;
  final VoidCallback? onTitleTap;
  final String? titleTooltip;

  /// 子页可见返回钮（308 审计：预约/听剧/扫码/听歌此前
  /// 无返回钮，PC 鼠标只能靠侧栏/Esc、手机只能靠手势）。
  /// 真 TV 不显示：出口是遥控 BACK，段表不登记此钮，
  /// 摆了遥控也落不上反而像死钮；根 tab 页不传此项。
  final bool showBack;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    final dark = glassDarkOf(context);
    final form = AppScope.formFactorOf(context);
    final canPop = ModalRoute.of(context)?.canPop ?? false;
    final back =
        showBack && form != FormFactor.television && (onBack != null || canPop);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
      child: SizedBox(
        height: form == FormFactor.phone ? 56 : 64,
        child: Row(
          spacing: 8,
          children: [
            if (back)
              BarButton(
                icon: Icons.arrow_back_rounded,
                tooltip: tr('返回'),
                onPressed: onBack ?? () => Navigator.maybePop(context),
              ),
            Expanded(
              child: Semantics(
                header: true,
                button: onTitleTap != null,
                child: Tooltip(
                  message: titleTooltip ?? '',
                  child: InkWell(
                    onTap: onTitleTap,
                    borderRadius: BorderRadius.circular(12),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 2,
                        vertical: 4,
                      ),
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 28,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.6,
                          color: dark
                              ? V3.textPrimary
                              : appSkinOf(context).primaryText,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            ...actions,
          ],
        ),
      ),
    );
  }
}

/// 子页顶栏：圆形返回钮 + 粗标题（短剧之家子页形态），替代默认 AppBar。
/// 返回钮真实执行 [onBack]，不传则 Navigator.maybePop；无可返回路由时不显示。
/// TV 上返回钮可聚焦（FocusRing 在 BarButton 内），遥控确认键触发。
class GlassAppBar extends StatelessWidget implements PreferredSizeWidget {
  const GlassAppBar({
    super.key,
    required this.title,
    this.actions = const [],
    this.onBack,
    this.showBack = true,
  });
  final String title;
  final List<Widget> actions;
  final VoidCallback? onBack;
  final bool showBack;

  @override
  Size get preferredSize => const Size.fromHeight(56);

  @override
  Widget build(BuildContext context) {
    final dark = glassDarkOf(context);
    final canPop = ModalRoute.of(context)?.canPop ?? false;
    return SafeArea(
      bottom: false,
      child: SizedBox(
        height: 56,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
          child: Row(
            spacing: 14,
            children: [
              if (showBack && (onBack != null || canPop))
                BarButton(
                  icon: Icons.arrow_back_rounded,
                  tooltip: tr('返回'),
                  onPressed: onBack ?? () => Navigator.maybePop(context),
                ),
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                      color: dark
                          ? V3.textPrimary
                          : appSkinOf(context).primaryText,
                    ),
                  ),
                ),
              ),
              ...actions,
            ],
          ),
        ),
      ),
    );
  }
}

/// 二级页内容限宽居中（308 审计：听歌/听剧/预约/统计/
/// 扫码此前手机版式拉满 TV/PC，行宽近 1900、开关贴右
/// 边缘、TV 边距只有 16 有 overscan 裁切风险）。与
/// 「我的」/设置详情同口径：内容限宽 1180 居中，外层
/// 按形态补边距使总边距手机 16 / 平板·PC 40 / TV 58
/// （内层既有 16 边距不变，标题与卡片左缘仍对齐）。
/// 手机宽度远小于限宽，版式一字不变。
class PageContentCap extends StatelessWidget {
  const PageContentCap({super.key, required this.child, this.maxWidth = 1180});
  final Widget child;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final inset = switch (AppScope.formFactorOf(context)) {
      FormFactor.phone => 0.0,
      FormFactor.television => televisionInset - 16,
      FormFactor.pad || FormFactor.window => 24.0,
    };
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: inset),
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: child,
        ),
      ),
    );
  }
}
