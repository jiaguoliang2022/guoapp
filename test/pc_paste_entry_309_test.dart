import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/widgets/form_text_field.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 309 PC 粘贴入口（Jordan 报 PC 输入没地方粘）：长地址
/// 字段在 PC/手机形态带可见粘贴钮，点钮读剪贴板清洗填入；
/// Ctrl+V 原生路径保留。TV 形态不走此钮（扫码首选+键盘
/// 粘贴键），两形态不串。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('PC 长地址字段粘贴钮读剪贴板填入并回调', (tester) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.getData') {
            return <String, dynamic>{
              'text': ' https://example.com/config.json \n',
            };
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    String? changed;
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.window,
        child: MaterialApp(
          home: Scaffold(
            body: FormTextField(
              controller: controller,
              url: true,
              onChanged: (value) => changed = value,
              decoration: const InputDecoration(labelText: '接口地址'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byIcon(Icons.content_paste_rounded), findsOneWidget);
    await tester.tap(find.byIcon(Icons.content_paste_rounded));
    await tester.pump();
    await tester.pump();
    expect(controller.text, 'https://example.com/config.json');
    expect(changed, 'https://example.com/config.json');
  });

  testWidgets('PC 长地址字段 Ctrl+V 原生粘贴可用', (tester) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.getData') {
            return <String, dynamic>{'text': 'https://example.com/a.json'};
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.window,
        child: MaterialApp(
          home: Scaffold(
            body: FormTextField(
              controller: controller,
              url: true,
              decoration: const InputDecoration(labelText: '接口地址'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await tester.pump();
    expect(controller.text, 'https://example.com/a.json');
  });
}
