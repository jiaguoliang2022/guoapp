import 'package:duanju_app/ui/settings/settings_sections.dart';
import 'package:flutter_test/flutter_test.dart';

/// 307：模块入口进设置侧栏——PC/TV/手机都找得到，
/// 不再只藏在「我的」管理员瓷砖里。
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
}
