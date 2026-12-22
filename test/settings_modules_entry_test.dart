import 'package:duanju_app/ui/settings/settings_sections.dart';
import 'package:flutter_test/flutter_test.dart';

/// 307 模块入口进设置侧栏；308「我的」全部并入设置——
/// 原瓷砖入口逐项有分组落点且搜索可达，入口不丢。
void main() {
  test('设置分组含模块且三形态可见，位于存储之后', () {
    expect(SettingsGroup.values, contains(SettingsGroup.modules));
    expect(SettingsGroup.modules.visibleFor(television: true), isTrue);
    expect(SettingsGroup.modules.visibleFor(television: false), isTrue);
    expect(SettingsGroup.modules.label, '模块');
    final order = SettingsGroup.values;
    expect(
      order.indexOf(SettingsGroup.modules),
      order.indexOf(SettingsGroup.storage) + 1,
    );
  });

  test('设置搜索能搜到模块管理并直达模块组', () {
    final entries = settingsSearchIndex.where(
      (entry) => entry.group == SettingsGroup.modules,
    );
    expect(entries, isNotEmpty);
    expect(entries.first.title, '模块管理');
    expect(entries.first.keywords, contains('热加载'));
  });

  test('308 原我的入口搜索索引齐全且分组落点正确', () {
    final byTitle = {for (final e in settingsSearchIndex) e.title: e};
    const expected = <String, SettingsGroup>{
      '听歌': SettingsGroup.playback,
      '听剧': SettingsGroup.playback,
      '扫码推送': SettingsGroup.backup,
      '预约': SettingsGroup.about,
      '观看统计': SettingsGroup.advanced,
      '切换用户': SettingsGroup.users,
      '模块管理': SettingsGroup.modules,
    };
    for (final entry in expected.entries) {
      final found = byTitle[entry.key];
      expect(found, isNotNull, reason: '搜索索引有「${entry.key}」');
      expect(found!.group, entry.value, reason: '「${entry.key}」落点分组');
      // TV/PC 形态下搜得到（不被形态过滤藏掉）。
      expect(
        settingsSearchEntryVisible(found, television: true, pcTvLayout: true),
        isTrue,
        reason: '「${entry.key}」TV/PC 可搜',
      );
    }
    // 搜「我的」能找到切换用户（旧入口习惯不死路）。
    expect(byTitle['切换用户']!.keywords, contains('我的'));
  });
}
