import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/remote/remote_protocol.dart';
import 'package:duanju_app/remote/remote_server.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/player/direct_play_page.dart';
import 'package:duanju_app/ui/widgets/form_text_field.dart';
import 'package:duanju_app/ui/widgets/letter_keyboard.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 309 TV 长地址手动+扫码（定版）：输入框物理键盘直输/
/// 粘贴回车载入、扫码钮手机扫码载入，不走遥控逐格键盘；
/// 短字段键盘保留。
/// 核心机制同小果局域网扫码（手机发送→电视自动回填→
/// 关弹窗停会话），版式焦点走显式段表六键。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('物理键盘映射与键位表', () {
    KeyDownEvent event(LogicalKeyboardKey key, {String? character}) =>
        KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.keyA,
          logicalKey: key,
          character: character,
          timeStamp: Duration.zero,
        );

    test('字母数字符号直输，Shift 变体，空格回车仍是 OK', () {
      expect(
        tvPhysicalKeyText(event(LogicalKeyboardKey.keyA), shift: false),
        'a',
      );
      expect(
        tvPhysicalKeyText(event(LogicalKeyboardKey.keyA), shift: true),
        'A',
      );
      expect(
        tvPhysicalKeyText(event(LogicalKeyboardKey.digit1), shift: false),
        '1',
      );
      expect(
        tvPhysicalKeyText(event(LogicalKeyboardKey.slash), shift: true),
        '?',
      );
      expect(
        tvPhysicalKeyText(event(LogicalKeyboardKey.semicolon), shift: true),
        ':',
      );
      expect(
        tvPhysicalKeyText(event(LogicalKeyboardKey.period), shift: false),
        '.',
      );
      expect(
        tvPhysicalKeyText(event(LogicalKeyboardKey.space, character: ' ')),
        isNull,
        reason: '空格等同 OK，不被直输抢走',
      );
      expect(
        tvPhysicalKeyText(event(LogicalKeyboardKey.enter, character: '\r')),
        isNull,
      );
      expect(
        tvPhysicalKeyText(event(LogicalKeyboardKey.keyA, character: 'a')),
        'a',
      );
    });

    test('带扫码键的动作行六键逐格可达每一键', () {
      final rows = tvTextKeyboardKeyLabels(url: true, scan: true);
      expect(rows.last, contains('scan'));
      final lengths = [for (final row in rows) row.length];
      final seen = <(int, int)>{(0, 0)};
      final queue = [(0, 0)];
      while (queue.isNotEmpty) {
        final (row, column) = queue.removeLast();
        for (final direction in TraversalDirection.values) {
          final target = tvTextKeyboardTarget(lengths, row, column, direction);
          if (target != null && seen.add(target)) queue.add(target);
        }
      }
      expect(seen.length, lengths.fold(0, (a, b) => a + b));
    });
  });

  group('TV 长地址真实页面', () {
    Future<void> pumpForm(WidgetTester tester, Widget field) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        AppScope(
          repository: FakeRepository(),
          formFactor: FormFactor.television,
          child: MaterialApp(
            home: Scaffold(
              body: Padding(padding: const EdgeInsets.all(24), child: field),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    Future<void> key(WidgetTester tester, LogicalKeyboardKey pressed) async {
      await tester.sendKeyEvent(pressed);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
    }

    Future<void> keys(
      WidgetTester tester,
      LogicalKeyboardKey pressed,
      int count,
    ) async {
      for (var i = 0; i < count; i++) {
        await key(tester, pressed);
      }
    }

    String? focusedLabel() => FocusManager.instance.primaryFocus?.debugLabel;

    testWidgets('TV 长地址手动输入回车载入+扫码钮弹窗无逐格键盘', (tester) async {
      final store = await openStore({RemoteReceiver.enabledKey: false});
      await RemoteReceiver.instance.stop();
      final controller = TextEditingController();
      final fieldFocus = FocusNode(debugLabel: 'config-field');
      addTearDown(controller.dispose);
      addTearDown(fieldFocus.dispose);
      String? submitted;
      await pumpForm(
        tester,
        FormTextField(
          controller: controller,
          focusNode: fieldFocus,
          autofocus: true,
          url: true,
          scanStore: store,
          scanTitle: '推送影视配置到糖果',
          scanValidate: isValidConfigPushUrl,
          decoration: const InputDecoration(labelText: '配置地址'),
          onSubmitted: (value) => submitted = value,
        ),
      );
      // 手动输入：真输入框打字回车，补协议走载入逻辑。
      await tester.enterText(find.byType(TextField), 'example.com/config.json');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(controller.text, 'https://example.com/config.json');
      expect(submitted, 'https://example.com/config.json');
      expect(find.byType(TvTextKeyboardDialog), findsNothing);
      // 扫码钮：弹窗无键盘入口，取消还焦字段。
      await tester.tap(find.byIcon(Icons.qr_code_2_rounded));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('扫码输入'), findsWidgets);
      expect(find.text('键盘输入'), findsNothing, reason: '不走逐格键盘');
      expect(focusedLabel(), 'scan-cancel', reason: '取消首焦');
      await key(tester, LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('扫码输入'), findsNothing);
      expect(focusedLabel(), 'config-field', reason: '取消还焦字段');
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('TV 短字段（账号类）键盘保留且物理直输', (tester) async {
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      String? submitted;
      await pumpForm(
        tester,
        FormTextField(
          controller: controller,
          autofocus: true,
          ascii: true,
          decoration: const InputDecoration(labelText: '账号'),
          onSubmitted: (value) => submitted = value,
        ),
      );
      await key(tester, LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(TvTextKeyboardDialog), findsOneWidget);
      for (final pressed in [
        LogicalKeyboardKey.keyA,
        LogicalKeyboardKey.keyB,
        LogicalKeyboardKey.digit1,
        LogicalKeyboardKey.backspace,
        LogicalKeyboardKey.digit2,
      ]) {
        await key(tester, pressed);
      }
      expect(controller.text, 'ab2', reason: '物理直输实时回写');
      await keys(tester, LogicalKeyboardKey.arrowDown, 7);
      expect(focusedLabel(), 'tvkb-space');
      await keys(tester, LogicalKeyboardKey.arrowRight, 3);
      expect(focusedLabel(), 'tvkb-confirm');
      await key(tester, LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 300));
      expect(submitted, 'ab2');
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('扫码弹窗取消保留原文不提交，还焦字段', (tester) async {
      final store = await openStore({RemoteReceiver.enabledKey: false});
      await RemoteReceiver.instance.stop();
      final controller = TextEditingController(
        text: 'https://example.com/old.json',
      );
      final fieldFocus = FocusNode(debugLabel: 'config-field');
      addTearDown(controller.dispose);
      addTearDown(fieldFocus.dispose);
      var submitted = false;
      await pumpForm(
        tester,
        FormTextField(
          controller: controller,
          focusNode: fieldFocus,
          autofocus: true,
          url: true,
          scanStore: store,
          decoration: const InputDecoration(labelText: '配置地址'),
          onSubmitted: (_) => submitted = true,
        ),
      );
      await tester.tap(find.byIcon(Icons.qr_code_2_rounded));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('键盘输入'), findsNothing);
      await key(tester, LogicalKeyboardKey.enter); // 取消首焦
      await tester.pump(const Duration(milliseconds: 300));
      expect(controller.text, 'https://example.com/old.json');
      expect(submitted, isFalse);
      expect(focusedLabel(), 'config-field');
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('键盘扫码键成功回填走原确定逻辑', (tester) async {
      final controller = TextEditingController(text: 'typed');
      addTearDown(controller.dispose);
      String? result;
      await pumpForm(
        tester,
        Builder(
          builder: (context) => FilledButton(
            autofocus: true,
            onPressed: () async {
              result = await showTvTextKeyboard(
                context,
                initial: controller.text,
                url: true,
                onChanged: (text) => controller.text = text,
                onScan: (current) async {
                  expect(current, 'typed', reason: '扫码拿到当前已输入');
                  return 'example.com/scanned.json';
                },
              );
            },
            child: const Text('打开键盘'),
          ),
        ),
      );
      await key(tester, LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 300));
      await keys(tester, LogicalKeyboardKey.arrowDown, 7);
      await keys(tester, LogicalKeyboardKey.arrowRight, 4);
      expect(focusedLabel(), 'tvkb-scan');
      await key(tester, LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        result,
        'https://example.com/scanned.json',
        reason: '手机提交补协议后按确定关闭',
      );
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('手机扫码提交回填字段并走确定逻辑（本机 HTTP）', (tester) async {
      HttpOverrides.global = null;
      final store = await openStore();
      final receiver = RemoteReceiver.instance;
      await tester.runAsync(
        () => receiver.sync(store: store, television: true),
      );
      addTearDown(receiver.stop);
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      String? submitted;
      await pumpForm(
        tester,
        FormTextField(
          controller: controller,
          autofocus: true,
          url: true,
          scanStore: store,
          scanValidate: isValidConfigPushUrl,
          decoration: const InputDecoration(labelText: '配置地址'),
          onSubmitted: (value) => submitted = value,
        ),
      );
      await tester.tap(find.byIcon(Icons.qr_code_2_rounded));
      await tester.pump(const Duration(milliseconds: 300));
      if (!receiver.running) {
        // CI 无局域网地址：不摆假码、明说开启接收。
        expect(find.text('键盘输入'), findsNothing);
        await key(tester, LogicalKeyboardKey.enter);
        await tester.pump(const Duration(milliseconds: 300));
        debugDefaultTargetPlatformOverride = null;
        return;
      }
      final urlFinder = find.textContaining('/input?t=');
      expect(urlFinder, findsOneWidget, reason: '扫码弹窗显示带令牌地址');
      final pageUrl = tester.widget<Text>(urlFinder).data!;
      final local = pageUrl.replaceFirst(
        RegExp(r'http://[^:/]+'),
        'http://127.0.0.1',
      );
      Future<int> post(String text) async {
        final client = HttpClient();
        try {
          final request = await client.postUrl(Uri.parse(local));
          request.headers.contentType = ContentType.json;
          request.write(jsonEncode({'text': text}));
          final response = await request.close();
          await utf8.decodeStream(response);
          return response.statusCode;
        } finally {
          client.close(force: true);
        }
      }

      // 无效地址手机端报错、会话保留可重试；有效地址回填。
      final invalid = await tester.runAsync(() => post('ftp://example.com/x'));
      expect(invalid, 400);
      final ok = await tester.runAsync(() => post('example.com/scanned.json'));
      expect(ok, 200, reason: '缺协议手机提交补 https 后校验通过');
      await tester.pump(const Duration(milliseconds: 300));
      expect(controller.text, 'https://example.com/scanned.json');
      expect(
        submitted,
        'https://example.com/scanned.json',
        reason: '扫码回填走原确定逻辑',
      );
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('网址播放页 TV 有页面扫码钮，点开扫码弹窗可取消', (tester) async {
      final store = await openStore({RemoteReceiver.enabledKey: false});
      await RemoteReceiver.instance.stop();
      await pumpForm(tester, DirectPlayView(store: store));
      expect(find.text('网址播放'), findsOneWidget);
      expect(find.text('扫码输入'), findsOneWidget, reason: '页面扫码钮');
      await tester.tap(find.text('扫码输入'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('局域网接收未开启'), findsOneWidget);
      await key(tester, LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('局域网接收未开启'), findsNothing);
      debugDefaultTargetPlatformOverride = null;
    });
  });
}
