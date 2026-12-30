import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../desktop_player_bindings.dart';
import '../../local_store.dart';
import '../../mini_edge_snap.dart';
import '../player/player_input.dart';
import '../widgets/focus_ring.dart';
import '../widgets/group_card.dart';
import '../v3/v3_tokens.dart';
import 'boss_key_tile.dart';
import 'settings_rows.dart';

class PlayerBindingsSettings extends StatelessWidget {
  const PlayerBindingsSettings({super.key, required this.store});
  final LocalStore store;

  Future<void> _choose(BuildContext context, PlayerInputAction action) async {
    final initial = store.playbackPreferences.desktopBindings;
    final choice = await showDialog<List<PlayerInputBinding?>>(
      context: context,
      builder: (_) => _InputDialog(action: action, bindings: initial),
    );
    if (choice == null || !context.mounted) return;
    final preferences = store.playbackPreferences;
    final current = preferences.desktopBindings;
    for (var i = 0; i < 2; i++) {
      final item = choice[i];
      if (item == null) continue;
      if (!item.allowedFor(action)) return;
      final owner = current.conflict(item, action);
      if (owner != null && owner != action) return;
    }
    var next = current.setSlot(action, 0, choice[0]);
    next = next.setSlot(action, 1, choice[1]);
    await saveSetting(
      context,
      () => store.updatePlaybackPreferences(
        (p) => p.copyWith(desktopBindings: next),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: store,
    builder: (context, _) {
      final bindings = store.playbackPreferences.desktopBindings;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          if (Platform.isWindows || Platform.isMacOS)
            SettingsCard(
              children: [
                const BossKeyTile(),
                const BossKeySwitchTile(),
                const WindowMaximizeKeyTile(),
                const WindowMaximizeKeySwitchTile(),
                if (Platform.isWindows)
                  ValueListenableBuilder(
                    valueListenable: miniEdgeSnap,
                    builder: (context, enabled, _) => SwitchTile(
                      title: tr('小窗贴边隐藏'),
                      subtitle: tr('小窗拖到屏幕边缘时自动收起，鼠标移到边缘展开'),
                      value: enabled,
                      onChanged: (value) =>
                          saveSetting(context, () => setMiniEdgeSnap(value)),
                    ),
                  ),
                if (Platform.isWindows)
                  ListenableBuilder(
                    listenable: Listenable.merge([miniEdgeSnap, miniEdgePause]),
                    builder: (context, _) => SwitchTile(
                      title: tr('贴边自动暂停'),
                      subtitle: miniEdgeSnap.value
                          ? tr('小窗贴边收起时暂停播放，展开后继续')
                          : tr('需先打开小窗贴边隐藏'),
                      // 显示有效值：贴边关时即使存的是开，也显示关。
                      value: miniEdgeSnap.value && miniEdgePause.value,
                      onChanged: miniEdgeSnap.value
                          ? (value) => saveSetting(
                              context,
                              () => setMiniEdgePause(value),
                            )
                          : null,
                    ),
                  ),
              ],
            ),
          // 快捷键表：上卡是可自定义的播放器键位（点按改绑，
          // 自定义优先于默认），下卡是固定快捷键。
          SettingsCard(
            children: [
              for (final action in PlayerInputAction.values)
                SettingsTile(
                  title: action.label,
                  value: () {
                    final labels = [
                      ...bindings.labels(action),
                      // F 全屏兜底只在全屏未自定义时生效，表里明示。
                      if (action == PlayerInputAction.fullscreen &&
                          !bindings.isCustomized(action))
                        'F',
                    ];
                    return labels.isEmpty ? tr('未绑定') : labels.join(tr('、'));
                  }(),
                  onTap: () => _choose(context, action),
                ),
            ],
          ),
          SettingsCard(
            children: [
              SettingsTile(
                title: tr('搜索'),
                value: 'Ctrl+K',
                subtitle: tr('打开搜索（Ctrl+F 同样可用；详情/播放中不抢键）'),
              ),
              SettingsTile(
                title: tr('返回上一页'),
                value: 'Esc',
                subtitle: tr('播放时先关面板/退全屏，再退页'),
              ),
              // 315：新 PC 形态无展开钮/Ctrl+B；旧保险形态
              // 展开决定汉字显隐，保留其快捷键说明。
              if (store.pcLegacyLayout)
                SettingsTile(title: tr('展开 / 收起侧栏'), value: 'Ctrl+B'),
              // 快捷键表按形态口径：新版六入口 Ctrl+1~6，
              // 旧 PC 形态 Ctrl+1~4 切 tab
              // （历史 tab 关时只有 3 个）。
              if (store.pcLegacyLayout)
                SettingsTile(
                  title: tr('切换页面'),
                  value:
                      'Ctrl+1~${[if (store.canBrowse) 1, 1, if (store.historyTab) 1, 1].length}',
                  subtitle: tr('旧 PC 形态：首页 / 追剧 / 历史 / 我的（详情/播放中不抢键）'),
                )
              else
                SettingsTile(
                  title: tr('切换页面'),
                  value: 'Ctrl+1~6',
                  subtitle: tr('发现 / 推荐 / 追剧 / 历史 / 下载 / 设置（详情/播放中不抢键）'),
                ),
            ],
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: BusyButton(
              outlined: true,
              busy: bindings.isDefault,
              onPressed: () => saveSetting(
                context,
                () => store.updatePlaybackPreferences(
                  (p) => p.copyWith(
                    desktopBindings: const DesktopPlayerBindings(),
                  ),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 8,
                children: [
                  const Icon(Icons.restore_rounded),
                  Text(tr('恢复播放器默认操作')),
                ],
              ),
            ),
          ),
        ],
      );
    },
  );
}

class _InputDialog extends StatefulWidget {
  const _InputDialog({required this.action, required this.bindings});
  final PlayerInputAction action;
  final DesktopPlayerBindings bindings;

  @override
  State<_InputDialog> createState() => _InputDialogState();
}

class _InputDialogState extends State<_InputDialog> {
  final _focus = FocusNode(debugLabel: 'shortcutCapture');
  late DesktopPlayerBindings _draft = widget.bindings;
  late int _active = _initialSlot();
  String? _detected;
  String? _error;
  bool _changed = false;

  int _initialSlot() {
    final slots = widget.bindings.slots(widget.action);
    return slots[0] == null
        ? 0
        : slots[1] == null
        ? 1
        : 0;
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _record(PlayerInputBinding input) {
    // 系统快捷键（Ctrl+1~6/K/F/B）已被壳层占用：绑给播放
    // 功能会在非播放页被壳层抢走、成半死键，录入时直接
    // 拒绝并说明（老存档已绑的在播放页仍可用，壳层在
    // 详情/播放层不抢键，见 app_shell 门控）。
    final key = input.key;
    if (key != null &&
        key.control &&
        !key.alt &&
        !key.meta &&
        {
          LogicalKeyboardKey.digit1,
          LogicalKeyboardKey.digit2,
          LogicalKeyboardKey.digit3,
          LogicalKeyboardKey.digit4,
          LogicalKeyboardKey.digit5,
          LogicalKeyboardKey.digit6,
          LogicalKeyboardKey.keyK,
          LogicalKeyboardKey.keyF,
          LogicalKeyboardKey.keyB,
        }.contains(key.key)) {
      setState(() {
        _detected = input.label;
        _error = tr('该组合已被系统快捷键占用（切换页面/搜索/侧栏），请换一个');
      });
      return;
    }
    if (!input.allowedFor(widget.action)) {
      setState(() {
        _detected = input.label;
        _error = tr('全屏仅支持按键或鼠标侧键，请重新录入');
      });
      return;
    }
    final conflict = _draft.conflict(input, widget.action, slot: _active);
    setState(() {
      _detected = input.label;
      _error = conflict == null
          ? null
          : conflict == widget.action
          ? tr('该功能另一键位已使用此输入')
          : tr('已用于“{0}”，请先移除该功能的绑定或选择其他输入', [conflict.label]);
      if (conflict == null) {
        _draft = _draft.setSlot(widget.action, _active, input);
        _changed = true;
      }
    });
  }

  KeyEventResult _captureKey(FocusNode _, KeyEvent event) {
    if (!_focus.hasPrimaryFocus) return KeyEventResult.ignored;
    if (event is KeyRepeatEvent) return KeyEventResult.handled;
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.escape ||
        event.logicalKey == LogicalKeyboardKey.tab) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    final binding = PlayerKeyBinding(
      event.logicalKey,
      control: keyboard.isControlPressed,
      alt: keyboard.isAltPressed,
      shift: keyboard.isShiftPressed,
      meta: keyboard.isMetaPressed,
    );
    if (binding.assignable) _record(PlayerInputBinding.key(binding));
    return KeyEventResult.handled;
  }

  void _captureWheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || event.scrollDelta.dy == 0) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      _focus.requestFocus();
      _record(
        PlayerInputBinding.pointer(
          event.scrollDelta.dy < 0
              ? PlayerPointerInput.wheelUp
              : PlayerPointerInput.wheelDown,
        ),
      );
    });
  }

  void _capturePointerDown(PointerDownEvent event) {
    final input = PlayerPointerInput.fromButtons(event.buttons);
    if (input == null) return;
    PlayerPointerClaim.claim(event);
    _focus.requestFocus();
    _record(PlayerInputBinding.pointer(input));
  }

  void _selectSlot(int index) {
    setState(() {
      _active = index;
      _error = null;
      _detected = null;
    });
    _focus.requestFocus();
  }

  void _clearSlot(int index) {
    setState(() {
      _draft = _draft.setSlot(widget.action, index, null);
      _active = index;
      _error = null;
      _detected = null;
      _changed = true;
    });
    _focus.requestFocus();
  }

  void _reset() {
    final conflict = _draft.resetConflict(widget.action);
    if (conflict != null) {
      setState(() {
        _error = tr('默认输入已用于“{0}”，请先移除该功能的绑定', [conflict.label]);
      });
      return;
    }
    setState(() {
      _draft = _draft.resetAction(widget.action);
      _error = null;
      _detected = null;
      _changed = true;
    });
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final slots = _draft.slots(widget.action);
    final colors = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(tr('设置{0}', [widget.action.label])),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(tr('选择键位后，在下方录入区域按键、滚动鼠标或按鼠标中键/侧键，支持组合键。')),
              const SizedBox(height: 12),
              Row(
                spacing: 8,
                children: [
                  for (var i = 0; i < 2; i++)
                    Expanded(
                      child: _SlotCard(
                        title: tr('键位 {0}', [i + 1]),
                        label: slots[i]?.label ?? tr('未绑定'),
                        selected: _active == i,
                        onSelect: () => _selectSlot(i),
                        onClear: slots[i] == null ? null : () => _clearSlot(i),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              KeyboardControls(
                child: Focus(
                  focusNode: _focus,
                  autofocus: true,
                  onKeyEvent: _captureKey,
                  child: Listener(
                    key: const ValueKey('shortcut-input-capture'),
                    behavior: HitTestBehavior.opaque,
                    onPointerSignal: _captureWheel,
                    onPointerDown: _capturePointerDown,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _focus.requestFocus,
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: glassDarkOf(context)
                              ? V3.glassCard
                              : colors.surfaceContainerHigh,
                          border: Border.all(
                            color: glassDarkOf(context)
                                ? V3.glassCardBorder
                                : colors.outline,
                          ),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Text(
                          _detected == null
                              ? tr('正在录入键位 {0}：请按下按键、滚动鼠标或按鼠标侧键…', [
                                  _active + 1,
                                ])
                              : tr('已检测（键位 {0}）：{1}', [_active + 1, _detected]),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(_error!, style: TextStyle(color: colors.error)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: _reset, child: Text(tr('恢复默认'))),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('取消')),
        ),
        BusyButton(
          busy: !_changed || _error != null,
          onPressed: () => Navigator.pop(context, _draft.slots(widget.action)),
          child: Text(tr('保存')),
        ),
      ],
    );
  }
}

class _SlotCard extends StatelessWidget {
  const _SlotCard({
    required this.title,
    required this.label,
    required this.selected,
    required this.onSelect,
    this.onClear,
  });
  final String title;
  final String label;
  final bool selected;
  final VoidCallback onSelect;
  final VoidCallback? onClear;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = glassDarkOf(context);
    return Material(
      // 选中键位槽 = 白底黑字；未选 = 玻璃。点击真实切换录入槽位。
      color: selected
          ? (dark ? V3.pillWhite : colors.onSurface)
          : (dark ? V3.glassCard : colors.surfaceContainerHigh),
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        onTap: onSelect,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
          decoration: BoxDecoration(
            border: Border.all(
              color: selected
                  ? Colors.transparent
                  : (dark ? V3.glassCardBorder : colors.outlineVariant),
            ),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: selected
                            ? (dark ? V3.onPillWhite : colors.surface)
                                  .withValues(alpha: 0.65)
                            : colors.onSurfaceVariant,
                      ),
                    ),
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: selected
                            ? (dark ? V3.onPillWhite : colors.surface)
                            : null,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              if (onClear != null)
                IconButton(
                  icon: const Icon(Icons.close_rounded, size: 18),
                  tooltip: tr('清除'),
                  visualDensity: VisualDensity.compact,
                  onPressed: onClear,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
