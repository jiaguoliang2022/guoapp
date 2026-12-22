import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/download_converter.dart';
import 'package:duanju_app/download_overview.dart';
import 'package:duanju_app/merge_queue.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ui/app.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/downloads/download_actions.dart';
import 'package:duanju_app/ui/downloads/downloads_page.dart';
import 'package:duanju_app/ui/shell/app_shell.dart';
import 'package:duanju_app/ui/terms_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';
import 'support/pump_until.dart';

/// 302 A 路：下载页自带侧栏逐边焦点/切页 result、整剧
/// 批量下载逐项失败、发现批量下载与卡片菜单下载接线。
String? _label() => FocusManager.instance.primaryFocus?.debugLabel;

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pump();
}

class _MutatingRepository extends FakeRepository {
  @override
  Future<void> controlDownloads(String command, {String id = ''}) async {
    await super.controlDownloads(command, id: id);
    if (command == 'remove') {
      jobs = [
        for (final job in jobs ?? [])
          if (job.id != id) job,
      ];
    }
  }
}

class _FlakyRepository extends FakeRepository {
  @override
  Future<DramaDetail> detail(Drama drama) async {
    if (drama.id.endsWith(':bad')) throw AppFailure('站源超时');
    return super.detail(drama);
  }
}

void main() {
  test('整剧批量下载：成功/无集/取详情失败逐项记，不假成功', () async {
    final store = await openStore();
    final ok = drama('ok', title: '好剧');
    final empty = drama('empty', title: '空剧');
    final bad = drama('bad', title: '坏剧');
    final repo = _FlakyRepository()
      ..jobs = []
      ..details[ok.id] = DramaDetail(ok, [
        Episode(const {}, 1),
        Episode(const {}, 2),
      ]);
    final outcome = await downloadWholeDramas(repo, store, [ok, empty, bad]);
    expect(outcome.dramas, 1);
    expect(outcome.episodes, 2);
    expect(outcome.failures, hasLength(2));
    expect(outcome.failedIds, {empty.id, bad.id});
    expect(repo.enqueued.single.drama, ok.id);
    expect(repo.enqueued.single.episodes, [1, 2]);
    final message = wholeDramaDownloadMessage(outcome);
    expect(message, contains('已加入下载 1 部 · 2 集'));
    expect(message, contains('2 部下载失败'));
  });

  testWidgets(
    'TV 下载页侧栏：内容左键回栏/上下不切页/右键进内容/OK 切发现以 result 回',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = await openStore();
      final repo = FakeRepository()..jobs = [];
      final overview = DownloadOverview(
        repo,
        store,
        interval: const Duration(hours: 1),
      );
      addTearDown(overview.dispose);
      final converter = DownloadConverter(repo, overview);
      addTearDown(converter.dispose);
      final merges = MergeQueue(repo);
      addTearDown(merges.dispose);
      await tester.runAsync(() => overview.refresh());
      TvSideDestination? result;
      var popped = false;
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
                  onPressed: () async {
                    result = await Navigator.of(context)
                        .push<TvSideDestination>(
                          MaterialPageRoute(
                            builder: (_) => DownloadsPage(
                              store: store,
                              downloads: overview,
                              converter: converter,
                              merges: merges,
                            ),
                          ),
                        );
                    popped = true;
                  },
                  child: const Text('打开下载'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await _key(tester, LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      // 七入口齐（发现/推荐/追剧/历史/我的/下载/设置），首焦内容页签。
      for (final text in ['发现', '推荐', '追剧', '历史', '我的', '下载', '设置']) {
        expect(find.text(text), findsWidgets, reason: text);
      }
      expect(_label(), 'tv-downloads-tab-all');
      // 内容左边缘回侧栏下载项。
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      expect(_label(), 'push-side-downloads');
      // 上下只移焦不切页：下载→我的→历史→追剧→推荐→发现。
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label(), 'push-nav-mine');
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label(), 'push-nav-history');
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label(), 'push-nav-follow');
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label(), 'push-side-recommend');
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label(), 'push-nav-explore');
      expect(popped, isFalse);
      // 左边缘停住；下回下载，右键进内容页签。
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      expect(_label(), 'push-nav-explore');
      for (var i = 0; i < 5; i++) {
        await _key(tester, LogicalKeyboardKey.arrowDown);
      }
      expect(_label(), 'push-side-downloads');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'tv-downloads-tab-all');
      // OK 当前项（下载）进内容不退页。
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      expect(_label(), 'push-side-downloads');
      await _key(tester, LogicalKeyboardKey.select);
      expect(_label(), 'tv-downloads-tab-all');
      expect(popped, isFalse);
      // 回栏上到发现 OK：以 result 切页，不叠栈。
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      for (var i = 0; i < 5; i++) {
        await _key(tester, LogicalKeyboardKey.arrowUp);
      }
      expect(_label(), 'push-nav-explore');
      await _key(tester, LogicalKeyboardKey.space);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(popped, isTrue);
      expect(result, TvSideDestination.explore);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'TV 发现批量下载+卡片菜单下载全部剧集真实入队',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = (await tester.runAsync(
        () => openStore({'remoteReceiverEnabled': false}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      await tester.runAsync(() => store.setAcceptedTerms(termsVersion));
      final dramas = [
        for (var i = 1; i <= 12; i++)
          Drama(
            id: 'hongguo:d$i',
            source: 'hongguo',
            title: '发现剧$i',
            category: '短剧',
            episodes: 10,
          ),
      ];
      final repository = FakeRepository()
        ..jobs = []
        ..recommended = dramas;
      for (final drama in dramas) {
        repository.details[drama.id] = DramaDetail(drama, [
          Episode(const {}, 1),
          Episode(const {}, 2),
          Episode(const {}, 3),
        ]);
      }
      await tester.pumpWidget(
        DuanjuApp(
          repository: repository,
          store: store,
          television: true,
          touchscreen: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(_label(), 'nav-explore');
      // 侧栏右→顶栏，右 3 到批量，OK 进批量选两部。
      for (var i = 0; i < 6 && _label() != 'top-batch'; i++) {
        await _key(tester, LogicalKeyboardKey.arrowRight);
      }
      expect(_label(), 'top-batch');
      await _key(tester, LogicalKeyboardKey.select);
      await pumpUntil(
        tester,
        () => _label() == 'home-grid-first',
        reason: '进批量落首图',
      );
      await _key(tester, LogicalKeyboardKey.select);
      await _key(tester, LogicalKeyboardKey.arrowRight);
      await _key(tester, LogicalKeyboardKey.select);
      expect(find.text('已选 2 部'), findsOneWidget);
      // 下逐行到底栏首钮，右 2 到批量下载，OK 入队两部各 3 集。
      for (var i = 0; i < 3; i++) {
        await _key(tester, LogicalKeyboardKey.arrowDown);
      }
      expect(_label(), 'home-batch-follow');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'home-batch-download');
      await _key(tester, LogicalKeyboardKey.select);
      await pumpUntil(
        tester,
        () => repository.enqueued.length == 2,
        reason: '批量下载入队两部',
      );
      await tester.pump();
      expect(repository.enqueued.map((e) => e.episodes), [
        [1, 2, 3],
        [1, 2, 3],
      ]);
      expect(find.text('已选 2 部'), findsNothing);
      // 卡片菜单：回首图下追剧胶囊右更多胶囊 OK，菜单含下载，
      // 下下到下载全部剧集 OK 再入队一部且还焦首图。
      await _key(tester, LogicalKeyboardKey.arrowUp);
      await _key(tester, LogicalKeyboardKey.arrowUp);
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      await pumpUntil(
        tester,
        () => _label() == 'home-grid-first',
        reason: '回首图',
      );
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(_label(), 'poster-follow');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'poster-more');
      await _key(tester, LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.text('下载全部剧集'), findsOneWidget);
      await _key(tester, LogicalKeyboardKey.arrowDown);
      await _key(tester, LogicalKeyboardKey.arrowDown);
      await _key(tester, LogicalKeyboardKey.select);
      await pumpUntil(
        tester,
        () => repository.enqueued.length == 3,
        reason: '卡片菜单下载入队',
      );
      await tester.pump();
      expect(_label(), 'home-grid-first');
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 3));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test('P0 签名含 archived：保留翻转后刷新列表状态更新并通知', () async {
    final store = await openStore();
    final item = drama('a', title: '甲剧');
    DownloadJob job({bool archived = false, String remark = ''}) => DownloadJob(
      id: '${item.id}:1',
      drama: Drama(
        id: item.id,
        source: item.source,
        title: item.title,
        category: '短剧',
        remark: remark,
      ),
      episode: Episode(const {}, 1),
      state: 'completed',
      archived: archived,
    );
    final repo = FakeRepository()..jobs = [job()];
    final overview = DownloadOverview(
      repo,
      store,
      interval: const Duration(hours: 1),
    );
    addTearDown(overview.dispose);
    await overview.refresh();
    expect(overview.jobs.single.archived, isFalse);
    var notified = 0;
    overview.addListener(() => notified++);
    // 后端 archive 只翻 archived 不 bump revision。
    repo.jobs = [job(archived: true)];
    await overview.refresh();
    expect(overview.jobs.single.archived, isTrue, reason: '保留后状态更新');
    expect(notified, 1);
    repo.jobs = [job(archived: true, remark: '更新至2集')];
    await overview.refresh();
    expect(overview.jobs.single.drama.remark, '更新至2集');
    expect(notified, 2);
  });

  testWidgets(
    'P1/P2 converting 不假暂停/失败保留勾选/删落邻行/幽灵剪枝',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = await openStore();
      DownloadJob job(Drama drama, String state, {int created = 0}) =>
          DownloadJob(
            id: '${drama.id}:1',
            drama: drama,
            episode: Episode(const {}, 1),
            state: state,
            created: created,
          );
      final converting = drama('c', title: '转换剧');
      final keepA = drama('ka', title: '保留甲');
      final keepB = drama('kb', title: '保留乙');
      final repo = _MutatingRepository()
        ..jobs = [
          job(converting, 'converting', created: 3),
          job(keepA, 'completed', created: 2),
          job(keepB, 'completed', created: 1),
        ]
        ..failingControls.add('${keepB.id}:1');
      final overview = DownloadOverview(
        repo,
        store,
        interval: const Duration(hours: 1),
      );
      addTearDown(overview.dispose);
      final converter = DownloadConverter(repo, overview);
      addTearDown(converter.dispose);
      final merges = MergeQueue(repo);
      addTearDown(merges.dispose);
      await tester.runAsync(() => overview.refresh());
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
                        merges: merges,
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
      await tester.pump();
      await _key(tester, LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      // 进批量选转换剧：暂停灰钮跳过焦点链，不发 pause 不假成功。
      await _key(tester, LogicalKeyboardKey.arrowUp);
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'tv-downloads-batch');
      await _key(tester, LogicalKeyboardKey.enter);
      await tester.pump();
      expect(_label(), 'tv-downloads-${converting.id}');
      await _key(tester, LogicalKeyboardKey.enter);
      expect(find.text('已选 1 项'), findsOneWidget);
      for (var i = 0; i < 3; i++) {
        await _key(tester, LogicalKeyboardKey.arrowDown);
      }
      // converting 无可暂停/可继续/已完成集：底栏只有删除
      // 可用，暂停等灰钮跳过焦点链（305），下键直落删除，
      // 右边缘停住，不发 pause 不假成功。
      expect(_label(), 'tv-downloads-bar-4', reason: '禁用钮跳过只落删除');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'tv-downloads-bar-4', reason: '右边缘停删除不落灰钮');
      expect(repo.controls, isEmpty, reason: 'converting 不发 pause');
      // 幽灵剪枝：转换剧任务消失后勾选计数归零，删除钮
      // 变禁用后焦点落回首行不困灰钮。
      repo.jobs = [
        job(keepA, 'completed', created: 2),
        job(keepB, 'completed', created: 1),
      ];
      await tester.runAsync(() => overview.refresh());
      await tester.pump();
      await tester.pump();
      expect(find.text('已选 0 项'), findsOneWidget, reason: '幽灵勾选剪枝');
      expect(_label(), 'tv-downloads-${keepA.id}', reason: '底栏全禁用落回首行');
      // 全选两部保留：乙失败保留勾选（已选1），甲成功清掉。
      await tester.tap(find.text('全选'));
      await tester.pump();
      expect(find.text('已选 2 项'), findsOneWidget);
      // 下到底栏（可用导出/保留/删除），左到导出，
      // 右跳过禁用暂停/继续直落保留（bar-3）。
      for (
        var i = 0;
        i < 6 && !(_label()?.startsWith('tv-downloads-bar-') ?? false);
        i++
      ) {
        await _key(tester, LogicalKeyboardKey.arrowDown);
      }
      expect(_label(), startsWith('tv-downloads-bar-'));
      for (var i = 0; i < 4 && _label() != 'tv-downloads-bar-0'; i++) {
        await _key(tester, LogicalKeyboardKey.arrowLeft);
      }
      expect(_label(), 'tv-downloads-bar-0', reason: '左到导出已选');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'tv-downloads-bar-3', reason: '右跳禁用钮落保留视频');
      await _key(tester, LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(repo.controls, ['archive|${keepA.id}:1']);
      expect(find.text('已选 1 项'), findsOneWidget, reason: '失败保留勾选重试');
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      // 删落邻行：只选保留甲（首行）删除，焦点落原位置
      // 相邻存活行保留乙，不跳首行/不困底栏。
      await tester.tap(find.text('保留乙'));
      await tester.pump();
      await tester.tap(find.text('保留甲'));
      await tester.pump();
      expect(find.text('已选 1 项'), findsOneWidget);
      // 点选后焦点在任务行：下到底栏再右到删除。
      for (
        var i = 0;
        i < 4 && !(_label()?.startsWith('tv-downloads-bar-') ?? false);
        i++
      ) {
        await _key(tester, LogicalKeyboardKey.arrowDown);
      }
      for (var i = 0; i < 5 && _label() != 'tv-downloads-bar-4'; i++) {
        await _key(tester, LogicalKeyboardKey.arrowRight);
      }
      expect(_label(), 'tv-downloads-bar-4');
      await _key(tester, LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('删除 1 部剧？'), findsOneWidget);
      await _key(tester, LogicalKeyboardKey.arrowRight);
      await _key(tester, LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(find.text('保留甲'), findsNothing);
      expect(_label(), 'tv-downloads-${keepB.id}', reason: '删后落邻行');
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
