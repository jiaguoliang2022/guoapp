import 'package:duanju_app/announcement.dart';
import 'package:duanju_app/download_converter.dart';
import 'package:duanju_app/download_overview.dart';
import 'package:duanju_app/merge_queue.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/downloads/downloads_page.dart';
import 'package:duanju_app/ui/follow/follow_page.dart';
import 'package:duanju_app/ui/history/history_page.dart';
import 'package:duanju_app/ui/mine/mine_page.dart';
import 'package:duanju_app/remote/scan_push_page.dart';
import 'package:duanju_app/ui/music/music_page.dart';
import 'package:duanju_app/ui/settings/settings_page.dart';
import 'package:duanju_app/ui/users/users_view.dart';
import 'package:duanju_app/ui/settings/diary_view.dart';
import 'package:duanju_app/diary_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// TV 全量对齐「我的」批显式分区逐边用例：真实页面上按
/// 方向键数次数断言落点（段表/行分区，不靠几何猜）。
Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 220));
  await tester.pump();
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await _pump(tester);
}

Future<void> _keys(
  WidgetTester tester,
  LogicalKeyboardKey key,
  int count,
) async {
  for (var i = 0; i < count; i++) {
    await _key(tester, key);
  }
}

FocusNode? get _primary => FocusManager.instance.primaryFocus;
String? get _label => _primary?.debugLabel;

Rect _primaryRect() {
  final box = _primary!.context!.findRenderObject()! as RenderBox;
  // FocusRing 聚焦放大（AnimatedScale）后 localToGlobal&size
  // 左上移位、尺寸未缩放，卡底标题会被误判出界；按完整
  // 变换算真实视觉 rect。
  return MatrixUtils.transformRect(
    box.getTransformTo(null),
    Offset.zero & box.size,
  );
}

void _expectOn(WidgetTester tester, String text, String reason) {
  final center = tester.getCenter(find.text(text).first);
  expect(
    _primaryRect().contains(center),
    isTrue,
    reason:
        '$reason（当前 label=$_label rect=${_primaryRect()} '
        '目标「$text」中心=$center）',
  );
}

Future<void> _open(
  WidgetTester tester,
  Widget page, {
  FakeRepository? repository,
  Size size = const Size(1920, 1080),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    AppScope(
      repository: repository ?? FakeRepository(),
      formFactor: FormFactor.television,
      child: MaterialApp(theme: ThemeData.dark(), home: page),
    ),
  );
  await _pump(tester);
  await _pump(tester);
}

void main() {
  testWidgets('308 我的并入设置 TV：六入口分组可达+扫码推送 OK 打开', (tester) async {
    final store = await openStore();
    await _open(tester, SettingsPage(store: store));
    // 309 常用前置、高级折叠：先展开高级设置，高级/关于
    // 才进分组列；数据中心聚合扫码推送（原备份组）。
    await tester.tap(find.text('高级设置').first);
    await _pump(tester);
    // 分组列逐组点开，详情里原「我的」入口齐全不丢：
    // 播放=听歌/听剧、数据中心=扫码推送、高级=观看统计、
    // 关于=预约、用户=当前管理员、模块=打开模块管理。
    const expected = <String, List<String>>{
      '播放': ['听歌', '听剧'],
      '数据中心': ['扫码推送'],
      '高级': ['观看统计'],
      '关于': ['预约'],
      '用户': ['管理员'],
      '模块': ['打开模块管理'],
    };
    for (final entry in expected.entries) {
      await tester.tap(find.text(entry.key).first);
      await _pump(tester);
      await _pump(tester);
      for (final title in entry.value) {
        expect(
          find.text(title),
          findsWidgets,
          reason: '${entry.key}组有「$title」入口',
        );
      }
    }
    // 数据中心扫码推送行可聚焦、OK 打开扫码页（六键闭环，
    // 与原我的瓷砖同一页面），返回后仍在设置。
    await tester.tap(find.text('数据中心').first);
    await _pump(tester);
    final tile = find.text('扫码推送').first;
    await tester.ensureVisible(tile);
    await _pump(tester);
    Focus.of(tester.element(tile)).requestFocus();
    await _pump(tester);
    expect(
      FocusManager.instance.primaryFocus,
      isNot(isA<FocusScopeNode>()),
      reason: '扫码推送行落焦不悬空',
    );
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    await _pump(tester);
    expect(find.byType(ScanPushPage), findsOneWidget, reason: 'OK 打开扫码推送');
    Navigator.of(tester.element(find.byType(ScanPushPage))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));
    await _pump(tester);
    expect(find.byType(ScanPushPage), findsNothing, reason: '返回退回设置');
    expect(find.byType(SettingsPage), findsOneWidget);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('308 手机我的保留：顶部用户卡+入口齐全，点用户卡进用户页', (tester) async {
    final store = await openStore();
    final repository = FakeRepository();
    final overview = DownloadOverview(
      repository,
      store,
      interval: const Duration(hours: 1),
    );
    addTearDown(overview.dispose);
    final converter = DownloadConverter(repository, overview);
    addTearDown(converter.dispose);
    final merges = MergeQueue(repository);
    addTearDown(merges.dispose);
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        repository: repository,
        formFactor: FormFactor.phone,
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: MinePage(
            store: store,
            downloads: overview,
            converter: converter,
            merges: merges,
          ),
        ),
      ),
    );
    await _pump(tester);
    // 顶部用户卡（管理员身份明示）在分组入口上方。
    final userCard = find.text('管理员 · 轻点切换用户');
    expect(userCard, findsOneWidget, reason: '手机我的顶部用户卡');
    expect(
      tester.getTopLeft(userCard).dy,
      lessThan(tester.getTopLeft(find.text('观看统计').first).dy),
      reason: '用户卡在入口上方',
    );
    // 入口与设置分组等价齐全（滚动逐项核对）。
    for (final title in ['观看统计', '模块', '预约', '听歌', '听剧', '数据中心']) {
      await tester.scrollUntilVisible(
        find.text(title).first,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await _pump(tester);
      expect(find.text(title), findsWidgets, reason: '手机我的有「$title」');
    }
    await tester.scrollUntilVisible(
      userCard,
      -200,
      scrollable: find.byType(Scrollable).first,
    );
    await _pump(tester);
    await tester.tap(userCard);
    await _pump(tester);
    await _pump(tester);
    expect(find.byType(UsersView), findsOneWidget, reason: '点用户卡进本机用户');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('追剧 TV：头行/页签行/网格逐边', (tester) async {
    final store = await openStore();
    // 追剧展示最新收藏在前（favorites reversed）：倒序收藏，
    // 展示序才是追剧剧1..6，首卡断言才对得上。
    for (var i = 6; i >= 1; i--) {
      await tester.runAsync(
        () => store.toggleFavorite(drama('f$i', title: '追剧剧$i')),
      );
    }
    final entry = FocusNode(debugLabel: 'follow-shell-entry');
    addTearDown(entry.dispose);
    var exits = 0;
    await _open(
      tester,
      FollowPage(store: store, entryFocus: entry, onExitUp: () => exits++),
    );
    entry.requestFocus();
    await _pump(tester);
    _expectOn(tester, '追剧剧1', '入口落首卡');
    // 上到页签行落选中签（全部），上到搜索框。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'follow-tab-0', reason: '上1下进页签行落选中签');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    _expectOn(tester, '搜索追剧', '上1下到搜索框');
    // 右到编辑，下回页签行选中签，右 3 下到有更新，
    // 左 3 下回全部，下回首卡。
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'follow-edit', reason: '搜索框右1下到编辑');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'follow-tab-0', reason: '下1下回选中页签');
    await _keys(tester, LogicalKeyboardKey.arrowRight, 3);
    expect(_label, 'follow-tab-3', reason: '右3下到有更新页签');
    await _keys(tester, LogicalKeyboardKey.arrowLeft, 3);
    expect(_label, 'follow-tab-0');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    _expectOn(tester, '追剧剧1', '下1下回首卡');
    // 301 TV 密度卡宽 ~150 算列：1920 宽 10 列，6 张
    // 同行。右 5 下到第 6 格，再右停住，左回第 5 格。
    await _keys(tester, LogicalKeyboardKey.arrowRight, 5);
    _expectOn(tester, '追剧剧6', '右5下到第6格');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    _expectOn(tester, '追剧剧6', '末格右停住不绕行');
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    _expectOn(tester, '追剧剧5', '左1下回第5格');
    expect(exits, 0);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('历史 TV：头行/时段网格逐边', (tester) async {
    final store = await openStore();
    final now = DateTime.now();
    await tester.runAsync(
      () => store.restoreHistory([
        for (var i = 1; i <= 6; i++)
          WatchEntry(
            drama: drama('h$i', title: '历史剧$i'),
            episode: 1,
            position: 10,
            duration: 100,
            updatedAt: now.subtract(Duration(minutes: i)),
          ),
      ]),
    );
    await _open(tester, HistoryPage(store: store));
    _expectOn(tester, '历史剧1', '首焦落首项');
    // 上到搜索框，右 2 下到清空，左 2 下回搜索框。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'history-search', reason: '上1下到搜索框');
    await _keys(tester, LogicalKeyboardKey.arrowRight, 2);
    expect(_label, 'history-clear', reason: '右2下到清空');
    await _keys(tester, LogicalKeyboardKey.arrowLeft, 2);
    expect(_label, 'history-search', reason: '左2下回搜索框');
    // 下回网格：301 密度 1920 宽 10 列，搜索框中心最近
    // 第 6 列，落第 6 格，左 5 下回首项。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    _expectOn(tester, '历史剧6', '下1下按列落第6格');
    await _keys(tester, LogicalKeyboardKey.arrowLeft, 5);
    _expectOn(tester, '历史剧1', '左5下回首项');
    // 6 张同行无第二行：下键停住，上键回搜索框。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    _expectOn(tester, '历史剧1', '无第二行下键停住');
    await _keys(tester, LogicalKeyboardKey.arrowRight, 5);
    _expectOn(tester, '历史剧6', '右5下到第6格');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'history-search', reason: '上1下回搜索框');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('下载 TV：头行/页签行/内容逐边 + 行异步消失落相邻行', (tester) async {
    final store = await openStore();
    final pending = [
      for (var i = 1; i <= 3; i++) drama('p$i', title: '下载中剧$i'),
    ];
    final done = [for (var i = 1; i <= 3; i++) drama('d$i', title: '已下载剧$i')];
    final repository = FakeRepository()
      ..jobs = [
        for (final (i, item) in pending.indexed)
          downloadJob(item, 1, state: 'paused', progress: .5, created: i),
        for (final item in done) downloadJob(item, 1),
      ];
    final overview = DownloadOverview(
      repository,
      store,
      interval: const Duration(hours: 1),
    );
    addTearDown(overview.dispose);
    final converter = DownloadConverter(repository, overview);
    addTearDown(converter.dispose);
    final merges = MergeQueue(repository);
    addTearDown(merges.dispose);
    await tester.runAsync(() => overview.refresh());
    await _open(
      tester,
      DownloadsPage(
        store: store,
        downloads: overview,
        converter: converter,
        merges: merges,
      ),
      repository: repository,
    );
    // 301 新版式：首焦全部页签，下搜索框，再下首行
    // （最新任务在前：下载中剧3/2/1 后已下载剧1/2/3）。
    expect(_label, 'tv-downloads-tab-all', reason: '首焦落全部页签');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-search', reason: '下1下到搜索框');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-${pending[2].id}', reason: '下1下到首行');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-${pending[1].id}', reason: '下1下到第二行');
    // 正聚焦行异步消失落原位置相邻行，不掉 scope。
    repository.jobs = [
      for (final job in repository.jobs!)
        if (job.drama.id != pending[1].id) job,
    ];
    await tester.runAsync(() => overview.refresh());
    await _pump(tester);
    await _pump(tester);
    expect(
      _label,
      'tv-downloads-${pending[0].id}',
      reason: '正聚焦行消失落原位置相邻行，不掉 scope',
    );
    // 上上上回页签行，右逐签：下载中→已下载→已保留→合并。
    await _keys(tester, LogicalKeyboardKey.arrowUp, 3);
    expect(_label, 'tv-downloads-tab-all', reason: '上3下回全部页签');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-tab-downloading', reason: '右1下下载中签');
    expect(find.text('已下载剧1'), findsNothing, reason: '下载中签过滤已下载');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-tab-downloaded', reason: '右1下已下载签');
    expect(find.text('下载中剧3'), findsNothing, reason: '已下载签过滤下载中');
    await _keys(tester, LogicalKeyboardKey.arrowRight, 2);
    expect(_label, 'tv-downloads-tab-merges', reason: '右2下到合并签');
    expect(find.text('没有合并任务'), findsOneWidget, reason: '合并签内容');
    await _keys(tester, LogicalKeyboardKey.arrowLeft, 4);
    expect(_label, 'tv-downloads-tab-all', reason: '左4下回全部签');
    // 上到头行筛选钮，右右到更多钮。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'tv-downloads-filter', reason: '上1下到筛选钮');
    await _keys(tester, LogicalKeyboardKey.arrowRight, 2);
    expect(_label, 'tv-downloads-more', reason: '右2下到更多钮');
    // 305 B 头行显式链：更多下回选中页签、上回头行首钮
    // 筛选、右逐格批量→更多、右边缘停、左回批量。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-tab-all', reason: '头行下回选中页签');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'tv-downloads-filter', reason: '页签上回头行首钮');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-batch', reason: '右1下到批量钮');
    await _keys(tester, LogicalKeyboardKey.arrowRight, 2);
    expect(_label, 'tv-downloads-more', reason: '右到更多且右边缘停住');
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(_label, 'tv-downloads-batch', reason: '左1下回批量钮');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('音乐 TV：页签行焦点切签，三签内容逐边', (tester) async {
    final store = await openStore();
    await _open(tester, MusicPage(store: store), size: const Size(1280, 720));
    expect(_label, 'music-search-field', reason: '首焦落搜索框');
    // 上到搜索页签，右到歌单签（焦点切签），下到我的收藏，
    // 下到新建歌单，上上回歌单页签。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'music-tab-0', reason: '上1下到搜索页签');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'music-tab-1', reason: '右1下到歌单页签');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'music-favorites', reason: '下1下到我的收藏');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'music-new-playlist', reason: '下1下到新建歌单');
    await _keys(tester, LogicalKeyboardKey.arrowUp, 2);
    expect(_label, 'music-tab-1', reason: '上2下回歌单页签');
    // 右到音源签，下按列到文件导入，左 2 下到粘贴脚本。
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'music-tab-2');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'music-import-file', reason: '下1下按列到文件导入');
    // 左 2 下回粘贴，下到音质胶囊行。
    await _keys(tester, LogicalKeyboardKey.arrowLeft, 2);
    expect(_label, 'music-sources-first');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, startsWith('music-quality'), reason: '下1下到音质胶囊');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('公告长文 TV：上进正文滚动，到底下回知道了', (tester) async {
    await _open(
      tester,
      Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            autofocus: true,
            onPressed: () => showAnnouncementDialog(
              context,
              Announcement(
                revision: 1,
                title: '长公告',
                body: [for (var i = 1; i <= 60; i++) '公告第$i行'].join('\n'),
                publishedAt: '2026-12-20',
              ),
            ),
            child: const Text('打开公告'),
          ),
        ),
      ),
      size: const Size(1280, 720),
    );
    await _key(tester, LogicalKeyboardKey.select);
    await _pump(tester);
    _expectOn(tester, '知道了', '弹窗首焦知道了');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_primary, isNot(isA<FocusScopeNode>()), reason: '上1下进正文区');
    expect(
      _primaryRect().contains(tester.getCenter(find.text('知道了'))),
      isFalse,
    );
    // 连按下滚到底后下键回按钮（至多 12 下，每下 160px）。
    var back = false;
    for (var i = 0; i < 12 && !back; i++) {
      await _key(tester, LogicalKeyboardKey.arrowDown);
      back = _primaryRect().contains(tester.getCenter(find.text('知道了')));
    }
    expect(back, isTrue, reason: '正文滚到底下键回知道了，不困死');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('日志 TV：滚到底下键出日志区', (tester) async {
    await DiaryService.clear();
    for (var i = 1; i <= 80; i++) {
      DiaryService.add('日志行$i');
    }
    addTearDown(() => DiaryService.clear());
    await _open(
      tester,
      Scaffold(
        body: Column(
          children: [
            const Expanded(child: DiaryView()),
            ElevatedButton(onPressed: () {}, child: const Text('日志下方钮')),
          ],
        ),
      ),
      size: const Size(1280, 720),
    );
    // 首焦给复制钮，下进日志区，连按下滚到底后下键出区
    // 具体落到日志下方钮，不只断言非 scope。
    final copy = find.text('复制全部（已脱敏）');
    Focus.of(tester.element(copy)).requestFocus();
    await _pump(tester);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'diary-log', reason: '下1下进日志区');
    var exited = false;
    for (var i = 0; i < 24 && !exited; i++) {
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(_primary, isNot(isA<FocusScopeNode>()), reason: '滚动中焦点不掉');
      exited = _primaryRect().contains(tester.getCenter(find.text('日志下方钮')));
      if (!exited) {
        expect(_label, 'diary-log', reason: '未到底仍在日志区滚动');
      }
    }
    expect(exited, isTrue, reason: '滚到底下键出日志区');
    _expectOn(tester, '日志下方钮', '出区具体落日志下方钮');
    expect(_label, isNot('diary-log'), reason: '焦点已离开日志区');
  }, timeout: const Timeout(Duration(seconds: 90)));

  // 305 B 江湖真机回归：从「我的」点「全部」push 进历史
  // （非裸 home），两档分辨率 36 条滚中段后头行钉住、
  // 上键回搜索、右链到清空，弹窗取消还焦、确认后落空态。
  for (final size in [const Size(960, 540), const Size(1280, 720)]) {
    testWidgets('历史 TV 侧栏根页 ${size.width.toInt()}x${size.height.toInt()}：'
        '滚中段上到清空+弹窗还焦', (tester) async {
      final store = await openStore();
      final today = DateTime.now();
      final noon = DateTime(today.year, today.month, today.day, 12);
      await tester.runAsync(
        () => store.restoreHistory([
          for (var i = 1; i <= 36; i++)
            WatchEntry(
              drama: drama('h$i', title: '历史剧$i'),
              episode: 1,
              position: 10,
              duration: 100,
              updatedAt: noon.subtract(Duration(minutes: i)),
            ),
        ]),
      );
      final entry = FocusNode(debugLabel: 'shell-entry-history');
      addTearDown(entry.dispose);
      final sidebar = FocusNode(debugLabel: 'fake-sidebar-history');
      addTearDown(sidebar.dispose);
      // 307 历史独立侧栏根页（不再经我的页全部瓷砖 push）；
      // 外层 Focus 仿壳层 _onContentKey：页内左边缘 ignored
      // 冒泡上来回侧栏当前钮。
      await _open(
        tester,
        Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, event) {
            if (event is KeyUpEvent ||
                event.logicalKey != LogicalKeyboardKey.arrowLeft) {
              return KeyEventResult.ignored;
            }
            sidebar.requestFocus();
            return KeyEventResult.handled;
          },
          child: Stack(
            children: [
              HistoryPage(store: store, root: true, entryFocus: entry),
              Focus(focusNode: sidebar, child: const SizedBox.shrink()),
            ],
          ),
        ),
        size: size,
      );
      entry.requestFocus();
      await _pump(tester);
      expect(find.byType(HistoryPage), findsOneWidget, reason: '历史根页');
      _expectOn(tester, '历史剧1', '根页首焦落首项不悬空');
      // 下滚三行到中段：头行钉住，清空恒在屏内。
      await _keys(tester, LogicalKeyboardKey.arrowDown, 3);
      expect(_primary, isNot(isA<FocusScopeNode>()), reason: '滚中段焦点不掉');
      final clearRect = tester.getRect(find.text('清空').first);
      expect(
        clearRect.top >= 0 && clearRect.bottom <= size.height,
        isTrue,
        reason: '深滚后清空仍钉在屏内（rect=$clearRect）',
      );
      // 上键逐行回首行再显式落搜索框。
      var atSearch = false;
      for (var i = 0; i < 10 && !atSearch; i++) {
        await _key(tester, LogicalKeyboardKey.arrowUp);
        atSearch = _label == 'history-search';
      }
      expect(atSearch, isTrue, reason: '上键最终落搜索框');
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      expect(_label, 'fake-sidebar-history', reason: '搜索左边缘回侧栏不斜跳');
      // 回内容首项再上到搜索，继续头行右链。
      entry.requestFocus();
      await _pump(tester);
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label, 'history-search');
      await _keys(tester, LogicalKeyboardKey.arrowRight, 2);
      expect(_label, 'history-clear', reason: '右2下逐格到清空');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label, 'history-clear', reason: '清空右边缘停住');
      // 312删除简化：清空不弹确认，点即清+撤销条；
      // 先撤销恢复，再清空关闭撤销条。
      await _key(tester, LogicalKeyboardKey.enter);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 250)),
      );
      await _pump(tester);
      expect(find.text('已清空 36 条观看记录'), findsOneWidget, reason: '清空即删出撤销条');
      _expectOn(tester, '撤销', '撤销条首焦撤销');
      await _key(tester, LogicalKeyboardKey.enter);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 250)),
      );
      await _pump(tester);
      await _pump(tester);
      expect(store.history.length, 36, reason: '撤销恢复全部记录');
      // 还焦首项后上到清空再清，右到关闭关撤销条。
      entry.requestFocus();
      await _pump(tester);
      await _key(tester, LogicalKeyboardKey.arrowUp);
      await _keys(tester, LogicalKeyboardKey.arrowRight, 2);
      expect(_label, 'history-clear');
      await _key(tester, LogicalKeyboardKey.enter);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 250)),
      );
      await _pump(tester);
      await _key(tester, LogicalKeyboardKey.arrowRight);
      _expectOn(tester, '关闭', '撤销条右到关闭');
      await _key(tester, LogicalKeyboardKey.enter);
      await _pump(tester);
      await _pump(tester);
      expect(store.history, isEmpty, reason: '清空后记录为空');
      expect(find.text('还没有观看记录'), findsOneWidget);
      expect(_primary, isNot(isA<FocusScopeNode>()), reason: '空态焦点不悬空');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(
        _primary,
        isNot(isA<FocusScopeNode>()),
        reason: '空态禁用编辑/清空跳过，右键不掉焦',
      );
      expect(tester.takeException(), isNull);
    }, timeout: const Timeout(Duration(seconds: 90)));
  }

  testWidgets('历史 TV 编辑态三钮逐边：禁用删除跳过、选中后逐格', (tester) async {
    final store = await openStore();
    final today = DateTime.now();
    final noon = DateTime(today.year, today.month, today.day, 12);
    await tester.runAsync(
      () => store.restoreHistory([
        for (var i = 1; i <= 14; i++)
          WatchEntry(
            drama: drama('h$i', title: '历史剧$i'),
            episode: 1,
            position: 10,
            duration: 100,
            updatedAt: noon.subtract(Duration(minutes: i)),
          ),
      ]),
    );
    await _open(tester, HistoryPage(store: store), size: const Size(1280, 720));
    _expectOn(tester, '历史剧1', '首焦首项');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'history-search');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'history-edit', reason: '右1下到编辑');
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    _expectOn(tester, '历史剧1', '进编辑态落首项');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'history-select-all', reason: '首行上键显式落全选');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'history-done', reason: '未选中删除禁用，右键跳过落完成');
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(_label, 'history-select-all', reason: '左回全选');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_primary, isNot(isA<FocusScopeNode>()), reason: '下回网格');
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    expect(find.text('已选择 1 部'), findsOneWidget, reason: '选中一部');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'history-select-all', reason: '首行上键回全选');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'history-delete', reason: '右1下到删除');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'history-done', reason: '右1下到完成');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'history-done', reason: '完成右边缘停住');
    await _keys(tester, LogicalKeyboardKey.arrowLeft, 2);
    expect(_label, 'history-select-all', reason: '左2下回全选');
    // 左边缘口径（根页交外层/push 停住）已在 push 用例
    // 以搜索框验过；本例裸 home 不重复断言。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'history-select-all', reason: '头行上键停住');
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    expect(find.text('已选择 14 部'), findsOneWidget, reason: '全选生效');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('追剧 TV push：30 部滚中段头行钉住、上回页签搜索编辑', (tester) async {
    final store = await openStore();
    for (var i = 30; i >= 1; i--) {
      await tester.runAsync(
        () => store.toggleFavorite(drama('f$i', title: '追剧剧$i')),
      );
    }
    await _open(
      tester,
      Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            autofocus: true,
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => FollowPage(store: store)),
            ),
            child: const Text('打开追剧'),
          ),
        ),
      ),
      size: const Size(1280, 720),
    );
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await _pump(tester);
    _expectOn(tester, '追剧剧1', 'push 首焦落首卡');
    await _keys(tester, LogicalKeyboardKey.arrowDown, 3);
    expect(_primary, isNot(isA<FocusScopeNode>()), reason: '滚中段焦点不掉');
    final editRect = tester.getRect(find.text('编辑').first);
    expect(
      editRect.top >= 0 && editRect.bottom <= 720,
      isTrue,
      reason: '深滚后编辑仍钉在屏内（rect=$editRect）',
    );
    var atTab = false;
    for (var i = 0; i < 10 && !atTab; i++) {
      await _key(tester, LogicalKeyboardKey.arrowUp);
      atTab = _label == 'follow-tab-0';
    }
    expect(atTab, isTrue, reason: '上键最终落选中页签');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'follow-search', reason: '页签上到搜索框');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'follow-edit', reason: '搜索右链到编辑（无刷新钮）');
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(_label, 'follow-search', reason: '左回搜索框');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'follow-tab-0', reason: '搜索下回选中页签');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('历史清空三形态：手机触摸与 PC 鼠标可达', (tester) async {
    final store = await openStore();
    final today = DateTime.now();
    final noon = DateTime(today.year, today.month, today.day, 12);
    await tester.runAsync(
      () => store.restoreHistory([
        for (var i = 1; i <= 3; i++)
          WatchEntry(
            drama: drama('h$i', title: '历史剧$i'),
            episode: 1,
            position: 10,
            duration: 100,
            updatedAt: noon.subtract(Duration(minutes: i)),
          ),
      ]),
    );
    // 手机：清空即删+撤销恢复（312简化）。
    tester.view.physicalSize = const Size(420, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.phone,
        child: MaterialApp(
          theme: ThemeData.dark(),
          home: HistoryPage(store: store, root: true),
        ),
      ),
    );
    await _pump(tester);
    await tester.tap(find.textContaining('清空').first);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 250)),
    );
    await _pump(tester);
    expect(store.history, isEmpty, reason: '手机清空即删不弹确认');
    await tester.tap(find.text('撤销'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 250)),
    );
    await _pump(tester);
    expect(store.history.length, 3, reason: '手机撤销恢复');
    // PC（window+TV 版式）：清空即删+撤销恢复。
    await tester.pumpWidget(const SizedBox());
    tester.view.physicalSize = const Size(1600, 900);
    await tester.pumpWidget(
      AppScope(
        repository: FakeRepository(),
        formFactor: FormFactor.window,
        pcTvLayout: true,
        child: MaterialApp(
          theme: ThemeData.dark(),
          // PC 壳层窄侧栏占 72：内容区宽与列数估算口径一致。
          home: Row(
            children: [
              const SizedBox(width: 72),
              Expanded(child: HistoryPage(store: store)),
            ],
          ),
        ),
      ),
    );
    await _pump(tester);
    await tester.tap(find.text('清空').first);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 250)),
    );
    await _pump(tester);
    expect(store.history, isEmpty, reason: 'PC 清空即删不弹确认');
    await tester.tap(find.text('撤销'));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 250)),
    );
    await _pump(tester);
    expect(store.history.length, 3, reason: 'PC 撤销恢复');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));
}
