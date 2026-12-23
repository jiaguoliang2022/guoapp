import 'dart:io';

import 'package:duanju_app/announcement.dart';
import 'package:duanju_app/app_language.dart';
import 'package:duanju_app/ui/settings/settings_sections.dart';
import 'package:duanju_app/ui/widgets/desktop_drop_import.dart';
import 'package:duanju_app/ui/widgets/paste_suffix_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 310 路C自查修复回归：设备注册出口、更新下载防误退、
/// PC 拖放 zip 安装、听歌扫码、过期路径文案、设置搜索
/// 幽灵过滤、本地爬虫行 OK、公告失败明说、长文本粘贴钮。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  SettingsSearchEntry entry(String title) =>
      settingsSearchIndex.firstWhere((e) => e.title == tr(title));

  test('拖放解析：zip/idjplugin 归模块包堆', () {
    expect(classifyDropFile(r'D:\包\站源.ZIP'), DropImportKind.module);
    expect(classifyDropFile('/tmp/a.idjplugin'), DropImportKind.module);
    expect(classifyDropFile('/tmp/.hidden.zip'), DropImportKind.unsupported);
    final plan = planDropImport(['/a/m.zip', '/a/c.json', '/a/s.py']);
    expect(plan.modules, ['/a/m.zip']);
    expect(plan.configs, ['/a/c.json']);
    expect(plan.scripts, ['/a/s.py']);
    expect(plan.unsupported, isEmpty);
  });

  test('拖放不存在的 zip 报失败不假成功', () async {
    final store = await openStore();
    final message = await importDroppedFiles(
      repository: FakeRepository(),
      store: store,
      paths: ['/tmp/no-such-module-310.zip'],
    );
    expect(message, contains('文件不存在'));
    expect(message, contains('失败'));
  });

  test('设置搜索幽灵项按运行时条件过滤', () {
    bool visible(
      String title, {
      bool? exo,
      bool? ios,
      bool? android,
      String? proxyMode,
      bool? canDownload,
      bool? protected,
    }) => settingsSearchEntryVisible(
      entry(title),
      television: false,
      androidExoEngine: exo,
      platformIsIosOverride: ios,
      platformIsAndroidOverride: android,
      proxyMode: proxyMode,
      canDownload: canDownload,
      profileProtected: protected,
    );
    // 预开下一集：iOS 无此行；Android Exo 无此行，mpv 有。
    expect(visible('预开下一集', ios: true, android: false), isFalse);
    expect(
      visible('预开下一集', ios: false, android: true, exo: true),
      isFalse,
    );
    expect(
      visible('预开下一集', ios: false, android: true, exo: false),
      isTrue,
    );
    // 代理地址只在手动模式渲染。
    expect(visible('代理地址', proxyMode: 'auto'), isFalse);
    expect(visible('代理地址', proxyMode: null), isFalse);
    expect(visible('代理地址', proxyMode: 'manual'), isTrue);
    // 下载目录需下载权限；锁定需当前用户设了密码。
    expect(visible('下载目录', canDownload: false), isFalse);
    expect(visible('下载目录', canDownload: true), isTrue);
    expect(visible('锁定当前用户', protected: false), isFalse);
    expect(visible('锁定当前用户', protected: true), isTrue);
  });

  test('公告拉取失败与暂无公告可区分', () async {
    final failed = await Announcements.fetchLatestChecked(
      fetcher: (_) async => null,
    );
    expect(failed.announcement, isNull);
    expect(failed.failed, isTrue);
    final empty = await Announcements.fetchLatestChecked(
      fetcher: (_) async => '{"revision":9,"title":"","body":""}',
    );
    expect(empty.announcement?.isEmpty, isTrue);
    expect(empty.failed, isFalse);
    final ok = await Announcements.fetchLatestChecked(
      fetcher: (uri) async => uri.host.contains('github.io')
          ? null
          : '{"revision":2,"title":"新","body":"正文"}',
    );
    expect(ok.announcement?.title, '新');
    expect(ok.failed, isFalse, reason: '一源成功不误报失败');
  });

  testWidgets('长文本粘贴钮：多行原样保留、单行清洗', (tester) async {
    var clipboard = '  line1\nline2  ';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.getData') {
            return <String, dynamic>{'text': clipboard};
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
      MaterialApp(
        home: Scaffold(
          body: PasteSuffixButton(controller: controller, multiline: true),
        ),
      ),
    );
    await tester.tap(find.byIcon(Icons.content_paste_rounded));
    await tester.pump();
    await tester.pump();
    expect(controller.text, 'line1\nline2');
    clipboard = ' "token-123" ';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: PasteSuffixButton(controller: controller)),
      ),
    );
    await tester.tap(find.byIcon(Icons.content_paste_rounded));
    await tester.pump();
    await tester.pump();
    expect(controller.text, 'token-123');
  });

  test('源码守卫：注册出口/更新防退/听歌扫码/爬虫行OK/过期文案', () {
    String read(String path) => File(path).readAsStringSync();
    final registration = read('lib/ui/device_registration.dart');
    expect(registration, contains("tr('跳过进入')"));
    expect(registration, contains("tr('禁用站源')"));
    expect(registration, contains('_skippedDeviceSources'));
    final update = read('lib/ui/update_prompt.dart');
    final dialog = update.substring(update.indexOf('_UpdateDownloadDialog'));
    expect(dialog, contains('PopScope'));
    expect(dialog, contains('canPop: false'));
    final music = read('lib/ui/music/music_page.dart');
    expect(music, contains('scan: true'));
    expect(music, contains('scanStore: scan ? widget.store : null'));
    final vod = read('lib/ui/mine/vod_config_page.dart');
    expect(vod, contains('_guard(() => _toggle(siteId, !enabled))'));
    for (final path in [
      'lib/ui/modules/module_install.dart',
      'lib/remote/scan_push_page.dart',
    ]) {
      final text = read(path);
      expect(text, isNot(contains('设置-备份')), reason: path);
      expect(text, isNot(contains('设置「备份」')), reason: path);
      expect(text, isNot(contains('我的 → 扫码推送')), reason: path);
      expect(text, contains('数据中心'), reason: path);
    }
    final sections = read('lib/ui/settings/settings_sections.dart');
    expect(sections, contains("tr('公告加载失败，请检查网络后重试')"));
  });
}
