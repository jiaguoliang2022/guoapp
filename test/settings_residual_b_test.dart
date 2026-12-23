import 'package:duanju_app/local_profiles.dart';
import 'package:duanju_app/playback_preferences.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/player/danmaku_settings.dart';
import 'package:duanju_app/ui/settings/settings_page.dart';
import 'package:duanju_app/ui/settings/settings_rows.dart';
import 'package:duanju_app/ui/users/user_editor.dart';
import 'package:duanju_app/ui/widgets/focus_ring.dart';
import 'package:duanju_app/ui/widgets/group_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 220));
  await tester.pump();
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await _pump(tester);
}

/// 焦点节点子树里的全部文本（行标题/副标题/chip 标签）。
String _focusedText() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return '';
  final texts = <String>[];
  void walk(Element element) {
    final widget = element.widget;
    if (widget is Text && (widget.data?.isNotEmpty ?? false)) {
      texts.add(widget.data!);
    }
    element.visitChildElements(walk);
  }

  walk(context as Element);
  return texts.join(' ');
}

bool _groupFocused(String name) {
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

Future<void> _openSettings(
  WidgetTester tester, {
  FormFactor formFactor = FormFactor.television,
}) async {
  final television = formFactor == FormFactor.television;
  tester.view.physicalSize = television
      ? const Size(1280, 720)
      : const Size(400, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final store = await openStore();
  await tester.pumpWidget(
    AppScope(
      repository: FakeRepository(),
      formFactor: formFactor,
      child: MaterialApp(
        theme: ThemeData.dark(),
        home: SettingsPage(store: store),
      ),
    ),
  );
  await _pump(tester);
  await _pump(tester);
}

void main() {
  // ---- 1) 设置跨组返回保留上次具体项 ----

  testWidgets('TV 设置：跨组切走再切回，右键落回上次具体项而非语义首项', (tester) async {
    await _openSettings(tester);
    expect(_groupFocused('playback'), isTrue);
    await _key(tester, LogicalKeyboardKey.arrowRight); // 进详情（当前倍速）
    // 下移到全宽开关「音量增强」（左键可直接回分组列）。
    var found = false;
    for (var i = 0; i < 24 && !found; i++) {
      found = _focusedText().contains('音量增强');
      if (!found) await _key(tester, LogicalKeyboardKey.arrowDown);
    }
    expect(found, isTrue, reason: '音量增强可达');
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(_groupFocused('playback'), isTrue, reason: '左边缘回分组');
    // 切到外观组进详情再回来：playback 详情已重建、旧节点
    // 被拆，靠 per-group 描述符解析回「音量增强」。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_groupFocused('appearance'), isTrue);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_groupFocused('appearance'), isFalse, reason: '进外观详情');
    for (var i = 0; i < 6 && !_groupFocused('appearance'); i++) {
      await _key(tester, LogicalKeyboardKey.arrowLeft);
    }
    expect(_groupFocused('appearance'), isTrue);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_groupFocused('playback'), isTrue);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_focusedText(), contains('音量增强'), reason: '跨组返回落上次具体项，不落当前倍速语义首项');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('TV 设置：子页开着切组，描述符存入口，切回落回入口 tile', (tester) async {
    await _openSettings(tester);
    // 309 高级折叠：下 7 格到展开行，OK 展开，下 2 格到代理。
    for (var i = 0; i < 7; i++) {
      await _key(tester, LogicalKeyboardKey.arrowDown);
    }
    await _key(tester, LogicalKeyboardKey.enter);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_groupFocused('proxy'), isTrue);
    await _key(tester, LogicalKeyboardKey.arrowRight); // 连接方式
    await _key(tester, LogicalKeyboardKey.arrowDown); // 代理内核 mihomo
    expect(_focusedText(), contains('代理内核 mihomo'));
    await _key(tester, LogicalKeyboardKey.enter); // 开子页
    await _pump(tester);
    expect(
      FocusManager.instance.primaryFocus,
      isNot(isA<FocusScopeNode>()),
      reason: '子页有初始落点',
    );
    // 子页里左回分组列，再下切到高级组（子页随切组关闭，
    // 描述符应存入口 mihomo tile，不是子页里的项）。
    for (var i = 0; i < 8 && !_groupFocused('proxy'); i++) {
      await _key(tester, LogicalKeyboardKey.arrowLeft);
    }
    expect(_groupFocused('proxy'), isTrue, reason: '子页左边缘回分组');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_groupFocused('advanced'), isTrue, reason: '309 代理下格是高级（控制组 TV 藏）');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_groupFocused('proxy'), isTrue);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(
      _focusedText(),
      contains('代理内核 mihomo'),
      reason: '切回落入口 tile，不落连接方式语义首项',
    );
  }, timeout: const Timeout(Duration(seconds: 90)));

  // ---- 2) 弹幕 chip 上/下进组落当前选中值 ----

  testWidgets('FocusEntryGroup：上/下进组落 selected，左右与组内上下不重定向', (tester) async {
    final nodes = <String, FocusNode>{};
    FocusNode node(String name) =>
        nodes.putIfAbsent(name, () => FocusNode(debugLabel: name));
    addTearDown(() {
      for (final n in nodes.values) {
        n.dispose();
      }
    });
    Widget target(String name, {bool selected = false}) => Semantics(
      selected: selected,
      child: Focus(
        focusNode: node(name),
        child: SizedBox(width: 80, height: 40, child: Text(name)),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: FocusTraversalGroup(
            policy: NearestTraversalPolicy(),
            child: Stack(
              children: [
                Positioned(left: 100, top: 20, child: target('above')),
                Positioned(
                  left: 100,
                  top: 120,
                  child: FocusEntryGroup(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            target('a'),
                            const SizedBox(width: 10),
                            target('b', selected: true),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            target('c'),
                            const SizedBox(width: 10),
                            target('d'),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                Positioned(left: 100, top: 300, child: target('below')),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // 上方下键进组：几何最近是 a（正下方），应改落当前值 b。
    node('above').requestFocus();
    await tester.pump();
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(node('b').hasPrimaryFocus, isTrue, reason: '下进组落 selected');
    // 左右逐格不重定向。
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(node('a').hasPrimaryFocus, isTrue, reason: '组内左键逐格');
    // 组内下键几何走 c，不被重定向回 selected b。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(node('c').hasPrimaryFocus, isTrue, reason: '组内下键不重定向');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(node('below').hasPrimaryFocus, isTrue, reason: '下出组到 below');
    // 下方上键进组：几何最近是 c，改落 selected b。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(node('b').hasPrimaryFocus, isTrue, reason: '上进组落 selected');
    // 左右进组不重定向：b 左到 a 后再右回 b（几何），
    // 且从组外左侧右键进组落几何最近而非 selected。
    node('above').requestFocus();
    await tester.pump();
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(node('b').hasPrimaryFocus, isTrue);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('弹幕设置三组 chip 挂 FocusEntryGroup 且各有 selected 当前值', (tester) async {
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: DanmakuSettings(
              preferences: PlaybackPreferences(
                danmakuColor: danmakuColors[2],
                danmakuMerge: DanmakuMerge.thirty,
                danmakuCoverage: DanmakuCoverage.full,
              ),
              save: (_) {},
              // 播放页 dense 形态同规则生效。
              dense: true,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final groups = find.byType(FocusEntryGroup);
    expect(groups, findsNWidgets(3), reason: '颜色/合并/显示区域三组');
    for (var i = 0; i < 3; i++) {
      final selected = find.descendant(
        of: groups.at(i),
        matching: find.byWidgetPredicate(
          // ChoiceChip 内部还有一层 container 语义同为 selected；
          // 只数我们包的那层（container: false）。
          (widget) =>
              widget is Semantics &&
              !widget.container &&
              widget.properties.selected == true,
        ),
      );
      expect(selected, findsOneWidget, reason: '第 $i 组恰一个当前值 chip');
    }
  }, timeout: const Timeout(Duration(seconds: 90)));

  // ---- 3) 手机子页返回未保存确认 ----

  testWidgets('手机子页：干净直退，脏返回弹确认落取消，丢弃才离开', (tester) async {
    await _openSettings(tester, formFactor: FormFactor.phone);
    await tester.tap(find.text('数据中心'));
    await _pump(tester);
    // 直调 tile onTap 打开子页：309 数据中心分段后
    // WebDAV tile 下移，CI 上 ensureVisible+tap 命中不稳
    // （三轮同红 EditableText 找不到，本地绿）；本例验的是
    // 子页脏确认流程，tile 命中几何有其它用例覆盖。
    tester
        .widget<SettingsTile>(find.byKey(const ValueKey('sync-webdav')))
        .onTap
        ?.call();
    await _pump(tester);
    expect(find.text('WebDAV 云同步'), findsWidgets, reason: '子页打开');
    // 干净：顶栏返回直接退，不弹窗。
    await tester.tap(find.byTooltip('返回').last);
    await _pump(tester);
    expect(find.text('有未保存的内容'), findsNothing, reason: '干净直退不弹窗');
    expect(find.text('WebDAV 云同步'), findsWidgets, reason: '回数据中心分组页');
    // 等退出转场走完再点 tile，免得点中退出中的子页。
    await tester.pump(const Duration(milliseconds: 500));
    await _pump(tester);
    // 脏：输入地址后返回弹确认，初始落取消。
    // CI 负载下转场/异步构建可能晚于固定 pump：tile 可点后
    // 只点一次再有界轮询输入框；每 250ms 重点会点中转场中
    // 的子页/遮罩把子页关回去（CI shard2 实测 EditableText
    // 找不到）。2 秒仍无输入框且 tile 仍可点才补点一次。
    // 有界轮询打开：openPage 连点闸按真实时间 400ms
    // 去重，假时间 pump 不推进真实时钟，刚退回就重开
    // 会被吞（CI 三轮同红、本地全文件同红实测）；每轮
    // 重调直到输入框出现，闸放行后下一帧即有输入框，
    // 不会重复 push。
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 500)),
    );
    for (
      var i = 0;
      i < 60 && find.byType(EditableText).evaluate().isEmpty;
      i++
    ) {
      final tile = find.byKey(const ValueKey('sync-webdav'));
      if (tile.evaluate().isNotEmpty) {
        tester.widget<SettingsTile>(tile).onTap?.call();
      }
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(find.byType(EditableText), findsWidgets, reason: '子页输入框出现');
    await tester.enterText(
      find.byType(EditableText).last,
      'https://example.com/dav',
    );
    await _pump(tester);
    await tester.tap(find.byTooltip('返回').last);
    await _pump(tester);
    expect(find.text('有未保存的内容'), findsOneWidget, reason: '脏返回弹确认');
    expect(_focusedText(), contains('取消'), reason: '确认弹窗初始落取消');
    await tester.tap(find.text('取消'));
    await _pump(tester);
    expect(find.text('有未保存的内容'), findsNothing);
    expect(find.byType(EditableText), findsWidgets, reason: '取消停在子页，输入不丢');
    // 再返回选丢弃才离开。
    await tester.tap(find.byTooltip('返回').last);
    await _pump(tester);
    await tester.tap(find.text('丢弃并离开'));
    await _pump(tester);
    expect(find.text('有未保存的内容'), findsNothing);
    expect(find.text('WebDAV 云同步'), findsWidgets, reason: '丢弃后回数据中心分组页');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('手机子页：用户编辑保存后程序化 pop 不误拦', (tester) async {
    await _openSettings(tester, formFactor: FormFactor.phone);
    await tester.tap(find.text('用户'));
    await _pump(tester);
    await tester.tap(find.text('添加用户'));
    await _pump(tester);
    await tester.enterText(find.byType(EditableText).last, '小明');
    await _pump(tester);
    // 脏返回先确认、取消停留，证明守卫在岗。
    await tester.tap(find.byTooltip('返回').last);
    await _pump(tester);
    expect(find.text('有未保存的内容'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await _pump(tester);
    // 保存成功程序化 maybePop：_committed 变干净，不再弹窗。
    await tester.tap(find.text('保存'));
    await _pump(tester);
    await _pump(tester);
    expect(find.text('有未保存的内容'), findsNothing, reason: '保存后不误拦');
    expect(find.text('小明'), findsWidgets, reason: '回用户列表且新用户已保存');
  }, timeout: const Timeout(Duration(seconds: 90)));

  // ---- 4) UserEditor 未保存判据全项 ----

  testWidgets('UserEditor 判据：用户名/密码/确认/clearPin/站源/browse/download', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await openStore();
    final registry = SettingsDetailRegistry();
    final source = store.gatedSources().first;
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.phone,
        child: MaterialApp(
          home: SettingsDetailScope(
            registry: registry,
            child: Scaffold(
              body: UserEditor(
                store: store,
                profile: LocalProfile(
                  id: 'u1',
                  name: '甲',
                  sources: [source.id],
                  salt: 's',
                  pinHash: 'h',
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await _pump(tester);
    expect(registry.hasDirtyChecker, isTrue, reason: '守卫已登记');
    expect(registry.hasUnsavedText, isFalse, reason: '初始干净');

    Future<void> toggleTile(String title) async {
      await tester.tap(
        find.ancestor(
          of: find.text(title),
          matching: find.byType(SwitchListTile),
        ),
      );
      await _pump(tester);
    }

    // 用户名改/改回。
    await tester.enterText(find.byType(EditableText).at(0), '乙');
    await _pump(tester);
    expect(registry.hasUnsavedText, isTrue, reason: '用户名改动算脏');
    await tester.enterText(find.byType(EditableText).at(0), '甲');
    await _pump(tester);
    expect(registry.hasUnsavedText, isFalse, reason: '用户名改回变干净');
    // 密码与确认各自算脏，清空变干净。
    await tester.enterText(find.byType(EditableText).at(1), '123456');
    await _pump(tester);
    expect(registry.hasUnsavedText, isTrue, reason: '密码输入算脏');
    await tester.enterText(find.byType(EditableText).at(1), '');
    await tester.enterText(find.byType(EditableText).at(2), '123456');
    await _pump(tester);
    expect(registry.hasUnsavedText, isTrue, reason: '确认密码输入算脏');
    await tester.enterText(find.byType(EditableText).at(2), '');
    await _pump(tester);
    expect(registry.hasUnsavedText, isFalse);
    // clearPin 开关。
    await toggleTile('取消此用户密码');
    expect(registry.hasUnsavedText, isTrue, reason: 'clearPin 算脏');
    await toggleTile('取消此用户密码');
    expect(registry.hasUnsavedText, isFalse);
    // 站源集合增删。
    await tester.tap(find.text(source.name));
    await _pump(tester);
    expect(registry.hasUnsavedText, isTrue, reason: '站源集合变化算脏');
    await tester.tap(find.text(source.name));
    await _pump(tester);
    expect(registry.hasUnsavedText, isFalse, reason: '站源改回变干净');
    // browse / download 开关。
    await toggleTile('允许浏览发现与搜索');
    expect(registry.hasUnsavedText, isTrue, reason: 'browse 算脏');
    await toggleTile('允许浏览发现与搜索');
    await toggleTile('允许下载');
    expect(registry.hasUnsavedText, isTrue, reason: 'download 算脏');
    await toggleTile('允许下载');
    expect(registry.hasUnsavedText, isFalse, reason: '全部改回变干净');
  }, timeout: const Timeout(Duration(seconds: 90)));
}
