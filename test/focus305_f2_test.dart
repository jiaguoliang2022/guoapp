import 'dart:async';
import 'dart:convert';

import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/download_converter.dart';
import 'package:duanju_app/download_overview.dart';
import 'package:duanju_app/local_profiles.dart';
import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/media_pipeline.dart';
import 'package:duanju_app/merge_queue.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/remote/remote_server.dart';
import 'package:duanju_app/remote/scan_push_page.dart';
import 'package:duanju_app/ui/app.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/downloads/downloaded_drama_page.dart';
import 'package:duanju_app/ui/downloads/downloads_page.dart';
import 'package:duanju_app/ui/follow/follow_page.dart';
import 'package:duanju_app/ui/search/search_page.dart';
import 'package:duanju_app/ui/terms_page.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 305 自查② F2：PC 叠层 Ctrl/Esc、下载合并/深滚/无权限/
/// 批量底栏段表、追剧深滚/切签/撤销/头行、扫码段表/
/// canManage 接管、trackpad 隐边。真实页面按键断言落点。
Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  if (key == LogicalKeyboardKey.escape) {
    // EscapePopGate 按真实时间防连退，测试动作太快会误挡。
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

String? get _label => FocusManager.instance.primaryFocus?.debugLabel;

Future<LocalStore> _pumpPc(
  WidgetTester tester, {
  FakeRepository? repository,
  bool legacy = false,
}) async {
  tester.view.physicalSize = const Size(1600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final store = await openStore({'remoteReceiverEnabled': false});
  await store.setAcceptedTerms(termsVersion);
  await store.setDisplayMode('window');
  if (legacy) await store.setPcLegacyLayout(true);
  await tester.pumpWidget(
    DuanjuApp(repository: repository ?? FakeRepository(), store: store),
  );
  await _pump(tester);
  await _pump(tester);
  return store;
}

Future<void> _openDownloads(
  WidgetTester tester, {
  required List<DownloadJob> jobs,
  MergeQueue? merges,
  Map<String, Object> preferences = const {},
  FakeRepository? repository,
}) async {
  final store = await openStore(preferences);
  final repo = repository ?? (FakeRepository()..jobs = jobs);
  final overview = DownloadOverview(
    repo,
    store,
    interval: const Duration(hours: 1),
  );
  addTearDown(overview.dispose);
  final converter = DownloadConverter(repo, overview);
  addTearDown(converter.dispose);
  final queue = merges ?? MergeQueue(repo);
  if (merges == null) addTearDown(queue.dispose);
  await tester.runAsync(() => overview.refresh());
  tester.view.physicalSize = const Size(1920, 1080);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    AppScope(
      repository: repo,
      formFactor: FormFactor.television,
      child: MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              autofocus: true,
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => DownloadsPage(
                    store: store,
                    downloads: overview,
                    converter: converter,
                    merges: queue,
                  ),
                ),
              ),
              child: const Text('打开下载'),
            ),
          ),
        ),
      ),
    ),
  );
  await _pump(tester);
  await tester.sendKeyEvent(LogicalKeyboardKey.enter);
  await _pump(tester);
  await _pump(tester);
}

class _MergeRepository extends FakeRepository {
  @override
  Future<PlaybackPlan?> localPlayback(Drama drama, Episode episode) async =>
      PlaybackPlan(
        url: '/videos/${drama.id}/${episode.number}.mp4',
        local: true,
      );
}

class _HangingExecutor implements MediaExecutor {
  final runs = <Completer<void>>[];

  @override
  Future<MediaProbe> probe(String file) async => MediaProbe({
    'format': {'duration': '12'},
    'streams': [
      {'codec_type': 'video', 'codec_name': 'h264', 'height': 1080},
    ],
  });

  @override
  Future<void> run(
    List<String> arguments, {
    double duration = 0,
    void Function(double)? progress,
  }) {
    final run = Completer<void>();
    runs.add(run);
    return run.future;
  }

  @override
  Future<void> cancel() async {
    for (final run in runs) {
      if (!run.isCompleted) run.completeError(AppFailure('ffmpeg 已取消'));
    }
  }
}

void main() {
  testWidgets(
    '1 登记页上压子页：Ctrl+1/K/B 不连退，Esc 只退最上层',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      final repo = FakeRepository()
        ..jobs = [downloadJob(drama('a', title: '甲剧'), 1)];
      await _pumpPc(tester, repository: repo);
      await _ctrl(tester, LogicalKeyboardKey.digit5);
      await _pump(tester);
      expect(find.byType(DownloadsPage), findsOneWidget, reason: 'Ctrl+5 开下载');
      await tester.tap(
        find.text('甲剧').hitTestable().first,
        kind: PointerDeviceKind.mouse,
      );
      await _pump(tester);
      await _pump(tester);
      expect(
        find.byType(DownloadedDramaPage),
        findsOneWidget,
        reason: '下载页上压已下载剧页',
      );
      // Ctrl 不许按登记页口径连退子页+下载页。
      await _ctrl(tester, LogicalKeyboardKey.digit1);
      expect(
        find.byType(DownloadedDramaPage),
        findsOneWidget,
        reason: 'Ctrl+1 不连退',
      );
      await _ctrl(tester, LogicalKeyboardKey.keyK);
      expect(find.byType(SearchPage), findsNothing, reason: 'Ctrl+K 不盖子页');
      expect(find.byType(DownloadedDramaPage), findsOneWidget);
      await _ctrl(tester, LogicalKeyboardKey.keyB);
      expect(find.byType(DownloadedDramaPage), findsOneWidget);
      // Esc 只退最上层子页，下载页还在；再 Ctrl+1 才关下载回发现。
      await _key(tester, LogicalKeyboardKey.escape);
      await _pump(tester);
      expect(find.byType(DownloadedDramaPage), findsNothing);
      expect(find.byType(DownloadsPage), findsOneWidget, reason: 'Esc 只退一层');
      await _ctrl(tester, LogicalKeyboardKey.digit1);
      await _pump(tester);
      expect(
        find.byType(DownloadsPage),
        findsNothing,
        reason: '登记页在最上层时 Ctrl+1 照常关',
      );
      await tester.pump(const Duration(seconds: 3));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  for (final legacy in [false, true]) {
    testWidgets(
      '2 tab 子页输入框 Esc 先 unfocus 再退页（${legacy ? '旧形态' : '照 TV 形态'}）',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        await _pumpPc(tester, legacy: legacy);
        if (legacy) {
          // 旧形态：我的 tab → 数据中心（309 整合入口，
          // 不再直达扫码页）→ 扫码推送子页（带输入框）。
          await tester.tap(
            find.byKey(const ValueKey('nav-mine')).hitTestable().first,
            kind: PointerDeviceKind.mouse,
          );
          await _pump(tester);
          final center = find.text('数据中心').hitTestable();
          expect(center, findsWidgets, reason: '我的有数据中心入口');
          await tester.ensureVisible(center.first);
          await _pump(tester);
          await tester.tap(center.first, kind: PointerDeviceKind.mouse);
          await _pump(tester);
          await _pump(tester);
        } else {
          // 308 照 TV 形态无「我的」：设置侧栏 → 数据中心组 →
          // 扫码推送行（入口并入设置不丢）。
          await tester.tap(
            find.byKey(const ValueKey('side-settings')).hitTestable().first,
            kind: PointerDeviceKind.mouse,
          );
          await _pump(tester);
          await _pump(tester);
          await tester.tap(
            find.text('数据中心').hitTestable().first,
            kind: PointerDeviceKind.mouse,
          );
          await _pump(tester);
        }
        // 数据中心详情扫码行在页尾：先滚入再点（左栏分组名
        // 同文，详情行是最后一个）。
        final entry = find.text('扫码推送');
        expect(entry, findsWidgets, reason: '扫码推送入口可达');
        await tester.ensureVisible(entry.last);
        await _pump(tester);
        await tester.tap(entry.last, kind: PointerDeviceKind.mouse);
        await _pump(tester);
        await _pump(tester);
        expect(find.byType(ScanPushPage), findsOneWidget);
        final field = find.byType(TextField).hitTestable();
        expect(field, findsWidgets, reason: '扫码子页有输入框');
        await tester.tap(field.first, kind: PointerDeviceKind.mouse);
        await _pump(tester);
        expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorStateOfType<EditableTextState>(),
          isNotNull,
          reason: '输入框已聚焦',
        );
        // 第一下 Esc 退出编辑不退页（此前吞死）。
        await _key(tester, LogicalKeyboardKey.escape);
        expect(find.byType(ScanPushPage), findsOneWidget, reason: '第一下不退页');
        expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorStateOfType<EditableTextState>(),
          isNull,
          reason: '第一下已 unfocus',
        );
        // 第二下退子页。
        await _key(tester, LogicalKeyboardKey.escape);
        await _pump(tester);
        expect(find.byType(ScanPushPage), findsNothing, reason: '第二下退子页');
        await tester.pump(const Duration(seconds: 3));
      },
      timeout: const Timeout(Duration(seconds: 90)),
    );
  }

  testWidgets('3 合并行已结束跳过/首行已结束不吞/取消后落相邻', (tester) async {
    final repo = _MergeRepository()..jobs = const [];
    final executor = _HangingExecutor();
    final merges = MergeQueue(
      repo,
      executor: () => executor,
      save: (merge, task) => Completer<String>().future,
    );
    addTearDown(merges.dispose);
    // 加入序 A/B/C/D，可见序倒置 D/C/B/A；B/D 取消成已结束。
    for (final key in ['a', 'b', 'c', 'd']) {
      merges.add([
        downloadJob(drama(key, title: '$key 剧'), 1),
        downloadJob(drama(key, title: '$key 剧'), 2),
      ]);
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    merges.cancel(merges.tasks[1]);
    merges.cancel(merges.tasks[3]);
    expect(merges.tasks[0].state, MergeState.running);
    await _openDownloads(
      tester,
      jobs: const [],
      merges: merges,
      repository: repo,
    );
    // 切合并签：右 4 下。
    for (var i = 0; i < 4; i++) {
      await _key(tester, LogicalKeyboardKey.arrowRight);
    }
    expect(_label, 'tv-downloads-tab-merges');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-search');
    // 首行 D 已结束无节点：下键落 C 取消钮不吞。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(
      _label,
      'tv-downloads-merge-${merges.tasks[2].id}',
      reason: '首行已结束跳过落 C',
    );
    // 下跳过已结束 B 落 A，上跳回 C。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(
      _label,
      'tv-downloads-merge-${merges.tasks[0].id}',
      reason: '竖移跳无节点行',
    );
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'tv-downloads-merge-${merges.tasks[2].id}');
    // 取消 C：按钮拆掉后守卫落相邻 A，不悬空。
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    expect(
      _label,
      'tv-downloads-merge-${merges.tasks[0].id}',
      reason: '取消后落相邻未结束行',
    );
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('4/8 下载深滚头行下键落已构建行、批量底栏显式段表', (tester) async {
    await _openDownloads(
      tester,
      jobs: [
        for (var i = 1; i <= 30; i++)
          downloadJob(drama('d$i', title: '下载剧$i'), 1, created: i),
      ],
    );
    expect(_label, 'tv-downloads-tab-all');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-search');
    // 深滚列表：首行卸载后搜索下键落首个已构建行不吞。
    await tester.drag(find.byType(ListView).first, const Offset(0, -2400));
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, startsWith('tv-downloads-hongguo:'), reason: '深滚落已构建行');
    expect(_label, isNot('tv-downloads-hongguo:d30'), reason: '不是已卸载首行');
    // 回顶部进批量：勾选首行，下键显式落底栏首可用钮。
    await tester.drag(find.byType(ListView).first, const Offset(0, 4000));
    await _pump(tester);
    for (var i = 0; i < 40 && _label != 'tv-downloads-tab-all'; i++) {
      await _key(tester, LogicalKeyboardKey.arrowUp);
    }
    expect(_label, 'tv-downloads-tab-all', reason: '上回页签行');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'tv-downloads-filter');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('已选 0 项'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('已选 1 项'), findsOneWidget);
    for (var i = 0; i < 40 && _label != 'tv-downloads-bar-0'; i++) {
      await _key(tester, LogicalKeyboardKey.arrowDown);
    }
    expect(_label, 'tv-downloads-bar-0', reason: '底栏段表落首可用钮');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-bar-3', reason: '右跳禁用钮');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-bar-3', reason: '底栏下键停住');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, startsWith('tv-downloads-hongguo:'), reason: '底栏上回任务行');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-bar-0');
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(_label, 'push-side-downloads', reason: '底栏左边缘回侧栏');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('5 下载无权限空态首焦落头行、头行下键停住', (tester) async {
    await _openDownloads(
      tester,
      jobs: [downloadJob(drama('a', title: '甲剧'), 1)],
      preferences: viewerPreferences,
    );
    expect(find.text('当前用户没有下载权限'), findsOneWidget);
    expect(_label, 'tv-downloads-more', reason: '首焦落头行更多钮不悬空');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-more', reason: '下键不落未挂载页签');
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(_label, 'tv-downloads-batch', reason: '头行逐格可达');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('6/7 追剧焦点切签、头行上键停住、单删遥控撤销', (tester) async {
    final store = await openStore();
    for (var i = 6; i >= 1; i--) {
      await tester.runAsync(
        () => store.toggleFavorite(drama('f$i', title: '追剧剧$i')),
      );
    }
    for (var i = 1; i <= 3; i++) {
      await tester.runAsync(
        () => store.saveWatch(watching(drama('f$i', title: '追剧剧$i'))),
      );
    }
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.television,
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                autofocus: true,
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => FollowPage(store: store),
                  ),
                ),
                child: const Text('打开追剧'),
              ),
            ),
          ),
        ),
      ),
    );
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    // 首卡上到页签，右切想看（只剩未观看 4/5/6）。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'follow-tab-0');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'follow-tab-1');
    expect(find.text('追剧剧4'), findsWidgets, reason: '焦点切想看');
    expect(find.text('追剧剧1'), findsNothing, reason: '已观看被过滤');
    // 右切在看（只剩 1/2/3），左回想看、全部。
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'follow-tab-2');
    expect(find.text('追剧剧1'), findsWidgets, reason: '焦点切在看');
    expect(find.text('追剧剧4'), findsNothing);
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(_label, 'follow-tab-0');
    expect(find.text('追剧剧6'), findsWidgets);
    // 页签上到搜索，头行上键停住不跳首卡。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'follow-search');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'follow-search', reason: '头行上键停住');
    // 编辑单删：右到编辑 OK，下回网格勾首卡，上到全选右到取消追剧 OK。
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'follow-edit');
    await _key(tester, LogicalKeyboardKey.space);
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.space);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'follow-select-all');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'follow-unfollow');
    await _key(tester, LogicalKeyboardKey.space);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 250)),
    );
    await _pump(tester);
    expect(
      find.byKey(const ValueKey('undo-bar-undo')),
      findsOneWidget,
      reason: 'TV 撤销条',
    );
    expect(store.favorites.length, 5);
    // 撤销钮 autofocus，OK 恢复。
    await _key(tester, LogicalKeyboardKey.space);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 250)),
    );
    await _pump(tester);
    expect(store.favorites.length, 6, reason: '撤销恢复追剧');
    expect(find.byKey(const ValueKey('undo-bar-undo')), findsNothing);
    expect(
      FocusManager.instance.primaryFocus,
      isNot(isA<FocusScopeNode>()),
      reason: '关条还焦不悬空',
    );
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('4 追剧深滚页签下键落已构建卡、平板保焦', (tester) async {
    final store = await openStore();
    for (var i = 30; i >= 1; i--) {
      await tester.runAsync(
        () => store.toggleFavorite(drama('f$i', title: '追剧剧$i')),
      );
    }
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.television,
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                autofocus: true,
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => FollowPage(store: store),
                  ),
                ),
                child: const Text('打开追剧'),
              ),
            ),
          ),
        ),
      ),
    );
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'follow-tab-0');
    // 深滚网格首卡卸载，页签下键落首个已构建卡不吞。
    await tester.drag(
      find.byType(CustomScrollView).first,
      const Offset(0, -2400),
    );
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, startsWith('follow-card-'), reason: '深滚落已构建卡');
    expect(tester.takeException(), isNull);

    // 平板：编辑完成钮被拆后保焦回编辑钮。
    await tester.pumpWidget(const SizedBox());
    tester.view.physicalSize = const Size(1280, 900);
    final entry = FocusNode(debugLabel: 'pad-entry');
    addTearDown(entry.dispose);
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.pad,
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: FollowPage(store: store, entryFocus: entry, onExitUp: () {}),
        ),
      ),
    );
    await _pump(tester);
    await tester.tap(find.text('编辑').hitTestable().first);
    await _pump(tester);
    await tester.tap(find.byTooltip('退出编辑').hitTestable().first);
    await _pump(tester);
    await _pump(tester);
    expect(_label, isIn(['follow-edit', 'pad-entry']), reason: '平板编辑完成保焦不悬空');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('P3 扫码 TV 段表左键不斜跳、canManage 变化接管焦点', (tester) async {
    final store = await openStore({
      'profiles': jsonEncode([
        const LocalProfile(id: 'default', name: '管理员', admin: true).toJson(),
        const LocalProfile(
          id: 'viewer',
          name: '访客',
          sources: ['hongguo'],
        ).toJson(),
      ]),
      'activeProfile': 'default',
      RemoteReceiver.enabledKey: false,
    });
    await tester.runAsync(() => RemoteReceiver.instance.stop());
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.television,
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                autofocus: true,
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => ScanPushPage(store: store),
                  ),
                ),
                child: const Text('打开扫码推送'),
              ),
            ),
          ),
        ),
      ),
    );
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    expect(_label, 'scan-push-receiver', reason: '首焦接收开关');
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(_label, 'scan-push-receiver', reason: '左边缘停住不斜跳');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'scan-push-manual-url', reason: '下到发送地址');
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(_label, 'scan-push-manual-url', reason: '行首左键停住');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'scan-push-connect');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'scan-push-receiver', reason: '上回接收开关');
    // 切访客：开关禁用，焦点接管到无权限说明。
    await tester.runAsync(() => store.switchProfile('viewer'));
    await _pump(tester);
    await tester.pump(const Duration(milliseconds: 800));
    await _pump(tester);
    expect(_label, 'scan-push-empty', reason: 'canManage 变假接管焦点');
    // 切回管理员：焦点接管回接收开关。
    await tester.runAsync(() => store.switchProfile('default'));
    await _pump(tester);
    await tester.pump(const Duration(milliseconds: 800));
    await _pump(tester);
    expect(_label, 'scan-push-receiver', reason: 'canManage 变真接管焦点');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets(
    'P3 trackpad hover 隐白边不双高亮',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      await _pumpPc(tester);
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(
        FocusManager.instance.highlightMode,
        FocusHighlightMode.traditional,
        reason: '键盘显白边',
      );
      // TestGesture 不支持 trackpad moveTo，直接发 hover 事件。
      await tester.sendEventToBinding(
        const PointerHoverEvent(
          kind: PointerDeviceKind.trackpad,
          position: Offset(400, 300),
          delta: Offset(390, 290),
        ),
      );
      await tester.pump();
      expect(
        FocusManager.instance.highlightMode,
        FocusHighlightMode.touch,
        reason: 'trackpad hover 隐白边',
      );
      await tester.pump(const Duration(seconds: 3));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
