import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/remote/remote_protocol.dart';
import 'package:duanju_app/remote/remote_server.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/widgets/scan_input_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('扫码输入页提交到 /input 且令牌从二维码读取', () {
    final html = scanInputPageHtml(
      title: '发送地址',
      hint: '粘贴地址',
      placeholder: 'https://…',
    );
    expect(html, contains("fetch('/input?t='"));
    expect(html, contains('同一 Wi-Fi'));
    expect(html, contains('发送到电视'));
  });

  test('扫码会话：失败可重试、成功作废、刷新后旧码失效', () async {
    // 本用例走真实本机 HTTP 服务，关掉测试框架的 mock。
    HttpOverrides.global = null;
    final store = await openStore();
    final receiver = RemoteReceiver.instance;
    await receiver.sync(store: store, television: true);
    addTearDown(receiver.stop);
    if (!receiver.running) {
      // CI 无局域网地址时服务起不来：会话必须为 null 不摆假码。
      expect(
        receiver.beginScanInput(
          title: 't',
          hint: 'h',
          placeholder: 'p',
          onSubmit: (_) async => 'ok',
        ),
        isNull,
      );
      return;
    }
    var attempts = 0;
    final session = receiver.beginScanInput(
      title: '发送地址',
      hint: '粘贴地址',
      placeholder: 'https://…',
      validate: isValidConfigPushUrl,
      invalidMessage: '地址不对',
      onSubmit: (text) async {
        attempts++;
        if (attempts == 1) throw Exception('载入失败');
        return '已载入';
      },
    )!;
    final urls = receiver.scanInputUrls(session);
    expect(urls, isNotEmpty);
    expect(session.expired, isFalse);
    expect(
      session.expiresAt.difference(DateTime.now()).inMinutes,
      inInclusiveRange(4, 5),
    );
    String local(String url) =>
        url.replaceFirst(RegExp(r'http://[^:/]+'), 'http://127.0.0.1');
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<(int, String)> post(String url, Object body) async {
      final request = await client.postUrl(Uri.parse(local(url)));
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
      final response = await request.close();
      return (response.statusCode, await utf8.decodeStream(response));
    }

    // 无效地址：400 且会话保留可重试。
    var (status, body) = await post(urls.first, {'text': 'ftp://example.com/x'});
    expect(status, 400);
    expect(body, contains('地址不对'));
    expect(session.done, isFalse);
    // 回调失败：400 且会话保留。
    (status, body) = await post(urls.first, {
      'text': 'https://example.com/config.json',
    });
    expect(status, 400);
    expect(body, contains('可改了重试'));
    expect(session.done, isFalse);
    // 刷新后旧码失效。
    receiver.refreshScanInput(session);
    (status, body) = await post(urls.first, {
      'text': 'https://example.com/config.json',
    });
    expect(status, 410);
    expect(body, contains('已过期'));
    // 新码成功：200 且令牌作废，再提交 410。
    final fresh = receiver.scanInputUrls(session).first;
    (status, body) = await post(fresh, {
      'text': 'https://example.com/config.json',
    });
    expect(status, 200);
    expect(body, contains('已载入'));
    expect(session.done, isTrue);
    expect(session.result, '已载入');
    (status, _) = await post(fresh, {
      'text': 'https://example.com/config.json',
    });
    expect(status, 410);
  });

  testWidgets('扫码弹窗：接收关闭时明说不摆假码，BACK 关闭还焦', (tester) async {
    final store = await openStore({RemoteReceiver.enabledKey: false});
    await RemoteReceiver.instance.stop();
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String? result = '未关闭';
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.television,
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => FilledButton(
                autofocus: true,
                onPressed: () async {
                  result = await showScanInputDialog(
                    context,
                    store: store,
                    title: '发送地址',
                    hint: '粘贴地址',
                    placeholder: 'https://…',
                    onSubmit: (_) async => 'ok',
                  );
                },
                child: const Text('扫码输入'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('扫码输入'), findsWidgets);
    expect(find.textContaining('局域网接收未开启'), findsOneWidget);
    expect(find.text('刷新二维码'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('局域网接收未开启'), findsNothing);
    expect(result, isNull);
  });
}
