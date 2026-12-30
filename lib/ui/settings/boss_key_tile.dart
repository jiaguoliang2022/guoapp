import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../boss_key.dart';
import '../widgets/focus_ring.dart';
import '../widgets/group_card.dart';
import 'settings_rows.dart';

class BossKeyTile extends StatelessWidget {
  const BossKeyTile({super.key});

  Future<void> _choose(BuildContext context) async {
    await suspendDesktopHotKeys();
    try {
      final choice = await showDialog<({BossKey? key})>(
        context: context,
        builder: (context) => _HotKeyDialog(
          title: tr('老板键'),
          current: bossKey.value,
        ),
      );
      if (choice != null && context.mounted) {
        await saveSetting(context, () => setBossKey(choice.key));
      }
    } finally {
      await resumeDesktopHotKeys();
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([bossKey, bossKeyEnabled]),
    builder: (context, _) {
      final value = bossKey.value;
      return SettingsTile(
        title: tr('老板键'),
        subtitle: value != null && !bossKeyEnabled.value
            ? tr('已关闭，可用下方开关重新开启')
            : tr('在任何程序里按下快捷键，隐藏或恢复窗口，隐藏时暂停播放'),
        value: value?.label ?? tr('未设置'),
        onTap: () => _choose(context),
      );
    },
  );
}

class BossKeySwitchTile extends StatelessWidget {
  const BossKeySwitchTile({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([bossKey, bossKeyEnabled]),
    builder: (context, _) {
      final value = bossKey.value;
      return SwitchTile(
        title: tr('启用老板键'),
        subtitle: value == null
            ? tr('先点上方「老板键」设置快捷键，再开启')
            : tr('全局快捷键：{0}，按下后隐藏或恢复窗口并暂停播放', [value.label]),
        value: value != null && bossKeyEnabled.value,
        onChanged: value == null
            ? null
            : (enabled) =>
                  saveSetting(context, () => setBossKeyEnabled(enabled)),
      );
    },
  );
}

class WindowMaximizeKeyTile extends StatelessWidget {
  const WindowMaximizeKeyTile({super.key});

  Future<void> _choose(BuildContext context) async {
    await suspendDesktopHotKeys();
    try {
      final choice = await showDialog<({BossKey? key})>(
        context: context,
        builder: (context) => _HotKeyDialog(
          title: tr('最大化 / 向下还原'),
          current: windowMaximizeKey.value,
        ),
      );
      if (choice != null && context.mounted) {
        await saveSetting(context, () => setWindowMaximizeKey(choice.key));
      }
    } finally {
      await resumeDesktopHotKeys();
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([windowMaximizeKey, windowMaximizeKeyEnabled]),
    builder: (context, _) {
      final value = windowMaximizeKey.value;
      return SettingsTile(
        title: tr('最大化 / 向下还原'),
        subtitle: value != null && !windowMaximizeKeyEnabled.value
            ? tr('已关闭，可用下方开关重新开启')
            : tr('仅在糖果窗口处于活动状态时，按下快捷键切换最大化与还原'),
        value: value?.label ?? tr('未设置'),
        onTap: () => _choose(context),
      );
    },
  );
}

class WindowMaximizeKeySwitchTile extends StatelessWidget {
  const WindowMaximizeKeySwitchTile({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([windowMaximizeKey, windowMaximizeKeyEnabled]),
    builder: (context, _) {
      final value = windowMaximizeKey.value;
      return SwitchTile(
        title: tr('启用窗口最大化快捷键'),
        subtitle: value == null
            ? tr('先设置上方「最大化 / 向下还原」快捷键，再开启')
            : tr('窗口快捷键：{0}，仅在糖果窗口处于活动状态时生效', [value.label]),
        value: value != null && windowMaximizeKeyEnabled.value,
        onChanged: value == null
            ? null
            : (enabled) => saveSetting(
                context,
                () => setWindowMaximizeKeyEnabled(enabled),
              ),
      );
    },
  );
}

class _HotKeyDialog extends StatefulWidget {
  const _HotKeyDialog({required this.title, required this.current});

  final String title;
  final BossKey? current;

  @override
  State<_HotKeyDialog> createState() => _HotKeyDialogState();
}

class _HotKeyDialogState extends State<_HotKeyDialog> {
  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    final value = BossKey.fromEvent(event);
    if (value == null) return KeyEventResult.ignored;
    Navigator.pop(context, (key: value));
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final current = widget.current;
    return Focus(
      autofocus: true,
      onKeyEvent: _onKey,
      child: AlertDialog(
        title: Text(widget.title),
        content: Text(
          [
            tr('按下新的快捷键：字母、数字或 F1~F12，可搭配修饰键。'),
            if (current != null) tr('当前：{0}', [current.label]),
          ].join('\n'),
        ),
        actions: [
          if (current != null)
            FocusRing(
              radius: 20,
              child: TextButton(
                onPressed: () => Navigator.pop(context, (key: null)),
                child: Text(tr('清除')),
              ),
            ),
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(tr('取消')),
            ),
          ),
        ],
      ),
    );
  }
}
