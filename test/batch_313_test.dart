import 'support/fakes.dart';
import 'package:duanju_app/ui/widgets/confirm_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('313 删除弹窗默认焦点取消，删除不亮白底，右键才到删除', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: FilledButton(
              onPressed: () => showDialog<bool>(
                context: context,
                builder: (dialog) => AlertDialog(
                  title: const Text('删除本地爬虫？'),
                  actions: destructiveConfirmActions(dialog, actionLabel: '删除'),
                ),
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    final cancel = tester.widget<FilledButton>(
      find.ancestor(of: find.text('取消'), matching: find.byType(FilledButton)),
    );
    expect(cancel.autofocus, isTrue);
    expect(
      find.ancestor(of: find.text('删除'), matching: find.byType(FilledButton)),
      findsNothing,
    );
    expect(
      find.ancestor(of: find.text('删除'), matching: find.byType(TextButton)),
      findsOneWidget,
    );
    // 默认焦点在取消：回车只取消，不删除。
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('删除本地爬虫？'), findsNothing);
  });

  test('313 模块补装取消记住，不再自动提示', () async {
    final store = await openStore();
    store.retainRestoredModules(['mod-a']);
    expect(store.isModuleInstallDeclined('mod-a'), isFalse);
    store.declineModuleInstall(['mod-a']);
    expect(store.isModuleInstallDeclined('mod-a'), isTrue);
    expect(store.restoredModules, ['mod-a']);
  });
}
