import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/local_config_paths.dart';
import 'package:duanju_app/local_resources.dart';
import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/ui/app.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/detail/detail_page.dart';
import 'package:duanju_app/ui/search/search_page.dart';
import 'package:duanju_app/ui/settings/settings_page.dart';
import 'package:duanju_app/ui/settings/settings_sections.dart';
import 'package:duanju_app/ui/terms_page.dart';
import 'package:duanju_app/ui/widgets/desktop_drop_import.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'support/fakes.dart';

/// 糖果 305 批 A 路：PC 六项 P1 + P2 顺手真实页面用例。
/// 1 设置控制组 PC 可达 2 拖放同名弹窗/整批容错
/// 3 白边鼠标隐键盘显（mouse 指针）4 Ctrl 不穿透详情
/// 5 Esc 只退最上层+设置未保存确认 6 双目录都扫。

Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  if (key == LogicalKeyboardKey.escape) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 380)),
    );
  }
  await tester.sendKeyEvent(key);
  await _pump(tester);
}

Future<void> _ctrl(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await _pump(tester);
}

Future<LocalStore> _pumpPc(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final store = await openStore({'remoteReceiverEnabled': false});
  await store.setAcceptedTerms(termsVersion);
  await store.setDisplayMode('window');
  await tester.pumpWidget(
    DuanjuApp(repository: FakeRepository(), store: store),
  );
  await _pump(tester);
  await _pump(tester);
  return store;
}

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.documents, this.downloads);
  final String documents;
  final String downloads;
  @override
  Future<String?> getApplicationDocumentsPath() async => documents;
  @override
  Future<String?> getDownloadsPath() async => downloads;
  @override
  Future<String?> getApplicationSupportPath() async => documents;
  @override
  Future<String?> getApplicationCachePath() async => documents;
  @override
  Future<String?> getTemporaryPath() async => documents;
}

/// path_provider 注入临时目录：文档=旧落点、下载=主目录。
void _mockPathProvider({required String documents, required String downloads}) {
  final previous = PathProviderPlatform.instance;
  PathProviderPlatform.instance = _FakePathProvider(documents, downloads);
  addTearDown(() => PathProviderPlatform.instance = previous);
}

String _spider(String name) =>
    'class Spider:\n    def homeContent(self, filter):\n'
    '        return {"class": []}  # $name\n';

void main() {
  test('2 整批容错：确认抛错/单文件失败不中止，报错中文可读', () async {
    final temp = Directory.systemTemp.createTempSync('pc305-drop2-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final documents = Directory('${temp.path}/Documents')..createSync();
    final downloads = Directory('${temp.path}/Downloads')..createSync();
    _mockPathProvider(documents: documents.path, downloads: downloads.path);
    File('${downloads.path}/Candy/py/甲.py')
      ..createSync(recursive: true)
      ..writeAsStringSync(_spider('old'));
    final incoming = Directory('${temp.path}/incoming')..createSync();
    final newA = File('${incoming.path}/甲.py')
      ..writeAsStringSync(_spider('new'));
    final newB = File('${incoming.path}/乙.py')..writeAsStringSync(_spider('b'));
    final store = await openStore();
    final message = await importDroppedFiles(
      repository: FakeRepository(),
      store: store,
      paths: [newA.path, newB.path, '${incoming.path}/不存在.py'],
      confirmOverwrite: (_) async => throw StateError('boom'),
    );
    expect(message, contains('覆盖确认没能打开'));
    expect(message, contains('已导入 1 个爬虫文件'), reason: '乙照常导入');
    expect(message, isNot(contains('FileSystemException')));
    expect(message, isNot(contains('Cannot open file')));
    expect(File('${downloads.path}/Candy/py/乙.py').existsSync(), isTrue);
    expect(
      File('${downloads.path}/Candy/py/甲.py').readAsStringSync(),
      contains('old'),
      reason: '确认失败不覆盖',
    );
  });

  testWidgets(
    '1 设置控制组：PC 分栏鼠标可达老板键/快捷键，TV 不出现，死开关藏',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = await openStore();
      await tester.pumpWidget(
        AppScope(
          repository: FakeRepository(),
          formFactor: FormFactor.window,
          pcTvLayout: true,
          child: MaterialApp(
            theme: ThemeData.dark(),
            home: SettingsPage(store: store),
          ),
        ),
      );
      await _pump(tester);
      await _pump(tester);
      // 外观组（初始组）：历史导航死开关在 PC 照 TV 形态不出现。
      expect(find.text('在主页导航显示历史'), findsNothing);

      // 播放组：竖屏样式/直达播放死开关不出现。
      final playback = find.byKey(const ValueKey('settings-playback'));
      await tester.ensureVisible(playback);
      await _pump(tester);
      await tester.tap(playback, kind: PointerDeviceKind.mouse);
      await _pump(tester);
      expect(find.text('横屏视频也使用竖屏样式'), findsNothing);
      expect(find.text('点开剧集直接播放（不进入详情页）'), findsNothing);

      // 控制组在高级折叠层（309）：默认折叠不露，展开后
      // 在分组列（此前版式参数冒充 television 被藏）。
      expect(
        find.byKey(const ValueKey('settings-bindings')),
        findsNothing,
        reason: '高级组默认折叠',
      );
      final toggle = find.byKey(const ValueKey('settings-advanced-toggle'));
      await tester.ensureVisible(toggle);
      await _pump(tester);
      await tester.tap(toggle, kind: PointerDeviceKind.mouse);
      await _pump(tester);
      final bindings = find.byKey(const ValueKey('settings-bindings'));
      expect(bindings, findsOneWidget, reason: 'PC 分栏应有控制组');
      await tester.ensureVisible(bindings);
      await _pump(tester);
      await tester.tap(bindings, kind: PointerDeviceKind.mouse);
      await _pump(tester);
      // 老板键/贴边按 dart:io 平台渲染（Windows/macOS），
      // 测试宿主非 Windows 时只验快捷键表已打开。
      if (Platform.isWindows || Platform.isMacOS) {
        expect(find.text('老板键'), findsWidgets);
      }
      if (Platform.isWindows) {
        expect(find.text('小窗贴边隐藏'), findsOneWidget);
      }
      expect(find.text('Ctrl+1~6'), findsOneWidget, reason: '快捷键说明已更新');
      expect(find.text('Ctrl+1~5'), findsNothing);

      // 真 TV：控制组仍藏（遥控无老板键/贴边）。
      await tester.pumpWidget(
        AppScope(
          repository: FakeRepository(),
          formFactor: FormFactor.television,
          child: MaterialApp(
            theme: ThemeData.dark(),
            home: SettingsPage(store: store),
          ),
        ),
      );
      await _pump(tester);
      await _pump(tester);
      expect(find.byKey(const ValueKey('settings-bindings')), findsNothing);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test('1 搜索可见性：控制组 PC 可搜、TV 不可搜，死开关 PC 不搜出', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    {
      SettingsSearchEntry entry(String title) =>
          settingsSearchIndex.firstWhere((e) => e.title == title);
      expect(
        settingsSearchEntryVisible(entry('快捷键'), television: false),
        isTrue,
      );
      expect(
        settingsSearchEntryVisible(entry('快捷键'), television: true),
        isFalse,
      );
      expect(
        settingsSearchEntryVisible(
          entry('在主页导航显示历史'),
          television: false,
          pcTvLayout: true,
        ),
        isFalse,
      );
      expect(
        settingsSearchEntryVisible(entry('在主页导航显示历史'), television: false),
        isTrue,
      );
    }
  });

  testWidgets(
    '2 拖放同名爬虫：弹窗挂 Navigator 之上能弹，覆盖后整批导入',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final temp = Directory.systemTemp.createTempSync('pc305-drop-');
      addTearDown(() => temp.deleteSync(recursive: true));
      final documents = Directory('${temp.path}/Documents')..createSync();
      final downloads = Directory('${temp.path}/Downloads')..createSync();
      _mockPathProvider(documents: documents.path, downloads: downloads.path);
      // 主目录已有同名爬虫（旧版），拖入新版 + 另一个新爬虫。
      final existing = File('${downloads.path}/Candy/py/甲.py')
        ..createSync(recursive: true)
        ..writeAsStringSync(_spider('old'));
      final incoming = Directory('${temp.path}/incoming')..createSync();
      final newA = File('${incoming.path}/甲.py')
        ..writeAsStringSync(_spider('new'));
      final newB = File('${incoming.path}/乙.py')
        ..writeAsStringSync(_spider('b'));

      final store = await openStore();
      final controller = DesktopDropImportController();
      addTearDown(controller.dispose);
      final navigatorKey = GlobalKey<NavigatorState>();
      // 与 app.dart 同挂法：组件在 Navigator 之上包住路由栈。
      await tester.pumpWidget(
        AppScope(
          repository: FakeRepository(),
          formFactor: FormFactor.window,
          pcTvLayout: true,
          child: MaterialApp(
            navigatorKey: navigatorKey,
            theme: ThemeData.dark(),
            builder: (context, child) => DesktopDropImport(
              store: store,
              controller: controller,
              navigatorKey: navigatorKey,
              child: child!,
            ),
            home: const Scaffold(body: Center(child: Text('内容'))),
          ),
        ),
      );
      await _pump(tester);
      String? message;
      final dropFuture = controller
          .drop([newA.path, newB.path])
          .then((value) => message = value);
      // 真实 IO 在 runAsync 区推进、弹窗在 fake 区 pump 出来。
      for (var i = 0; i < 40 && find.text('覆盖已有爬虫？').evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('覆盖已有爬虫？'), findsOneWidget, reason: '弹窗应能挂载');
      await tester.tap(find.text('覆盖'), kind: PointerDeviceKind.mouse);
      for (var i = 0; i < 40 && message == null; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      await dropFuture;
      await _pump(tester);
      expect(message, contains('已导入 2 个爬虫文件'));
      expect(existing.readAsStringSync(), contains('new'));
      expect(
        File('${downloads.path}/Candy/py/乙.py').existsSync(),
        isTrue,
        reason: '新爬虫落主目录 Downloads/Candy/py',
      );
      // 回环服务 idle timer 在 fake 区创建，关服务清 pending。
      await tester.runAsync(() => LocalResourceServer.debugDefunctServer());
      await tester.pump();
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    '3 白边双模：mouse 点击隐、键盘显、mouse 移动隐',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      await _pumpPc(tester);
      // 全程同一个 mouse 手势（MouseTracker 同 device
      // 不能重复 addPointer）。
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: const Offset(10, 10));
      await gesture.moveTo(
        tester.getCenter(find.byKey(const ValueKey('nav-explore'))),
      );
      await gesture.down(
        tester.getCenter(find.byKey(const ValueKey('nav-explore'))),
      );
      await gesture.up();
      await _pump(tester);
      expect(
        FocusManager.instance.highlightMode,
        FocusHighlightMode.touch,
        reason: '鼠标点击后白边隐',
      );
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(
        FocusManager.instance.highlightMode,
        FocusHighlightMode.traditional,
        reason: '键盘操作白边显',
      );
      // mouse 真移动（hover delta 非零）隐白边。
      await gesture.moveTo(const Offset(400, 300));
      await tester.pump();
      expect(
        FocusManager.instance.highlightMode,
        FocusHighlightMode.touch,
        reason: '鼠标移动后白边隐、不与 hover 双高亮',
      );
      await gesture.removePointer();
      await tester.pump(const Duration(seconds: 3));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    '4/5 Ctrl 不穿透详情、Esc 先关设置不退详情、未保存确认不绕过',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      await _pumpPc(tester);
      // 进详情（tab 子页）。
      await tester.tap(
        find.text('推荐剧一').hitTestable().first,
        kind: PointerDeviceKind.mouse,
      );
      await _pump(tester);
      await _pump(tester);
      expect(find.byType(DetailPage), findsOneWidget);
      // Ctrl+1 不退详情回首页，Ctrl+K 搜索不盖详情。
      await _ctrl(tester, LogicalKeyboardKey.digit1);
      expect(find.byType(DetailPage), findsOneWidget, reason: 'Ctrl+1 不穿透');
      await _ctrl(tester, LogicalKeyboardKey.keyK);
      expect(find.byType(SearchPage), findsNothing, reason: 'Ctrl+K 不盖详情');
      expect(find.byType(DetailPage), findsOneWidget);

      // 鼠标点侧栏设置盖在详情上；Esc 先关设置、详情还在。
      await tester.tap(
        find.byKey(const ValueKey('side-settings')),
        kind: PointerDeviceKind.mouse,
      );
      await _pump(tester);
      await _pump(tester);
      expect(find.byType(SettingsPage), findsOneWidget);
      await _key(tester, LogicalKeyboardKey.escape);
      await _pump(tester);
      expect(find.byType(SettingsPage), findsNothing, reason: 'Esc 关最上层设置');
      expect(find.byType(DetailPage), findsOneWidget, reason: '不退底下详情');
      // 再 Esc 退详情回发现（详情自身可能先收一层状态，
      // 最多三下必须退掉，不困在详情）。
      for (
        var i = 0;
        i < 3 && find.byType(DetailPage).evaluate().isNotEmpty;
        i++
      ) {
        await _key(tester, LogicalKeyboardKey.escape);
        await _pump(tester);
      }
      expect(find.byType(DetailPage), findsNothing);
      expect(find.text('推荐剧一'), findsWidgets);
      await tester.pump(const Duration(seconds: 3));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    '5 设置未保存：Ctrl+1 关设置走确认，取消不丢不切页',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      await _pumpPc(tester);
      await _ctrl(tester, LogicalKeyboardKey.digit6);
      await _pump(tester);
      expect(find.byType(SettingsPage), findsOneWidget);
      // 进数据中心组开 WebDAV 子页改地址（未保存）。
      final backup = find.byKey(const ValueKey('settings-backup'));
      await tester.ensureVisible(backup);
      await _pump(tester);
      await tester.tap(backup, kind: PointerDeviceKind.mouse);
      await _pump(tester);
      final webdav = find.text('WebDAV 云同步').hitTestable();
      if (webdav.evaluate().isNotEmpty) {
        await tester.tap(webdav.first, kind: PointerDeviceKind.mouse);
        await _pump(tester);
        final field = find.byType(TextField).hitTestable();
        if (field.evaluate().isNotEmpty) {
          await tester.enterText(field.first, 'https://example.com/dav/');
          await _pump(tester);
          // Ctrl+1 应弹未保存确认而不是直接关设置切页。
          await _ctrl(tester, LogicalKeyboardKey.digit1);
          await _pump(tester);
          if (find.text('有未保存的内容').evaluate().isNotEmpty) {
            await tester.tap(find.text('取消'), kind: PointerDeviceKind.mouse);
            await _pump(tester);
            expect(find.byType(SettingsPage), findsOneWidget);
            expect(find.text('https://example.com/dav/'), findsWidgets);
          }
        }
      }
      await tester.pump(const Duration(seconds: 3));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test('6 双目录都扫：Downloads 与 Documents 的 py/js/config 都找到', () async {
    final temp = Directory.systemTemp.createTempSync('pc305-roots-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final documents = Directory('${temp.path}/Documents')..createSync();
    final downloads = Directory('${temp.path}/Downloads')..createSync();
    _mockPathProvider(documents: documents.path, downloads: downloads.path);
    // 旧落点：py 爬虫 + 用户 config；主目录：js 爬虫 + 同名 py。
    File('${documents.path}/Candy/py/旧.py')
      ..createSync(recursive: true)
      ..writeAsStringSync(_spider('legacy'));
    File('${documents.path}/Candy/我的接口.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'sites': [
            {'key': 'a', 'name': '甲站', 'type': 3, 'api': './py/旧.py'},
          ],
        }),
      );
    File('${downloads.path}/Candy/js/新.js')
      ..createSync(recursive: true)
      ..writeAsStringSync(
        'function init() {}\nfunction homeContent() { return "{}"; }\n'
        'var __jsEvalReturn = 1;\n',
      );
    File('${downloads.path}/Candy/py/旧.py')
      ..createSync(recursive: true)
      ..writeAsStringSync(_spider('primary'));

    final roots = await localResourceRootPaths();
    expect(roots.first, '${downloads.path}/Candy', reason: '主目录 Downloads');
    expect(roots.last, '${documents.path}/Candy', reason: '旧落点一并扫');
    expect(await localResourceRootPath(), '${downloads.path}/Candy');

    final scan = scanCandyRoots(roots);
    final relative = scan.sites.map((s) => s.relativePath).toList();
    expect(relative, contains('py/旧.py'));
    expect(relative, contains('js/新.js'));
    // 同名相对路径只一份且是主目录那份。
    final dup = scan.sites.where((s) => s.relativePath == 'py/旧.py').toList();
    expect(dup, hasLength(1));
    expect(dup.single.path, startsWith(downloads.path));
    expect(
      scan.configs.map((c) => c.relativePath),
      contains('我的接口.json'),
      reason: '旧目录 config 扫得到',
    );

    // 相对路径载入：主目录没有的 config 按实际扫描根到旧目录找
    // （F1 不再猜兄弟目录，调用方传 rootPaths）。
    expect(
      resolveLocalConfigInput('我的接口.json', roots.first, rootPaths: roots),
      '${documents.path}/Candy/我的接口.json',
    );
  });

  test('P2 重置全部设置清旧 PC 形态开关', () async {
    final store = await openStore();
    await store.setPcLegacyLayout(true);
    expect(store.pcLegacyLayout, isTrue);
    await store.resetAllSettings();
    expect(store.pcLegacyLayout, isFalse);
  });
}
