import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/detail_cache.dart';
import 'package:duanju_app/local_config_paths.dart';
import 'package:duanju_app/local_resources.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/remote/remote_protocol.dart';
import 'package:duanju_app/remote/remote_server.dart';
import 'package:duanju_app/remote/scan_push_page.dart';
import 'package:duanju_app/smart_load.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/widgets/desktop_drop_import.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'support/fakes.dart';

DramaDetail _detail(Drama show) => DramaDetail(show, [
  Episode({'id': 'ep-1', 'currentEpisode': 1}, 1),
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('P1-1 脚本上限三处同口径，9MiB 爬虫扫描可见', () async {
    expect(scriptPushMaxBytes, smartLoadScriptMaxBytes);
    expect(dropScriptMaxBytes, smartLoadScriptMaxBytes);
    final root = await Directory.systemTemp.createTemp('f1-big-script');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/py/大站.py');
    await file.parent.create(recursive: true);
    await file.writeAsString('class Spider: pass\n#${'x' * (9 * 1024 * 1024)}');
    expect(
      scanLocalResourceSites(root).map((site) => site.name),
      contains('大站'),
    );
  });

  test('P1-1 不可见脚本落盘前拒绝，不报成功', () async {
    final root = await Directory.systemTemp.createTemp('f1-invisible');
    addTearDown(() => root.delete(recursive: true));
    expect(
      localScriptRejectReason('工具.py', utf8.encode('def helper(): pass')),
      contains('不像爬虫脚本'),
    );
    expect(
      localScriptRejectReason('__init__.py', utf8.encode('class Spider: pass')),
      contains('保留文件名'),
    );
    expect(localScriptRejectReason('甲站.py', const []), contains('为空'));
    await expectLater(
      writeLocalResourceFile(
        rootPath: root.path,
        isPython: true,
        fileName: '工具.py',
        bytes: utf8.encode('def helper(): pass'),
      ),
      throwsFormatException,
    );
    expect(File('${root.path}/py/工具.py').existsSync(), isFalse);
    // 合格脚本落盘后扫描校验命中。
    await writeLocalResourceFile(
      rootPath: root.path,
      isPython: true,
      fileName: '甲站.py',
      bytes: utf8.encode('class Spider: pass'),
    );
    final scan = LocalResourceScan(
      rootPath: root.path,
      sites: scanLocalResourceSites(root),
    );
    expect(
      scanContainsLocalScript(scan, isPython: true, name: '甲站.py'),
      isTrue,
    );
    expect(
      scanContainsLocalScript(scan, isPython: true, name: '乙站.py'),
      isFalse,
    );
  });

  test('P2-5 同名副本查全部扫描目录（含目录大小写变体）', () async {
    final base = await Directory.systemTemp.createTemp('f1-copies');
    addTearDown(() => base.delete(recursive: true));
    final primary = '${base.path}/Downloads/Candy';
    final legacy = '${base.path}/elsewhere/Candy';
    for (final path in ['$primary/py/甲站.py', '$legacy/Py/甲站.py']) {
      final file = File(path);
      await file.parent.create(recursive: true);
      await file.writeAsString('class Spider: pass');
    }
    final copies = localScriptCopies(
      [primary, legacy],
      isPython: true,
      name: '甲站.py',
    );
    expect(copies, hasLength(2));
    // 删全部副本后不复活：合并扫描无此站。
    for (final copy in copies) {
      await copy.delete();
    }
    expect(scanCandyRoots([primary, legacy]).sites, isEmpty);
  });

  test('P1-3 相对 config 按实际扫描根解析，不猜兄弟目录', () async {
    final base = await Directory.systemTemp.createTemp('f1-config-roots');
    addTearDown(() => base.delete(recursive: true));
    final primary = '${base.path}/Downloads/Candy';
    final sibling = '${base.path}/Documents/Candy';
    final legacy = '${base.path}/container/elsewhere/Candy';
    for (final root in [primary, sibling, legacy]) {
      await Directory(root).create(recursive: true);
    }
    await File('$sibling/我的接口.json').writeAsString('{"sites":[]}');
    await File('$legacy/我的接口.json').writeAsString('{"sites":[]}');
    // 传实际扫描根：找到非兄弟的旧目录 config。
    expect(
      resolveLocalConfigInput(
        '我的接口.json',
        primary,
        rootPaths: [primary, legacy],
      ),
      '$legacy/我的接口.json',
    );
    // 不传扫描根：不猜兄弟目录，仍按主目录解析。
    expect(resolveLocalConfigInput('我的接口.json', primary), '$primary/我的接口.json');
  });

  test('P2-7 清历史/开无痕清详情缓存', () async {
    final store = await openStore();
    final show = drama('a', title: '剧甲');
    final cache = DetailCacheStore(store.files, store.profile.id);
    await cache.put(_detail(show));
    expect(await cache.peek(show), isNotNull);
    await store.clearHistory();
    expect(await cache.peek(show), isNull);

    await cache.put(_detail(show));
    await store.setIncognitoBrowse('all');
    expect(await cache.peek(show), isNull);
  });

  test('P2-7 同步恢复覆盖后清详情缓存（真实文件）', () async {
    final store = await openStore(const {}, null, temporaryFiles());
    final show = drama('a', title: '剧甲');
    final cache = DetailCacheStore(store.files, store.profile.id);
    await cache.put(_detail(show));
    final backup = await store.exportBackup();
    await store.importBackup(backup);
    expect(await cache.peek(show), isNull);
  });

  test('P3 重置全部设置清接收开关偏好', () async {
    final store = await openStore();
    await store.preferences.setBool(RemoteReceiver.enabledKey, true);
    await store.resetAllSettings();
    expect(store.preferences.getBool(RemoteReceiver.enabledKey), isNull);
  });

  test('P2-8 临时开启不落盘，离页恢复关闭', () async {
    HttpOverrides.global = null;
    final store = await openStore();
    final receiver = RemoteReceiver.instance;
    await receiver.stop();
    await receiver.enableForSession(store, television: false);
    expect(receiver.sessionEnabled, isTrue);
    expect(store.preferences.getBool(RemoteReceiver.enabledKey), isNull);
    await receiver.endSession(store, television: false);
    expect(receiver.sessionEnabled, isFalse);
    expect(receiver.running, isFalse);
    expect(store.preferences.getBool(RemoteReceiver.enabledKey), isNull);
  });

  test('P1-2 /push 验令牌同时验接收资格', () async {
    HttpOverrides.global = null;
    final store = await openStore(viewerPreferences);
    expect(store.profile.admin, isFalse);
    final receiver = RemoteReceiver.instance;
    await receiver.sync(store: store, television: true);
    addTearDown(receiver.stop);
    if (!receiver.running || receiver.configUrls.isEmpty) return;
    final uri = Uri.parse(receiver.configUrls.first);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.getUrl(
      Uri.parse(
        'http://127.0.0.1:${uri.port}/push?t=${uri.queryParameters['t']}',
      ),
    );
    final response = await request.close();
    final body = await utf8.decodeStream(response);
    expect(response.statusCode, HttpStatus.forbidden);
    expect(body, contains('不能接收'));
  });

  testWidgets('P1-2 手机非管理员接收卡空态、无二维码死入口', (tester) async {
    final store = await openStore({
      ...viewerPreferences,
      RemoteReceiver.enabledKey: false,
    });
    await tester.runAsync(() => RemoteReceiver.instance.stop());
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
    expect(find.textContaining('二维码不显示'), findsOneWidget);
    expect(find.byType(QrImageView), findsNothing);
    final toggle = tester.widget<Switch>(find.byType(Switch));
    expect(toggle.onChanged, isNull);
  });

  testWidgets('P2-8 手机配置入口不自动变接收端', (tester) async {
    final store = await openStore();
    await tester.runAsync(() => RemoteReceiver.instance.stop());
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.phone,
        child: MaterialApp(home: ScanPushPage(store: store, configPush: true)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(RemoteReceiver.instance.running, isFalse);
    expect(RemoteReceiver.instance.sessionEnabled, isFalse);
    expect(store.preferences.getBool(RemoteReceiver.enabledKey), isNull);
  });

  testWidgets('P2-4 TV 发送半边：手填地址推配置记录，无脚本假入口', (tester) async {
    final store = await openStore({RemoteReceiver.enabledKey: false});
    await tester.runAsync(() => RemoteReceiver.instance.stop());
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
    expect(find.text('推送到手机/电脑'), findsOneWidget);
    expect(find.textContaining('遥控键盘填到下方'), findsOneWidget);
    expect(find.textContaining('填接收设备推送地址'), findsOneWidget);
    expect(find.text('扫一扫'), findsNothing);
    expect(find.textContaining('推送脚本文件'), findsNothing);
  });
}
