import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/widgets/category_tabs.dart';
import 'package:duanju_app/ui/widgets/choice_panel.dart';
import 'package:duanju_app/ui/widgets/focus_ring.dart';
import 'package:duanju_app/ui/widgets/tab_swipe.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

void main() {
  test('314 全局滚动行为含鼠标拖拽（PC 分类拖不动根因）', () {
    expect(
      const FocusOutlineScrollBehavior().dragDevices,
      contains(PointerDeviceKind.mouse),
    );
  });

  Widget tabsApp({
    required void Function(String) onSelected,
    void Function(BuildContext)? onShowAll,
  }) => AppScope(
    repository: FakeRepository(),
    formFactor: FormFactor.window,
    child: MaterialApp(
      scrollBehavior: const FocusOutlineScrollBehavior(),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 400,
            child: CategoryTabs<String>(
              v3: true,
              options: [
                for (var i = 0; i < 12; i++) ChoiceOption('c$i', '分类名称$i'),
              ],
              selected: 'c0',
              onSelected: onSelected,
              onShowAll: onShowAll,
            ),
          ),
        ),
      ),
    ),
  );

  testWidgets('314 分类溢出出行尾「更多」，点开全部分类', (tester) async {
    var shown = false;
    await tester.pumpWidget(
      tabsApp(onSelected: (_) {}, onShowAll: (_) => shown = true),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('更多'), findsOneWidget);
    await tester.tap(find.text('更多'));
    await tester.pump();
    expect(shown, isTrue);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('314 PC 鼠标拖拽横滚分类行，单击胶囊仍选中', (tester) async {
    String? picked;
    await tester.pumpWidget(
      tabsApp(onSelected: (v) => picked = v, onShowAll: (_) {}),
    );
    await tester.pump();
    await tester.pump();
    final before = tester.getRect(find.text('分类名称0')).left;
    await tester.dragFrom(
      const Offset(200, 20),
      const Offset(-160, 0),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(tester.getRect(find.text('分类名称0')).left, lessThan(before - 50));
    expect(picked, isNull, reason: '拖拽不误触选中');
    await tester.tap(find.text('分类名称3'));
    await tester.pump();
    expect(picked, 'c3');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('314 滚轮悬停分类行横滚', (tester) async {
    await tester.pumpWidget(tabsApp(onSelected: (_) {}, onShowAll: (_) {}));
    await tester.pump();
    await tester.pump();
    final before = tester.getRect(find.text('分类名称0')).left;
    await tester.sendEventToBinding(
      const PointerScrollEvent(
        position: Offset(150, 20),
        scrollDelta: Offset(0, 120),
      ),
    );
    await tester.pump();
    expect(tester.getRect(find.text('分类名称0')).left, lessThan(before - 50));
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('314 CapsuleScrollRow 滚轮横滚（排行榜/筛选同类）', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 300,
              child: CapsuleScrollRow(
                selectedIndex: 0,
                spacing: 8,
                children: [
                  SizedBox(width: 80, height: 34, child: Text('胶囊0')),
                  SizedBox(width: 80, height: 34, child: Text('胶囊1')),
                  SizedBox(width: 80, height: 34, child: Text('胶囊2')),
                  SizedBox(width: 80, height: 34, child: Text('胶囊3')),
                  SizedBox(width: 80, height: 34, child: Text('胶囊4')),
                  SizedBox(width: 80, height: 34, child: Text('胶囊5')),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final before = tester.getRect(find.text('胶囊0')).left;
    await tester.sendEventToBinding(
      const PointerScrollEvent(
        position: Offset(100, 17),
        scrollDelta: Offset(0, 120),
      ),
    );
    await tester.pump();
    expect(tester.getRect(find.text('胶囊0')).left, lessThan(before - 50));
  }, timeout: const Timeout(Duration(seconds: 90)));
}
