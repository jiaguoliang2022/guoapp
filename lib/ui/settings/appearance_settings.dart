import 'package:flutter/material.dart';

import '../../app_flavor.dart';
import '../../app_language.dart';
import '../../content_translation.dart';
import '../../local_store.dart';
import '../../tmdb.dart';
import '../app_scope.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/contained_slider.dart';
import '../widgets/group_card.dart';
import '../widgets/paste_suffix_button.dart';
import 'settings_rows.dart';
import 'translation_tile.dart';

Map<String, String> get displayModes => {
  'auto': tr('自动识别设备'),
  'television': tr('电视'),
  'phone': tr('手机'),
  'pad': tr('平板'),
  'window': tr('窗口'),
};

Map<String, String> get availableDisplayModes => {
  for (final MapEntry(:key, :value) in displayModes.entries)
    if (desktopPlatform || key != 'window') key: value,
};

String platformDisplayMode(String mode) =>
    mode == 'window' && !desktopPlatform ? 'pad' : mode;

String _languageLabel(String key) =>
    key == 'system' ? tr(appLanguages[key]!) : appLanguages[key]!;

class AppearanceSettings extends StatelessWidget {
  const AppearanceSettings({super.key, required this.store});
  final LocalStore store;

  @override
  Widget build(BuildContext context) {
    // 电视包或电视设备固定电视界面：切走后遥控失效又切不回来。
    final televisionLocked =
        isTelevisionFlavor || AppScope.of(context).deviceTelevision;
    return Column(
      spacing: 12,
      children: [
        GroupCard(
          children: [
            SettingsTile(
              icon: Icons.language_rounded,
              title: tr('语言'),
              value: _languageLabel(store.language),
              onTap: () async {
                final selection = await showOptionDialog(
                  context,
                  title: tr('语言'),
                  options: {
                    for (final key in appLanguages.keys)
                      key: _languageLabel(key),
                  },
                  selected: store.language,
                );
                if (selection != null && context.mounted) {
                  await saveSetting(
                    context,
                    () => store.setLanguage(selection),
                  );
                }
              },
            ),
            if (englishActive && ContentTranslation.supported) ...[
              const Divider(indent: 64, endIndent: 16),
              TranslationTile(store: store),
            ],
          ],
        ),
        SectionHeader(
          title: tr('首页与海报'),
          padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
        ),
        GroupCard(
          children: [
            SettingsTile(
              icon: Icons.trending_up_rounded,
              title: tr('TMDB 每周趋势'),
              subtitle: store.tmdbApiKey.isEmpty
                  ? tr('填入 TMDB API key 后，首页显示每周趋势与评分徽章')
                  : tr('已填写 API key，首页显示每周趋势；点开可修改或清空'),
              onTap: () => _editTmdbKey(context),
            ),
            const Divider(indent: 64, endIndent: 16),
            // 全形态（含 TV）都显示：发现页横幅在 TV 首页同样
            // 生效，开关必须遥控可达，不能只进搜索索引。
            SwitchTile(
              title: tr('发现页显示横幅卡片'),
              subtitle: tr('关闭后发现页顶部不显示推荐横幅与继续观看大卡片，海报直接排列表'),
              value: store.exploreBanner,
              onChanged: (value) =>
                  saveSetting(context, () => store.setExploreBanner(value)),
            ),
            const Divider(indent: 64, endIndent: 16),
            if (!AppScope.of(context).television) ...[
              // PC 照 TV 六入口历史独立侧栏，此开关在该形态
              // 不生效，藏掉不留死开关；
              // 手机/平板/旧 PC 形态照常。
              if (!AppScope.pcTvLayoutOf(context)) ...[
                SwitchTile(
                  title: tr('在主页导航显示历史'),
                  subtitle: tr('关闭后仍可在「我的」里打开观看记录'),
                  value: store.historyTab,
                  onChanged: (value) =>
                      saveSetting(context, () => store.setHistoryTab(value)),
                ),
                const Divider(indent: 64, endIndent: 16),
              ],
              SwitchTile(
                title: tr('在主页显示模糊封面按钮'),
                subtitle: tr('首页顶栏显示眼睛按钮，点一下模糊封面，再点恢复'),
                value: store.blurCoversButton,
                onChanged: (value) => saveSetting(
                  context,
                  () => store.setBlurCoversButton(value),
                ),
              ),
              const Divider(indent: 64, endIndent: 16),
              SwitchTile(
                title: tr('模糊所有界面的封面'),
                subtitle: store.blurCoversButton
                    ? tr('关闭后只模糊发现页的封面')
                    : tr('需先打开在主页显示模糊封面按钮'),
                value: store.blurCoversButton && store.blurAllCovers,
                onChanged: store.blurCoversButton
                    ? (value) => saveSetting(
                        context,
                        () => store.setBlurAllCovers(value),
                      )
                    : null,
              ),
              const Divider(indent: 64, endIndent: 16),
              SettingsTile(
                title: tr('开屏自动模糊封面'),
                subtitle: store.blurCoversButton
                    ? coverBlurLaunchModes[store.blurCoversLaunch]!
                    : tr('需先打开在主页显示模糊封面按钮'),
                enabled: store.blurCoversButton,
                onTap: store.blurCoversButton
                    ? () async {
                        final selection = await showOptionDialog(
                          context,
                          title: tr('开屏自动模糊封面'),
                          options: coverBlurLaunchModes,
                          selected: store.blurCoversLaunch,
                        );
                        if (selection != null && context.mounted) {
                          await saveSetting(
                            context,
                            () => store.setBlurCoversLaunch(selection),
                          );
                        }
                      }
                    : null,
              ),
            ],
            if (AppScope.of(context).television) ...[
              _TvDetailBlurTile(store: store),
              const Divider(indent: 64, endIndent: 16),
              SwitchTile(
                title: tr('搜索用字母键盘'),
                subtitle: tr('开启后按确认键弹出字母键盘，可按拼音首字母搜；关闭时使用系统输入法'),
                value: store.televisionKeyboard,
                onChanged: (value) => saveSetting(
                  context,
                  () => store.setTelevisionKeyboard(value),
                ),
              ),
            ],
          ],
        ),
        GroupCard(
          children: [
            // PC A 方案保险开关：仅窗口形态显示（新版照 TV
            // 与旧版都能切回）；手机/平板/电视不出现。
            if (AppScope.formFactorOf(context) == FormFactor.window) ...[
              SwitchTile(
                icon: Icons.desktop_windows_rounded,
                title: tr('旧 PC 形态'),
                subtitle: tr('开启后电脑端回到旧版宽侧栏界面，关闭恢复电视同款版式；切换后立即生效。此开关只保留一个版本'),
                value: store.pcLegacyLayout,
                onChanged: (value) =>
                    saveSetting(context, () => store.setPcLegacyLayout(value)),
              ),
              const Divider(indent: 64, endIndent: 16),
            ],
            SettingsTile(
              icon: Icons.devices_rounded,
              title: tr('界面模式'),
              subtitle: televisionLocked ? tr('电视版固定使用电视界面') : null,
              value:
                  displayModes[televisionLocked
                      ? 'television'
                      : platformDisplayMode(store.displayMode)],
              onTap: televisionLocked
                  ? null
                  : () async {
                      final selection = await showOptionDialog(
                        context,
                        title: tr('界面模式'),
                        options: availableDisplayModes,
                        selected: platformDisplayMode(store.displayMode),
                      );
                      if (selection != null && context.mounted) {
                        await saveSetting(
                          context,
                          () => store.setDisplayMode(selection),
                        );
                      }
                    },
            ),
          ],
        ),
      ],
    );
  }
}

extension _TmdbKeyEdit on AppearanceSettings {
  Future<void> _editTmdbKey(BuildContext context) async {
    final controller = TextEditingController(text: store.tmdbApiKey);
    final saved = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('TMDB API key')),
        content: SizedBox(
          width: 420,
          child: FormTextField(
            controller: controller,
            autofocus: true,
            ascii: true,
            onSubmitted: (value) => Navigator.pop(dialogContext, value),
            decoration: InputDecoration(
              hintText: tr('粘贴 TMDB API key 或读访问令牌'),
              // 长令牌 PC/手机可见粘贴钮（310）；TV 不进小钮。
              suffixIcon: AppScope.of(context).television
                  ? null
                  : PasteSuffixButton(controller: controller),
              helperText: tr('在 themoviedb.org 免费申请；清空后首页恢复现有榜单'),
              helperMaxLines: 2,
            ),
          ),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(dialogContext, controller.text),
              child: Text(tr('保存')),
            ),
          ),
        ],
      ),
    );
    controller.dispose();
    if (saved == null || !context.mounted) return;
    final key = saved.trim();
    await saveSetting(context, () => store.setTmdbApiKey(key));
    if (!context.mounted) return;
    if (key.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('已清空 TMDB API key'))));
      return;
    }
    try {
      final trends = await TmdbService().trendingWeek(key, force: true);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('TMDB 已连接，本周趋势 {0} 部', [trends.length]))),
      );
    } catch (failure) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('$failure')));
    }
  }
}

class _TvDetailBlurTile extends StatefulWidget {
  const _TvDetailBlurTile({required this.store});
  final LocalStore store;

  @override
  State<_TvDetailBlurTile> createState() => _TvDetailBlurTileState();
}

class _TvDetailBlurTileState extends State<_TvDetailBlurTile> {
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    // 步进 4（divisions 20）：0/4/…/36/…/80，默认值 36 正好
    // 落在格点上；旧版步进 5 存下的 35 等值吸附到最近格点显示，
    // 遥控左右键一格一格走不会跳过/够不到默认值。脏值（NaN）
    // 按默认 36，Slider 拿到 NaN 会直接断言崩。
    final stored = widget.store.tvDetailBlur;
    final snapped = stored.isFinite
        ? (stored.clamp(0, 80) / 4).round() * 4.0
        : 36.0;
    final value = _dragging ?? snapped;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  tr('TV 详情背景虚化'),
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                value <= 0 ? tr('不虚化') : '${value.round()}',
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          Text(
            tr('数值越大背景越糊，0 为不虚化；默认 36'),
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          // 焦点环外扩 3px，滑杆紧贴说明文字时环压字（豆包
          // 二轮 P2）：留 10px 间距，环与文字不重叠。
          const SizedBox(height: 10),
          FocusRing(
            radius: 12,
            child: SliderFocusEscape(
              child: Slider(
                value: value.clamp(0, 80),
                min: 0,
                max: 80,
                divisions: 20,
                label: '${value.round()}',
                onChanged: (next) => setState(() => _dragging = next),
                onChangeEnd: (next) {
                  setState(() => _dragging = null);
                  saveSetting(
                    context,
                    () => widget.store.setTvDetailBlur(next),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}
