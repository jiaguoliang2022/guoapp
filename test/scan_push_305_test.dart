import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/local_resources.dart'
    show scanLocalResourceSites, writeLocalResourceFile;
import 'package:duanju_app/remote/remote_protocol.dart';
import 'package:duanju_app/remote/remote_server.dart';
import 'package:duanju_app/remote/scan_push_page.dart';
import 'package:duanju_app/sync/record_merge.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('脚本文件名校验：穿越/隐藏/错扩展名拒绝', () {
    expect(scriptPushIsPython('甲站.py'), isTrue);
    expect(scriptPushIsPython('乙站.JS'), isFalse);
    expect(scriptPushIsPython('../甲站.py'), isNull);
    expect(scriptPushIsPython('py/甲站.py'), isNull);
    expect(scriptPushIsPython(r'..\甲站.py'), isNull);
    expect(scriptPushIsPython('.hidden.py'), isNull);
    expect(scriptPushIsPython('甲站.txt'), isNull);
    expect(scriptPushIsPython('.py'), isNull);
    expect(scriptPushIsPython('甲站.py '), isNull);
  });

  test('同步备份保留接收端形态', () {
    final out = preserveDisplayModeInBackup(
      '{"displayMode":"phone","themeMode":"dark"}',
      'television',
    );
    expect(out, contains('"displayMode":"television"'));
    expect(out, contains('"themeMode":"dark"'));
  });

  test('扫码推送服务：令牌一次性/过期/刷新、脚本落盘与同名、旧配对作废', () async {
    HttpOverrides.global = null;
    final root = await Directory.systemTemp.createTemp('scan-push-305');
    addTearDown(() => root.delete(recursive: true));
    final store = await openStore({
      // 旧配对记忆：接线后必须清除作废。
      'remotePairToken': 'old-token',
      'remoteDeviceId': 'old-device',
      'remoteRememberedToken': 'old-remembered',
      'remoteRememberedHost': '192.168.1.8',
    });
    final receiver = RemoteReceiver.instance;
    var syncedBackup = '';
    await receiver.sync(
      store: store,
      television: true,
      onConfigUrl: (url) async => '已载入 $url',
      onSync:
          ({
            String? vodConfig,
            String? backup,
            RecordImportMode mode = RecordImportMode.merge,
            fullSync,
          }) async {
            syncedBackup = backup ?? '';
            return '播放记录与设置已同步';
          },
      onScript:
          ({
            required String name,
            required List<int> bytes,
            required bool overwrite,
          }) async {
            final isPython = scriptPushIsPython(name)!;
            final existing = File(
              '${root.path}/${isPython ? 'py' : 'js'}/$name',
            );
            if (!overwrite && await existing.exists()) {
              throw ScriptAlreadyExists(name);
            }
            await writeLocalResourceFile(
              rootPath: root.path,
              isPython: isPython,
              fileName: name,
              bytes: bytes,
            );
            return '脚本 $name 已保存';
          },
    );
    addTearDown(receiver.stop);
    for (final key in RemoteReceiver.legacyPairingKeys) {
      expect(store.preferences.containsKey(key), isFalse, reason: key);
    }
    if (!receiver.running || receiver.configUrls.isEmpty) {
      // CI 无局域网地址时服务起不来：不摆假二维码。
      expect(receiver.configUrls, isEmpty);
      return;
    }
    String local(String url) =>
        url.replaceFirst(RegExp(r'http://[^:/]+'), 'http://127.0.0.1');
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<(int, String)> request(
      String method,
      String url, [
      Object? body,
    ]) async {
      final req = await client.openUrl(method, Uri.parse(local(url)));
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final response = await req.close();
      return (response.statusCode, await utf8.decodeStream(response));
    }

    String pushUrl() => receiver.configUrls.first;
    String endpoint(String path) {
      final uri = Uri.parse(pushUrl());
      return 'http://${uri.authority}$path?t=${uri.queryParameters['t']}';
    }

    // 旧遥控端点已删：配对/状态/指令一律 404。
    for (final path in ['/pair', '/verify', '/state', '/cmd']) {
      final (status, _) = await request('POST', endpoint(path), {});
      expect(status, 404, reason: path);
    }
    // 令牌校验不作废。
    var (status, body) = await request('GET', endpoint('/push'));
    expect(status, 200);
    // 303 会话令牌不能冒用推送，推送令牌不能冒用 303。
    final session = receiver.beginScanInput(
      title: '发送地址',
      hint: '粘贴地址',
      placeholder: 'https://…',
      onSubmit: (_) async => 'ok',
    )!;
    final sessionUrl = receiver.scanInputUrls(session).first;
    final sessionUri = Uri.parse(sessionUrl);
    (status, _) = await request(
      'POST',
      'http://${sessionUri.authority}/sync?t=${sessionUri.queryParameters['t']}',
      {'backup': '{}'},
    );
    expect(status, 401, reason: '303 令牌冒用推送必须拒绝');
    (status, _) = await request('POST', endpoint('/input'), {
      'text': 'https://example.com/a.json',
    });
    expect(status, 410, reason: '推送令牌冒用 303 必须拒绝');
    receiver.endScanInput(session);

    // 脚本穿越/错扩展名/空文件拒绝，令牌保留可重试。
    for (final payload in [
      {
        'name': '../evil.py',
        'content': base64Encode([1]),
      },
      {
        'name': 'evil.txt',
        'content': base64Encode([1]),
      },
      {'name': '甲站.py', 'content': ''},
      {'name': '甲站.py', 'content': '!!!not-base64!!!'},
    ]) {
      (status, _) = await request('POST', endpoint('/script'), payload);
      expect(status, 400, reason: '$payload');
    }
    (status, _) = await request('GET', endpoint('/push'));
    expect(status, 200, reason: '失败后令牌保留');

    // 脚本落盘 Candy/py，本地资源扫描可见（站源页口径）。
    final oldUrl = pushUrl();
    (status, body) = await request('POST', endpoint('/script'), {
      'name': '甲站.py',
      'content': base64Encode(utf8.encode('class Spider: pass')),
    });
    expect(status, 200);
    expect(body, contains('甲站.py'));
    expect(File('${root.path}/py/甲站.py').existsSync(), isTrue);
    expect(
      scanLocalResourceSites(root).map((site) => site.name),
      contains('甲站'),
    );
    // 成功即作废：旧码再验 410。
    (status, _) = await request('GET', oldUrl.replaceFirst('/config', '/push'));
    expect(status, 410, reason: '成功后旧令牌作废');

    // 同名未确认 409 exists，确认覆盖后成功。
    (status, body) = await request('POST', endpoint('/script'), {
      'name': '甲站.py',
      'content': base64Encode(utf8.encode('class Spider: pass # v2')),
    });
    expect(status, 409);
    expect(body, contains('exists'));
    (status, _) = await request('POST', endpoint('/script'), {
      'name': '甲站.py',
      'content': base64Encode(utf8.encode('class Spider: pass # v2')),
      'overwrite': true,
    });
    expect(status, 200);
    expect(File('${root.path}/py/甲站.py').readAsStringSync(), contains('v2'));

    // 同步备份成功作废令牌。
    final syncUrl = endpoint('/sync');
    (status, body) = await request('POST', syncUrl, {
      'backup': '{"displayMode":"phone"}',
    });
    expect(status, 200);
    expect(syncedBackup, contains('phone'));
    (status, _) = await request('POST', syncUrl, {'backup': '{}'});
    expect(status, 401, reason: '同步成功后旧令牌作废');

    // 过期拒绝，刷新后旧码失效、新码可用。
    final expiring = endpoint('/push');
    receiver.debugExpireConfigToken();
    (status, _) = await request('GET', expiring);
    expect(status, 410, reason: '过期令牌拒绝');
    receiver.refreshConfigToken();
    (status, _) = await request('GET', expiring);
    expect(status, 410, reason: '刷新后旧码失效');
    (status, _) = await request('GET', endpoint('/push'));
    expect(status, 200, reason: '刷新后新码可用');
  });

  testWidgets('扫码推送 TV 页：无配对/遥控入口，有二维码与刷新', (tester) async {
    final store = await openStore();
    // 真实 socket 必须在 runAsync 区启动，fake-async 区会挂死。
    await tester.runAsync(
      () => RemoteReceiver.instance.sync(store: store, television: true),
    );
    addTearDown(() => RemoteReceiver.instance.stop());
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.television,
        child: MaterialApp(home: ScanPushPage(store: store)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('扫码推送'), findsWidgets);
    expect(find.textContaining('手机遥控'), findsNothing);
    expect(find.textContaining('配对码'), findsNothing);
    expect(find.textContaining('解除配对'), findsNothing);
    expect(find.textContaining('推到电视播放'), findsNothing);
    if (RemoteReceiver.instance.configUrls.isNotEmpty) {
      expect(find.text('刷新二维码'), findsOneWidget);
      // 接收卡与 TV 发送卡各一句旧配对作废说明。
      expect(find.textContaining('旧配对已作废'), findsWidgets);
    }
  });

  testWidgets('扫码推送手机页：手动粘贴地址兜底常在', (tester) async {
    final store = await openStore({RemoteReceiver.enabledKey: false});
    await RemoteReceiver.instance.stop();
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.phone,
        child: MaterialApp(home: ScanPushPage(store: store)),
      ),
    );
    await tester.pump();
    expect(find.text('推送到电视/电脑'), findsOneWidget);
    expect(find.textContaining('粘贴推送地址'), findsOneWidget);
    expect(find.textContaining('手机遥控'), findsNothing);
    expect(find.textContaining('配对码'), findsNothing);
  });

  testWidgets('扫码推送 TV 页：旧遥控关过沿用关闭时当场说明重开', (tester) async {
    // 旧版关过手机遥控：同一偏好键 false，升级后接收也关。
    final store = await openStore({RemoteReceiver.enabledKey: false});
    await RemoteReceiver.instance.stop();
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.television,
        child: MaterialApp(home: ScanPushPage(store: store)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('若以前关过手机遥控'), findsOneWidget);
    expect(find.textContaining('打开上方开关即可'), findsOneWidget);
  });

  test('TV 包剔相机权限、macOS 扫码未放开与注释对齐', () {
    final tvManifest = File(
      'android/app/src/tv/AndroidManifest.xml',
    ).readAsStringSync();
    expect(tvManifest, contains('android.permission.CAMERA'));
    expect(tvManifest, contains('tools:node="remove"'));
    // macOS 无相机用途说明：扫码不得放开（TCC 杀进程），
    // 注释与 Info.plist 必须写明，防日后误放开。
    final macPlist = File('macos/Runner/Info.plist').readAsStringSync();
    expect(macPlist, isNot(contains('<key>NSCameraUsageDescription</key>')));
    expect(macPlist, contains('TCC'));
    final page = File('lib/remote/scan_push_page.dart').readAsStringSync();
    expect(
      page,
      contains('bool get _canScan => Platform.isAndroid || Platform.isIOS;'),
    );
    expect(page, contains('NSCameraUsageDescription'));
  });
}
