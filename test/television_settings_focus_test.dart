import 'dart:async';

import 'package:duanju_app/resource_settings.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/settings/settings_page.dart';
import 'package:duanju_app/ui/settings/settings_rows.dart';
import 'package:duanju_app/ui/widgets/form_text_field.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 保存门控：complete 前 editor.saving 一直为 true，
/// 验证保存中控件不禁用掉焦（287 设置审计 P0）。
class _GatedSaveRepository extends FakeRepository {
  final gate = Completer<void>();

  @override
  Future<ResourceSettings> saveResourceSettings(
    ResourceSettings settings,
  ) async {
    await gate.future;
    return super.saveResourceSettings(settings);
  }
}

Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 220));
  await tester.pump();
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await _pump(tester);
}

/// 顺序无关地逐格下键到高级展开行（组序调整不脆断）。
Future<void> _downToAdvancedToggle(WidgetTester tester) async {
  for (var i = 0; i < 15; i++) {
    if (_groupFocused(tester, 'advanced-toggle')) return;
    final before = FocusManager.instance.primaryFocus;
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(FocusManager.instance.primaryFocus, isNot(same(before)));
  }
  expect(_groupFocused(tester, 'advanced-toggle'), isTrue);
}

bool _groupFocused(WidgetTester tester, String name) {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  var found = false;
  context.visitAncestorElements((element) {
    if (element.widget.key == ValueKey('settings-$name')) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}

Future<FakeRepository> _openSettings(
  WidgetTester tester, {
  FakeRepository? repository,
  FormFactor formFactor = FormFactor.television,
}) async {
  tester.view.physicalSize = const Size(1280, 720);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final store = await openStore();
  final repo = repository ?? FakeRepository();
  await tester.pumpWidget(
    AppScope(
      repository: repo,
      formFactor: formFactor,
      child: MaterialApp(
        theme: ThemeData.dark(),
        home: SettingsPage(store: store),
      ),
    ),
  );
  await _pump(tester);
  await _pump(tester);
  return repo;
}

void main() {
  testWidgets('真实设置页：初始落分组，上下切组，右进详情左回分组', (tester) async {
    await _openSettings(tester);
    expect(_groupFocused(tester, 'playback'), isTrue, reason: '初始落当前分组');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_groupFocused(tester, 'appearance'), isTrue);
    expect(find.text('语言'), findsWidgets, reason: '详情随分组切换');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_groupFocused(tester, 'modules'), isTrue, reason: '309 常用前置：外观后是模块');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_groupFocused(tester, 'appearance'), isTrue);

    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_groupFocused(tester, 'appearance'), isFalse, reason: '右键进详情');
    expect(
      FocusManager.instance.primaryFocus,
      isNot(isA<FocusScopeNode>()),
      reason: '详情有真实落点',
    );
    final first = FocusManager.instance.primaryFocus;
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(
      FocusManager.instance.primaryFocus,
      isNot(first),
      reason: '详情下键逐格移动',
    );
    // 左边缘回分组（至多几下穿过横排控件）。
    for (var i = 0; i < 6 && !_groupFocused(tester, 'appearance'); i++) {
      await _key(tester, LogicalKeyboardKey.arrowLeft);
    }
    expect(_groupFocused(tester, 'appearance'), isTrue, reason: '左边缘回分组');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('真实设置页：搜索结果下键可达，右键进分组详情', (tester) async {
    await _openSettings(tester);
    final field = tester.widget<FormTextField>(find.byType(FormTextField));
    field.onChanged!('倍速');
    await _pump(tester);
    expect(find.text('默认倍速'), findsWidgets);
    // 左栏链：搜索框 -> 结果逐格 -> 分组。playback 上键落
    // 末结果行（不是跳过结果回搜索框）。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    final resultFocus = FocusManager.instance.primaryFocus;
    expect(resultFocus, isNot(isA<FocusScopeNode>()));
    expect(_groupFocused(tester, 'playback'), isFalse, reason: '焦点在结果行');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(
      FocusManager.instance.primaryFocus,
      isNot(resultFocus),
      reason: '结果右键进详情',
    );
    expect(FocusManager.instance.primaryFocus, isNot(isA<FocusScopeNode>()));
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('真实设置页：搜索框无查询右键进详情恢复位，有查询右键去清除钮', (tester) async {
    await _openSettings(tester);
    bool searchFocused() =>
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<FormTextField>() !=
        null;
    // 分组上键落搜索框；无查询右键直接进详情（不绕分组）。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(searchFocused(), isTrue, reason: '上键落搜索框');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(searchFocused(), isFalse, reason: '无查询右键进详情');
    expect(FocusManager.instance.primaryFocus, isNot(isA<FocusScopeNode>()));
    // 详情里挪一格，左回分组、上回搜索框，右键应回恢复位。
    // 首落点为当前倍速 chip，下键落自定义滑杆（左键调值不
    // 逃逸），先上回 chips 再左出；恢复位是离开详情前最后
    // 落点（左边缘 chip），逐格记录。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    var resume = FocusManager.instance.primaryFocus;
    for (var i = 0; i < 12 && !_groupFocused(tester, 'playback'); i++) {
      resume = FocusManager.instance.primaryFocus;
      await _key(tester, LogicalKeyboardKey.arrowLeft);
    }
    expect(_groupFocused(tester, 'playback'), isTrue, reason: '左边缘回分组');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(searchFocused(), isTrue);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(FocusManager.instance.primaryFocus, resume, reason: '无查询右键落详情恢复位');
    // 有查询：回搜索框输入，右键去清除钮不进详情；清除后
    // 焦点回搜索框，再右键又进详情。
    for (var i = 0; i < 12 && !_groupFocused(tester, 'playback'); i++) {
      await _key(tester, LogicalKeyboardKey.arrowLeft);
    }
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(searchFocused(), isTrue);
    // TV 搜索框是原生输入通道、无 EditableText，直接走
    // controller + onChanged 模拟原生回填。
    final searchField = tester.widget<FormTextField>(
      find.byType(FormTextField),
    );
    searchField.controller.text = '倍速';
    searchField.onChanged?.call('倍速');
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    final clearTooltip = FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<IconButton>()
        ?.tooltip;
    expect(clearTooltip, '清除', reason: '有查询右键去清除钮');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(searchFocused(), isTrue, reason: '清除后焦点回搜索框');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(searchFocused(), isFalse, reason: '清除后无查询右键进详情');
    expect(FocusManager.instance.primaryFocus, isNot(isA<FocusScopeNode>()));
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('pad 设置搜索框光标未到末尾右键只移光标不跳详情', (tester) async {
    await _openSettings(tester, formFactor: FormFactor.pad);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await tester.enterText(find.byType(EditableText), '倍速');
    await _pump(tester);
    final field = tester.widget<FormTextField>(find.byType(FormTextField));
    field.controller.selection = const TextSelection.collapsed(offset: 0);
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    final primary = FocusManager.instance.primaryFocus;
    expect(
      primary?.context?.findAncestorWidgetOfExactType<FormTextField>(),
      isNotNull,
      reason: '光标路径不误伤，焦点仍在搜索框',
    );
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('真实设置页：保存中 ValueTile 不掉焦，下键不被送搜索框', (tester) async {
    final repository = _GatedSaveRepository();
    await _openSettings(tester, repository: repository);
    // 309 高级折叠：逐格下到展开行，OK 展开，再下 2 格。
    await _downToAdvancedToggle(tester);
    await _key(tester, LogicalKeyboardKey.enter);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_groupFocused(tester, 'proxy'), isTrue);
    await _key(tester, LogicalKeyboardKey.arrowRight); // 连接方式
    await _key(tester, LogicalKeyboardKey.enter); // 打开选项弹窗
    expect(find.text('直连'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.arrowDown); // 自动 -> 直连
    await _key(tester, LogicalKeyboardKey.enter); // 选直连触发保存（门控）
    await _pump(tester);
    expect(find.text('连接方式'), findsWidgets, reason: '弹窗已关回详情');
    expect(
      FocusManager.instance.primaryFocus,
      isNot(isA<FocusScopeNode>()),
      reason: '保存中焦点不掉 scope',
    );
    await _key(tester, LogicalKeyboardKey.arrowDown);
    final primary = FocusManager.instance.primaryFocus;
    expect(primary, isNot(isA<FocusScopeNode>()));
    // 下一落点应是详情内下一项（代理内核），不是左栏搜索框。
    expect(
      primary?.context?.findAncestorWidgetOfExactType<FormTextField>(),
      isNull,
      reason: '保存中按键不被自救送搜索框',
    );
    repository.gate.complete();
    await _pump(tester);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('真实设置页：mihomo 子页初始落点，BACK 一次直退设置', (tester) async {
    await _openSettings(tester);
    // 309 高级折叠：逐格下到展开行，OK 展开，下 2 格到代理。
    await _downToAdvancedToggle(tester);
    await _key(tester, LogicalKeyboardKey.enter);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    await _key(tester, LogicalKeyboardKey.arrowRight); // 连接方式
    await _key(tester, LogicalKeyboardKey.arrowDown); // 代理内核 mihomo
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    await _pump(tester);
    expect(find.text('代理内核 mihomo'), findsWidgets, reason: '子页打开');
    expect(
      FocusManager.instance.primaryFocus,
      isNot(isA<FocusScopeNode>()),
      reason: '子页加载完有初始落点',
    );
    // 豆包二轮口径：子页 BACK 一次直接退设置，不先关子页
    // 还焦入口（未保存才先确认，mihomo 子页干净直退）。
    final navigator = Navigator.of(tester.element(find.byType(SettingsPage)));
    await navigator.maybePop();
    await _pump(tester);
    await tester.pump(const Duration(milliseconds: 500));
    await _pump(tester);
    expect(find.byType(SettingsPage), findsNothing, reason: 'BACK 一次退设置');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('真实设置页：外观滑杆上下逃逸、左右调值', (tester) async {
    await _openSettings(tester);
    await _key(tester, LogicalKeyboardKey.arrowDown); // 外观
    await _key(tester, LogicalKeyboardKey.arrowRight); // 详情首项
    // 逐格下到 TV 详情背景虚化滑杆。
    var onSlider = false;
    for (var i = 0; i < 10 && !onSlider; i++) {
      final context = FocusManager.instance.primaryFocus?.context;
      onSlider =
          context != null &&
          context.findAncestorWidgetOfExactType<Slider>() != null;
      if (!onSlider) await _key(tester, LogicalKeyboardKey.arrowDown);
    }
    expect(onSlider, isTrue, reason: '滑杆可达');
    final slider = tester.widget<Slider>(find.byType(Slider));
    final before = slider.value;
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(
      tester.widget<Slider>(find.byType(Slider)).value,
      greaterThan(before),
      reason: '左右调值',
    );
    await _key(tester, LogicalKeyboardKey.arrowDown);
    final context = FocusManager.instance.primaryFocus?.context;
    expect(
      context?.findAncestorWidgetOfExactType<Slider>(),
      isNull,
      reason: '下键逃逸滑杆不困住',
    );
    await _key(tester, LogicalKeyboardKey.arrowUp);
    final back = FocusManager.instance.primaryFocus?.context;
    expect(
      back?.findAncestorWidgetOfExactType<Slider>(),
      isNotNull,
      reason: '上键回滑杆',
    );
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('pad 形态默认倍速胶囊方向键逐格走不卡死', (tester) async {
    // 雷电模拟器实证：FocusRing 条件包装层在非 TV 形态聚焦
    // 即重挂子树销毁胶囊焦点节点，0.75× 上方向键全死。
    await _openSettings(tester, formFactor: FormFactor.pad);
    await _key(tester, LogicalKeyboardKey.arrowRight); // 进详情
    final seen = <FocusNode?>{};
    for (var i = 0; i < 6; i++) {
      final primary = FocusManager.instance.primaryFocus;
      expect(primary, isNot(isA<FocusScopeNode>()), reason: '焦点不掉 scope');
      seen.add(primary);
      await _key(tester, LogicalKeyboardKey.arrowRight);
    }
    expect(seen.length, greaterThan(3), reason: '胶囊逐格移动');
    expect(FocusManager.instance.primaryFocus, isNot(isA<FocusScopeNode>()));
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('SwitchTile/BusyButton busy 保焦：拦动作可离开', (tester) async {
    var toggles = 0;
    var presses = 0;
    final buttonFocus = FocusNode();
    addTearDown(buttonFocus.dispose);
    final busy = ValueNotifier(false);
    addTearDown(busy.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: ValueListenableBuilder(
            valueListenable: busy,
            builder: (context, value, _) => Column(
              children: [
                SwitchTile(
                  title: '忙碌开关',
                  value: false,
                  busy: value,
                  onChanged: (_) => toggles++,
                ),
                BusyButton(
                  focusNode: buttonFocus,
                  busy: value,
                  onPressed: () => presses++,
                  child: const Text('忙碌按钮'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await _pump(tester);
    tester
        .widget<SwitchListTile>(find.byType(SwitchListTile))
        .focusNode!
        .requestFocus();
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.select);
    expect(toggles, 1);
    final switchFocus = FocusManager.instance.primaryFocus;
    busy.value = true;
    await _pump(tester);
    expect(
      FocusManager.instance.primaryFocus,
      switchFocus,
      reason: 'busy 不禁用正聚焦开关',
    );
    await _key(tester, LogicalKeyboardKey.select);
    expect(toggles, 1, reason: 'busy 拦切换');
    expect(switchFocus!.canRequestFocus, isTrue, reason: 'busy 仍可聚焦');
    buttonFocus.requestFocus();
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.select);
    expect(presses, 0, reason: 'busy 按钮拦动作');
    busy.value = false;
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.select);
    expect(presses, 1);
  }, timeout: const Timeout(Duration(seconds: 90)));
}
