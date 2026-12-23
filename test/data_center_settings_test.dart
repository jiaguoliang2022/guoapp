import 'package:duanju_app/remote/scan_push_page.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/settings/settings_page.dart';
import 'package:duanju_app/ui/settings/settings_sections.dart';
import 'package:duanju_app/ui/widgets/form_text_field.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 309 路 F：设置常用前置、高级折叠；备份恢复 + WebDAV
/// 同步 + 6 位换机码 + 扫码推送合成数据中心一页。
Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 220));
  await tester.pump();
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await _pump(tester);
}

/// 顺序无关地逐格下键到高级展开行（组序调整不脆断）：
/// 每键焦点必须移动、至多 15 键到达。
Future<void> _downToAdvancedToggle(WidgetTester tester) async {
  for (var i = 0; i < 15; i++) {
    if (_focusedWithinKey('settings-advanced-toggle')) return;
    final before = FocusManager.instance.primaryFocus;
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(
      FocusManager.instance.primaryFocus,
      isNot(same(before)),
      reason: '下键逐格移动不吞键',
    );
  }
  expect(_focusedWithinKey('settings-advanced-toggle'), isTrue);
}

bool _focusedWithinKey(String name) {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  var found = false;
  context.visitAncestorElements((element) {
    if (element.widget.key == ValueKey(name)) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}

Future<void> _open(
  WidgetTester tester, {
  FormFactor formFactor = FormFactor.television,
  Size size = const Size(1280, 720),
  SettingsGroup? initialGroup,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final store = await openStore();
  await tester.pumpWidget(
    AppScope(
      repository: FakeRepository(),
      formFactor: formFactor,
      child: MaterialApp(
        theme: ThemeData.dark(),
        home: SettingsPage(store: store, initialGroup: initialGroup),
      ),
    ),
  );
  await _pump(tester);
  await _pump(tester);
}

void main() {
  test('分组顺序常用前置、高级折叠层，数据中心搜索四入口齐', () {
    expect(SettingsGroup.values.map((g) => g.label), [
      '播放',
      '外观',
      '模块',
      '数据中心',
      '下载',
      '弹幕',
      '用户',
      '存储',
      '网络与代理',
      '控制',
      '高级',
      '关于',
    ]);
    final byTitle = {for (final e in settingsSearchIndex) e.title: e};
    for (final title in ['数据中心', '导出与恢复备份', 'WebDAV 云同步', '换机迁移', '扫码推送']) {
      final entry = byTitle[title];
      expect(entry, isNotNull, reason: '搜索索引有「$title」');
      expect(entry!.group, SettingsGroup.backup, reason: '「$title」落数据中心');
      expect(
        settingsSearchEntryVisible(entry, television: true, pcTvLayout: true),
        isTrue,
        reason: '「$title」TV/PC 可搜',
      );
    }
    // 旧习惯搜「备份」能找到数据中心，不死路。
    expect(byTitle['数据中心']!.keywords, contains('备份'));
  });

  testWidgets('TV 设置：高级默认折叠，六键展开逐格可达、收起不悬空', (tester) async {
    await _open(tester);
    // 常用组在列、高级组折叠不露、展开行在列。
    for (final name in ['playback', 'appearance', 'modules', 'backup']) {
      expect(
        find.byKey(ValueKey('settings-$name')),
        findsOneWidget,
        reason: '常用组 $name 前置可见',
      );
    }
    for (final name in ['storage', 'proxy', 'advanced', 'about']) {
      expect(
        find.byKey(ValueKey('settings-$name')),
        findsNothing,
        reason: '高级组 $name 默认折叠',
      );
    }
    expect(
      find.byKey(const ValueKey('settings-advanced-toggle')),
      findsOneWidget,
    );
    await _downToAdvancedToggle(tester);
    expect(
      _focusedWithinKey('settings-advanced-toggle'),
      isTrue,
      reason: '下键逐格落展开行',
    );
    // OK 展开：高级组进列，下键逐格可达存储/网络与代理。
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.byKey(const ValueKey('settings-storage')), findsOneWidget);
    // 关于在左栏末行、720p 下可能未构建（懒列表），展开
    // 与否以首个高级组存储进列为准，逐格下键可达全组。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_focusedWithinKey('settings-storage'), isTrue);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_focusedWithinKey('settings-proxy'), isTrue);
    // 上回展开行，OK 收起：高级组退列，焦点停展开行不悬空，
    // 再下绕回搜索框（链闭环）。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_focusedWithinKey('settings-advanced-toggle'), isTrue);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.byKey(const ValueKey('settings-storage')), findsNothing);
    expect(
      _focusedWithinKey('settings-advanced-toggle'),
      isTrue,
      reason: '收起后焦点仍在展开行',
    );
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<FormTextField>(),
      isNotNull,
      reason: '折叠态展开行下键绕回搜索框',
    );
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('TV 数据中心一页聚合备份/同步/换机/扫码，扫码行 OK 打开', (tester) async {
    await _open(tester);
    await tester.tap(find.byKey(const ValueKey('settings-backup')));
    await _pump(tester);
    await _pump(tester);
    for (final title in ['导出备份', '恢复备份', 'WebDAV 云同步', '换机迁移', '扫码推送']) {
      expect(find.text(title), findsWidgets, reason: '数据中心有「$title」');
    }
    for (final header in ['备份与恢复', '同步与换机', '手机与电视互传']) {
      expect(find.text(header), findsOneWidget, reason: '数据中心分段「$header」');
    }
    // 扫码行六键可达：滚入落焦 OK 打开扫码页，返回回设置。
    final tile = find.text('扫码推送').last;
    await tester.ensureVisible(tile);
    await _pump(tester);
    Focus.of(tester.element(tile)).requestFocus();
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    expect(find.byType(ScanPushPage), findsOneWidget);
    Navigator.of(tester.element(find.byType(ScanPushPage))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));
    await _pump(tester);
    expect(find.byType(SettingsPage), findsOneWidget);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('TV 搜索高级项直达自动展开折叠层', (tester) async {
    await _open(tester);
    expect(find.byKey(const ValueKey('settings-advanced')), findsNothing);
    final field = tester.widget<FormTextField>(find.byType(FormTextField));
    field.onChanged!('重置设置');
    await _pump(tester);
    expect(find.text('重置设置'), findsWidgets, reason: '搜索命中高级项');
    // 左栏链上键落末结果行，右键进高级组详情并自动展开。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await _pump(tester);
    expect(find.text('重置播放设置'), findsWidgets, reason: '直达高级组详情');
    // 高级组行在左栏下部、搜索结果占位时懒列表未构建；
    // 以展开行箭头翻转为收起向证明折叠层已自动展开。
    expect(
      find.byIcon(Icons.expand_less_rounded),
      findsOneWidget,
      reason: '高级折叠层已自动展开',
    );
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('手机设置：常用前置、高级折叠展开，数据中心一页聚合', (tester) async {
    await _open(
      tester,
      formFactor: FormFactor.phone,
      size: const Size(420, 900),
    );
    expect(find.text('数据中心'), findsWidgets, reason: '手机常用组含数据中心');
    expect(find.text('高级设置'), findsOneWidget);
    expect(find.text('关于'), findsNothing, reason: '高级组默认折叠');
    await tester.tap(find.text('高级设置'));
    await _pump(tester);
    await tester.scrollUntilVisible(
      find.text('关于').first,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await _pump(tester);
    expect(find.text('关于'), findsWidgets, reason: '展开后高级组可达');
    // 回顶部进数据中心，四件事一页齐。
    await tester.scrollUntilVisible(
      find.text('数据中心').first,
      -200,
      scrollable: find.byType(Scrollable).first,
    );
    await _pump(tester);
    await tester.tap(find.text('数据中心').first);
    await _pump(tester);
    await _pump(tester);
    for (final title in ['导出备份', '恢复备份', 'WebDAV 云同步', '换机迁移', '扫码推送']) {
      expect(find.text(title), findsWidgets, reason: '手机数据中心有「$title」');
    }
  }, timeout: const Timeout(Duration(seconds: 90)));
}
