import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/models.dart';
import 'package:duanju_app/remote/remote_server.dart';
import 'package:duanju_app/source_modules.dart';
import 'package:duanju_app/sync/sync_service.dart';
import 'package:duanju_app/sync/webdav_client.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/modules/modules_page.dart';
import 'package:duanju_app/ui/settings/sync_settings.dart';
import 'package:duanju_app/ui/widgets/choice_panel.dart';
import 'package:duanju_app/ui/widgets/focus_ring.dart';
import 'package:duanju_app/ui/widgets/form_text_field.dart';
import 'package:duanju_app/ui/widgets/scan_input_dialog.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 310 路A 焦点全修：扫码字段右键直达二维码钮、四签显式段、
/// 默认仓库 busy 保焦+成功落焦、扫码弹窗提交中 BACK 停止、
/// 数据中心异步行消失还焦。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  String? focusedLabel() => FocusManager.instance.primaryFocus?.debugLabel;

  Future<void> key(WidgetTester tester, LogicalKeyboardKey pressed) async {
    await tester.sendKeyEvent(pressed);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
  }

  Future<void> pumpTv(WidgetTester tester, Widget child) async {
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
          theme: ThemeData.dark(),
          home: Scaffold(
            body: Padding(padding: const EdgeInsets.all(24), child: child),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('扫码字段预填长地址：右键一键到二维码钮，左回字段，获焦光标置尾', (tester) async {
    final store = await openStore({RemoteReceiver.enabledKey: false});
    await RemoteReceiver.instance.stop();
    const address = 'https://example.com/very/long/config/address.json';
    final controller = TextEditingController(text: address)
      ..selection = const TextSelection.collapsed(offset: 0);
    final fieldFocus = FocusNode(debugLabel: 'config-field');
    addTearDown(controller.dispose);
    addTearDown(fieldFocus.dispose);
    await pumpTv(
      tester,
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextButton(onPressed: () {}, child: const Text('上方')),
          FormTextField(
            controller: controller,
            focusNode: fieldFocus,
            autofocus: true,
            url: true,
            scanStore: store,
            decoration: const InputDecoration(labelText: '手动地址'),
          ),
          TextButton(onPressed: () {}, child: const Text('下方')),
        ],
      ),
    );
    expect(focusedLabel(), 'config-field');
    expect(
      controller.selection.extentOffset,
      address.length,
      reason: '获焦光标置尾，不从头逐字走',
    );
    // 二维码钮有 FocusRing 白边 + debugLabel。
    final qr = find.byIcon(Icons.qr_code_2_rounded);
    expect(
      find.ancestor(of: qr, matching: find.byType(FocusRing)),
      findsOneWidget,
      reason: '二维码钮焦点白边',
    );
    // 光标挪到中间右键也一键到二维码钮，不逐字移光标。
    controller.selection = const TextSelection.collapsed(offset: 5);
    await key(tester, LogicalKeyboardKey.arrowRight);
    expect(focusedLabel(), 'scan-field-qr', reason: '右键直达二维码钮');
    await key(tester, LogicalKeyboardKey.arrowLeft);
    expect(focusedLabel(), 'config-field', reason: '左键回字段');
    // 上下离开字段（几何遍历/页面段表接管，不困在字段里）。
    await key(tester, LogicalKeyboardKey.arrowDown);
    expect(focusedLabel(), isNot('config-field'), reason: '下键离开字段');
    expect(find.text('下方'), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('全部站源四签显式段：上落当前签、左右逐签、OK 切组不抢焦、下回网格', (tester) async {
    final store = await openStore({RemoteReceiver.enabledKey: false});
    await RemoteReceiver.instance.stop();
    final headerController = TextEditingController(
      text: 'https://example.com/config.json',
    );
    addTearDown(headerController.dispose);
    ChoiceOption<String> option(String group, int i) =>
        ChoiceOption('$group-$i', '$group 站$i', group: group);
    await pumpTv(
      tester,
      Builder(
        builder: (context) => FilledButton(
          autofocus: true,
          onPressed: () => showChoicePanel<String>(
            context: context,
            title: '全部站源',
            options: [
              for (final group in ['模块', 'Python', 'JS', '在线'])
                for (var i = 0; i < 5; i++) option(group, i),
            ],
            selected: 'JS-1',
            grid: ChoiceGrid.sources,
            fixedGroups: const ['模块', 'Python', 'JS', '在线'],
            showAllGroup: false,
            header: FormTextField(
              controller: headerController,
              url: true,
              scanStore: store,
              decoration: const InputDecoration(labelText: '配置地址'),
            ),
            action: (
              label: '打开模块',
              icon: Icons.extension_rounded,
              onPressed: () {},
            ),
          ),
          child: const Text('打开站源'),
        ),
      ),
    );
    await key(tester, LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('全部站源'), findsOneWidget);
    expect(focusedLabel(), 'choice-cell|JS|1', reason: '首焦当前站源格');
    // 网格首行上键落当前签 JS，不几何落错签。
    await key(tester, LogicalKeyboardKey.arrowUp);
    expect(focusedLabel(), 'choice-group|JS', reason: '上落当前签');
    // 左右逐签、边缘停住。
    await key(tester, LogicalKeyboardKey.arrowRight);
    expect(focusedLabel(), 'choice-group|在线');
    await key(tester, LogicalKeyboardKey.arrowRight);
    expect(focusedLabel(), 'choice-group|在线', reason: '右边缘停住');
    // OK 切组不抢焦：焦点仍在签上，下键才回网格。
    await key(tester, LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 120));
    expect(focusedLabel(), 'choice-group|在线', reason: 'OK 切组不抢焦');
    expect(find.text('在线 站0'), findsOneWidget);
    await key(tester, LogicalKeyboardKey.arrowDown);
    expect(focusedLabel(), 'choice-cell|在线|0', reason: '下回网格首格');
    // 网格内左右逐格、上下逐行。
    await key(tester, LogicalKeyboardKey.arrowRight);
    expect(focusedLabel(), 'choice-cell|在线|1');
    await key(tester, LogicalKeyboardKey.arrowDown);
    expect(focusedLabel(), 'choice-cell|在线|4', reason: '312抽屉3列下键同列下一行');
    await key(tester, LogicalKeyboardKey.arrowUp);
    expect(focusedLabel(), 'choice-cell|在线|1');
    await key(tester, LogicalKeyboardKey.arrowUp);
    expect(focusedLabel(), 'choice-group|在线', reason: '首行上键回当前签');
    // 切到空签也不悬空：左到模块 OK 后下键回其网格。
    await key(tester, LogicalKeyboardKey.arrowLeft);
    await key(tester, LogicalKeyboardKey.arrowLeft);
    await key(tester, LogicalKeyboardKey.arrowLeft);
    expect(focusedLabel(), 'choice-group|模块');
    await key(tester, LogicalKeyboardKey.arrowLeft);
    expect(focusedLabel(), 'choice-group|模块', reason: '左边缘停住');
    await key(tester, LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 120));
    expect(focusedLabel(), 'choice-group|模块');
    await key(tester, LogicalKeyboardKey.arrowDown);
    expect(focusedLabel(), 'choice-cell|模块|0');
    // 头部字段下键落当前签，不跳格/落错签。
    await key(tester, LogicalKeyboardKey.arrowUp);
    expect(focusedLabel(), 'choice-group|模块');
    await key(tester, LogicalKeyboardKey.arrowUp);
    // 上键进头部区（字段或其二维码钮），再下键回当前签。
    expect(
      focusedLabel(),
      anyOf('scan-field-qr', isNot(startsWith('choice-'))),
      reason: '签上键进头部',
    );
    if (focusedLabel() == 'scan-field-qr') {
      await key(tester, LogicalKeyboardKey.arrowLeft);
    }
    await key(tester, LogicalKeyboardKey.arrowDown);
    expect(focusedLabel(), 'choice-group|模块', reason: '头部下键回当前签');
    debugDefaultTargetPlatformOverride = null;
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('扫码弹窗提交中 BACK 请求停止不关弹窗', (tester) async {
    HttpOverrides.global = null;
    final store = await openStore();
    final receiver = RemoteReceiver.instance;
    await tester.runAsync(() => receiver.sync(store: store, television: true));
    addTearDown(receiver.stop);
    if (!receiver.running) {
      // CI 无局域网地址无法造提交中会话，明说跳过不断言假绿。
      debugPrint('scan dialog BACK test skipped: receiver not running');
      return;
    }
    final gate = Completer<void>();
    var submitStarted = false;
    await pumpTv(
      tester,
      Builder(
        builder: (context) => FilledButton(
          autofocus: true,
          onPressed: () => showScanInputDialog(
            context,
            store: store,
            title: '发送地址到糖果',
            hint: '粘贴地址发送',
            placeholder: 'https://…',
            onSubmit: (text) async {
              submitStarted = true;
              await gate.future;
              return '已填入电视';
            },
          ),
          child: const Text('打开扫码'),
        ),
      ),
    );
    await key(tester, LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 300));
    final urlFinder = find.textContaining('/input?t=');
    expect(urlFinder, findsOneWidget);
    final pageUrl = tester.widget<Text>(urlFinder).data!;
    final local = pageUrl.replaceFirst(
      RegExp(r'http://[^:/]+'),
      'http://127.0.0.1',
    );
    // 真 HTTP 在 runAsync 里发并等提交进入 onSubmit；
    // 响应 future 先存下，BACK 断言后再放行 gate 收尾。
    Future<int>? posted;
    await tester.runAsync(() async {
      posted = () async {
        final client = HttpClient();
        try {
          final request = await client.postUrl(Uri.parse(local));
          request.headers.contentType = ContentType.json;
          request.write(jsonEncode({'text': 'example.com/x.json'}));
          final response = await request.close();
          await utf8.decodeStream(response);
          return response.statusCode;
        } finally {
          client.close(force: true);
        }
      }();
      for (var i = 0; i < 100 && !submitStarted; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    });
    expect(submitStarted, isTrue, reason: '手机提交已进入处理');
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('停止载入'), findsOneWidget);
    // BACK/ESC：请求停止、弹窗不关，后台不裸跑换接口。
    await key(tester, LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('扫码输入'), findsOneWidget, reason: '提交中 BACK 不关弹窗');
    expect(receiver.scanCancelRequested, isTrue, reason: 'BACK 请求停止载入');
    gate.complete();
    await tester.pump(const Duration(milliseconds: 100));
    expect(await tester.runAsync(() => posted!), 200);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('扫码输入'), findsNothing, reason: '处理完弹窗自动关');
    debugDefaultTargetPlatformOverride = null;
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('默认仓库 busy 保焦、成功节点拆除后落焦不悬空', (tester) async {
    final repository = _SlowIndexRepository();
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await openStore({'transformed': true});
    await tester.pumpWidget(
      AppScope(
        repository: repository,
        formFactor: FormFactor.television,
        child: MaterialApp(home: ModulesPage(store: store)),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('仓库与接口').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.ensureVisible(find.text('官方仓库'));
    await tester.pump();
    // 遥控落到官方仓库钮并 OK。
    final button = tester.widget<OutlinedButton>(
      find.ancestor(
        of: find.text('官方仓库'),
        matching: find.byType(OutlinedButton),
      ),
    );
    expect(button.focusNode?.debugLabel, 'modules-default-repo-official');
    button.focusNode!.requestFocus();
    await tester.pump();
    await key(tester, LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 120));
    expect(repository.requested, contains(officialModuleIndexUrl));
    expect(
      focusedLabel(),
      'modules-default-repo-official',
      reason: 'busy 中保焦不掉 scope',
    );
    repository.gate.complete();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('官方仓库'), findsNothing, reason: '成功后默认仓库区拆除');
    final primary = FocusManager.instance.primaryFocus;
    expect(primary, isNotNull);
    expect(primary, isNot(isA<FocusScopeNode>()), reason: '成功后焦点不悬空');
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('数据中心异步行消失还焦：清配置后落 WebDAV 行', (tester) async {
    tester.view.physicalSize = const Size(1280, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await openStore();
    final service = SyncService(
      passwordStore: _MemoryPasswordStore(),
      transportFactory: (_, _, _) => _MemoryTransport(),
    );
    addTearDown(service.dispose);
    await service.attach(store, moduleIds: () async => const ['hongguo']);
    await service.saveConfig(
      url: 'https://dav.example.com/dav/',
      username: 'user',
      password: 'secret',
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: SyncSettingsCard(
              store: store,
              open: (_, _) {},
              service: service,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final nowTile = find.byKey(const ValueKey('sync-now'));
    final listTile = tester.widget<ListTile>(
      find.descendant(of: nowTile, matching: find.byType(ListTile)),
    );
    listTile.focusNode!.requestFocus();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus, same(listTile.focusNode));
    // 异步清配置：configured 行整批消失，正聚焦行被拆。
    await service.clearConfig();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const ValueKey('sync-now')), findsNothing);
    expect(focusedLabel(), 'sync-webdav-focus', reason: '行消失还焦 WebDAV 行');
    await tester.pump(const Duration(milliseconds: 500));
  }, timeout: const Timeout(Duration(seconds: 90)));
}

class _SlowIndexRepository extends FakeRepository {
  final requested = <String>[];
  final gate = Completer<void>();

  @override
  Future<ModuleStore> moduleIndex({String url = ''}) async {
    requested.add(url);
    await gate.future;
    return const ModuleStore([]);
  }
}

class _MemoryPasswordStore implements SyncPasswordStore {
  String? value;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String password) async => value = password;

  @override
  Future<void> delete() async => value = null;
}

class _MemoryTransport implements SyncTransport {
  @override
  Future<SyncRemoteData?> fetch({Future<void>? cancelSignal}) async => null;

  @override
  Future<void> store(
    String value, {
    String? ifMatch,
    bool createOnly = false,
    Future<void>? cancelSignal,
  }) async {}
}
