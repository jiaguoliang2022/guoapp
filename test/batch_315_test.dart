import 'package:duanju_app/ui/update_prompt.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fakes.dart';

void main() {
  test('315 补装取消落盘：重启重读不再自动提示，新模块仍可提示', () async {
    final store = await openStore({
      'restoredModules.pending.v1': ['mod-a', 'mod-b'],
      'restoredModules.declined.v1': ['mod-a'],
    });
    // 重启后读回：已取消的记住，未取消的新模块不误伤。
    expect(store.isModuleInstallDeclined('mod-a'), isTrue);
    expect(store.isModuleInstallDeclined('mod-b'), isFalse);
    await store.declineModuleInstall(['mod-b']);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getStringList('restoredModules.declined.v1'),
      containsAll(['mod-a', 'mod-b']),
    );
    // 清单保留，手动补装入口不丢。
    expect(store.restoredModules, containsAll(['mod-a', 'mod-b']));
  });

  testWidgets('315 更新横幅忽略回调落盘入口接线', (tester) async {
    var ignored = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => FilledButton(
              onPressed: () => showAppUpdateBanner(
                context,
                version: '2.6.21',
                onIgnore: () => ignored = true,
                onView: () async {},
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('忽略'), findsOneWidget);
    await tester.tap(find.text('忽略'));
    await tester.pumpAndSettle();
    expect(ignored, isTrue);
    expect(find.text('忽略'), findsNothing);
  });
}
