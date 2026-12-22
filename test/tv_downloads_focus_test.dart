import 'package:duanju_app/download_converter.dart';
import 'package:duanju_app/download_overview.dart';
import 'package:duanju_app/merge_queue.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/downloads/downloads_page.dart';
import 'package:duanju_app/ui/widgets/form_text_field.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 301 TV 下载页糖葫芦对齐逐边用例：真实页面按键次数断言
/// 落点（头行三钮/页签/搜索/合集行/筛选弹窗/批量底栏/
/// 更多菜单），功能接线断言到 FakeRepository.controls
/// 与导出通道，不用合成节点。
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

/// SnackBar 排队显示：等目标文案出现（最多 12 秒假时钟）。
Future<void> _expectSnack(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 24 && finder.evaluate().isEmpty; i++) {
    await tester.pump(const Duration(milliseconds: 500));
  }
  expect(finder, findsOneWidget);
}

/// 左到目标钮为止（302 左边缘回侧栏，不再停在行首 overshoot）。
Future<void> _leftUntil(WidgetTester tester, String label) async {
  for (var i = 0; i < 6 && _label != label; i++) {
    await _key(tester, LogicalKeyboardKey.arrowLeft);
  }
}

String? get _label => FocusManager.instance.primaryFocus?.debugLabel;

DownloadJob _job(
  Drama drama,
  int episode, {
  String state = 'completed',
  bool archived = false,
  int created = 0,
  double progress = 1,
}) => DownloadJob(
  id: '${drama.id}:$episode',
  drama: drama,
  episode: Episode(const {}, episode),
  state: state,
  archived: archived,
  created: created,
  progress: progress,
  bytes: 1024,
);

class _ExportRepository extends FakeRepository {
  @override
  Future<PlaybackPlan?> localPlayback(Drama drama, Episode episode) async =>
      const PlaybackPlan(url: '/tmp/episode.mp4', local: true);
}

Future<
  ({FakeRepository repo, DownloadOverview overview, void Function() close})
>
_open(
  WidgetTester tester,
  List<DownloadJob> jobs, {
  FakeRepository? repository,
}) async {
  final store = await openStore();
  final repo = (repository ?? FakeRepository())..jobs = jobs;
  final overview = DownloadOverview(
    repo,
    store,
    interval: const Duration(hours: 1),
  );
  var overviewDisposed = false;
  void closeOverview() {
    if (!overviewDisposed) {
      overviewDisposed = true;
      overview.dispose();
    }
  }

  addTearDown(closeOverview);
  final converter = DownloadConverter(repo, overview);
  addTearDown(converter.dispose);
  final merges = MergeQueue(repo);
  addTearDown(merges.dispose);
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
        // 真机下载页是壳层 push 页（左边缘停住不回侧栏），
        // 用例同样 push 进入，不放根路由。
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
  await _pump(tester);
  await tester.sendKeyEvent(LogicalKeyboardKey.enter);
  await _pump(tester);
  await _pump(tester);
  return (repo: repo, overview: overview, close: closeOverview);
}

/// 四部剧：甲连载下载中+已下载、乙完结已下载、丙已保留、
/// 丁已暂停。合集按最新任务倒序：丁/丙/乙/甲。
List<DownloadJob> _jobs() {
  final a = Drama(
    id: 'hongguo:a',
    source: 'hongguo',
    title: '甲剧',
    category: '都市',
    remark: '更新至10集',
  );
  final b = Drama(
    id: 'hongguo:b',
    source: 'hongguo',
    title: '乙剧',
    category: '古装',
    remark: '全80集',
  );
  final c = drama('c', title: '丙剧');
  final d = drama('d', title: '丁剧');
  return [
    _job(a, 1, created: 1),
    _job(a, 2, state: 'downloading', created: 2, progress: .5),
    _job(b, 1, created: 3),
    _job(c, 1, archived: true, created: 4),
    _job(d, 1, state: 'paused', created: 5, progress: .2),
  ];
}

void main() {
  testWidgets('TV下载：版式/页签过滤/搜索/计数逐边', (tester) async {
    final opened = await _open(tester, _jobs());
    expect(find.text('下载任务'), findsOneWidget);
    expect(find.text('4 部短剧 · 5 集'), findsOneWidget);
    expect(_label, 'tv-downloads-tab-all', reason: '首焦落全部页签');
    // 下到搜索框，再下到首行（丁剧，最新任务在前）。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-search', reason: '下1下到搜索框');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-hongguo:d', reason: '下1下到首行丁剧');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-hongguo:c', reason: '下1下到丙剧行');
    // 上上回页签行落选中签，右逐签切换真实过滤。
    await _keys(tester, LogicalKeyboardKey.arrowUp, 3);
    expect(_label, 'tv-downloads-tab-all', reason: '上3下回全部页签');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-tab-downloading');
    expect(find.text('丁剧'), findsOneWidget);
    expect(find.text('甲剧'), findsOneWidget);
    expect(find.text('乙剧'), findsNothing, reason: '下载中签过滤掉纯已下载');
    expect(find.text('2 部短剧 · 2 集'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-tab-downloaded');
    expect(find.text('丙剧'), findsNothing, reason: '已保留不进已下载签');
    expect(find.text('2 部短剧 · 2 集'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-tab-kept');
    expect(find.text('丙剧'), findsOneWidget);
    expect(find.text('1 部短剧 · 1 集'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-tab-merges');
    expect(find.text('没有合并任务'), findsOneWidget, reason: '合并签保留');
    await _keys(tester, LogicalKeyboardKey.arrowLeft, 4);
    expect(_label, 'tv-downloads-tab-all');
    // 搜索真实过滤（剧名），清除还焦搜索框。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-search');
    // TV 搜索框是原生输入通道、无 EditableText，走
    // controller + onChanged 模拟原生回填（既有口径）。
    final searchField = tester.widget<FormTextField>(
      find.byType(FormTextField),
    );
    searchField.controller.text = '乙';
    searchField.onChanged?.call('乙');
    await _pump(tester);
    expect(find.text('乙剧'), findsOneWidget);
    expect(find.text('甲剧'), findsNothing);
    expect(find.text('1 部短剧 · 1 集'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-search-clear', reason: '右1下到清除钮');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('4 部短剧 · 5 集'), findsOneWidget);
    expect(_label, 'tv-downloads-search', reason: '清除后还焦搜索框');
    // 上回页签，再上到头行筛选钮，右右到更多，右边缘停住。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'tv-downloads-tab-all');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'tv-downloads-filter', reason: '上1下到筛选钮');
    await _keys(tester, LogicalKeyboardKey.arrowRight, 2);
    expect(_label, 'tv-downloads-more', reason: '右2下到更多钮');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-more', reason: '右边缘停住不乱跳');
    // 合并签头行清除钮真实反馈（无已结束任务不假装清理）。
    await _keys(tester, LogicalKeyboardKey.arrowDown, 1);
    await _keys(tester, LogicalKeyboardKey.arrowRight, 4);
    expect(_label, 'tv-downloads-tab-merges');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'tv-downloads-clear-merges', reason: '上1下到清除已结束');
    await _key(tester, LogicalKeyboardKey.enter);
    await _expectSnack(tester, find.text('没有已结束的合并任务'));
    // 回全部签下到乙剧行 OK 进已下载剧页，返回还焦原行。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    await _keys(tester, LogicalKeyboardKey.arrowLeft, 4);
    expect(_label, 'tv-downloads-tab-all');
    await _keys(tester, LogicalKeyboardKey.arrowDown, 4);
    expect(_label, 'tv-downloads-hongguo:b', reason: '下4下到乙剧行');
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    expect(find.text('乙剧'), findsWidgets, reason: '进入已下载剧页');
    await tester.binding.handlePopRoute();
    await _pump(tester);
    await _pump(tester);
    expect(_label, 'tv-downloads-hongguo:b', reason: '返回还焦原行');
    opened.close();
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('TV下载空态：大图标文案+焦点落点不困', (tester) async {
    final opened = await _open(tester, const []);
    expect(find.text('还没有下载任务'), findsOneWidget);
    expect(find.text('在剧集详情选择下载，或调整筛选查看已保留的视频。'), findsOneWidget);
    expect(find.text('0 部短剧 · 0 集'), findsOneWidget);
    expect(_label, 'tv-downloads-tab-all');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-search');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-search', reason: '空态下键停住不掉 scope');
    await _keys(tester, LogicalKeyboardKey.arrowUp, 2);
    expect(_label, 'tv-downloads-filter');
    opened.close();
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('TV下载筛选弹窗：应用生效/取消不改/还焦', (tester) async {
    final opened = await _open(tester, _jobs());
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'tv-downloads-filter');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('筛选下载合集'), findsOneWidget);
    expect(_label, 'tv-downloads-filter-task-all', reason: '弹窗首焦当前任务状态');
    // 右到未完成，OK 选中；下到剧集状态行，右到连载中选中。
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-filter-task-unfinished');
    await _key(tester, LogicalKeyboardKey.enter);
    // 任务胶囊确定两行（3+4，302）：下先到任务第二行
    // （未完成列下=失败），再下才进剧集状态行。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-filter-task-failed', reason: '下到任务第二行');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(
      _label,
      startsWith('tv-downloads-filter-release-'),
      reason: '下2下进剧集状态行',
    );
    // 落点按列就近，左到全部再右到连载中保证确定。
    await _keys(tester, LogicalKeyboardKey.arrowLeft, 2);
    expect(_label, 'tv-downloads-filter-release-all');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-filter-release-ongoing');
    await _key(tester, LogicalKeyboardKey.enter);
    // 下到取消/应用行，右到应用，OK 生效：未完成×连载中=甲剧。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-filter-apply', reason: '下右到应用钮');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('筛选下载合集'), findsNothing);
    expect(find.text('甲剧'), findsOneWidget);
    expect(find.text('丁剧'), findsNothing, reason: '丁剧非连载被筛掉');
    expect(find.textContaining('已筛选'), findsOneWidget);
    expect(_label, 'tv-downloads-filter', reason: '应用后还焦筛选钮');
    // 再开弹窗改成失败后取消：列表不变，还焦筛选钮。
    await _key(tester, LogicalKeyboardKey.enter);
    expect(_label, 'tv-downloads-filter-task-unfinished');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-filter-task-failed');
    await _key(tester, LogicalKeyboardKey.enter);
    await _keys(tester, LogicalKeyboardKey.arrowDown, 2);
    await _keys(tester, LogicalKeyboardKey.arrowLeft, 2);
    expect(_label, 'tv-downloads-filter-cancel', reason: '下下左左到取消钮');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('甲剧'), findsOneWidget, reason: '取消不改筛选');
    expect(_label, 'tv-downloads-filter', reason: '取消后还焦筛选钮');
    // ESC 关弹窗同样不改筛选并还焦。
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('筛选下载合集'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.escape);
    expect(find.text('筛选下载合集'), findsNothing, reason: 'ESC 关筛选弹窗');
    expect(_label, 'tv-downloads-filter');
    opened.close();
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('TV下载批量：进出/勾选/底栏删除确认/未选禁用跳过', (tester) async {
    final opened = await _open(tester, _jobs());
    final repo = opened.repo;
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-batch');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('已选 0 项'), findsOneWidget);
    expect(find.text('导出已选'), findsOneWidget);
    expect(find.text('保留视频'), findsOneWidget);
    expect(_label, 'tv-downloads-hongguo:d', reason: '进批量落首行');
    // 未选底栏五钮全禁用跳过焦点链（305）：下到末行再下
    // 停末行，不落灰钮描边、不执行任何动作。
    await _keys(tester, LogicalKeyboardKey.arrowDown, 4);
    expect(_label, 'tv-downloads-hongguo:a', reason: '未选下键停末行不进灰底栏');
    expect(repo.controls, isEmpty);
    // 回首行勾选丁剧，标题计数真实变化。
    await _keys(tester, LogicalKeyboardKey.arrowUp, 3);
    expect(_label, 'tv-downloads-hongguo:d');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('已选 1 项'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('已选 0 项'), findsOneWidget, reason: '再按取消勾选');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('已选 1 项'), findsOneWidget);
    // 下到底栏删除：二次确认首焦保留，右到删除确认执行。
    await _keys(tester, LogicalKeyboardKey.arrowDown, 4);
    await _keys(tester, LogicalKeyboardKey.arrowRight, 4);
    expect(_label, 'tv-downloads-bar-4');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('删除 1 部剧？'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(repo.controls, ['remove|hongguo:d:1']);
    expect(find.text('已选 0 项'), findsOneWidget, reason: '删后清勾选仍在批量');
    await tester.pump(const Duration(seconds: 5));
    await _pump(tester);
    // 返回键退出批量，还焦批量钮，标题恢复。
    await tester.binding.handlePopRoute();
    await _pump(tester);
    expect(find.text('下载任务'), findsOneWidget);
    expect(_label, 'tv-downloads-batch', reason: '退出批量还焦批量钮');
    opened.close();
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('TV下载批量动作：暂停/继续/保留/导出接真实能力', (tester) async {
    final exports = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('duanju/device'),
      (call) async {
        if (call.method == 'requestVideoExport') return true;
        if (call.method == 'exportVideo') {
          exports.add('${(call.arguments as Map)['name']}');
          return null;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('duanju/device'),
        null,
      ),
    );
    final opened = await _open(
      tester,
      _jobs(),
      repository: _ExportRepository(),
    );
    final repo = opened.repo;
    // 全选后底栏暂停：只暂停进行中集（甲剧第2集）。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(_label, 'tv-downloads-hongguo:d');
    await _keys(tester, LogicalKeyboardKey.arrowUp, 3);
    expect(
      _label,
      anyOf('tv-downloads-select-all', 'tv-downloads-filter'),
      reason: '上3下回头行',
    );
    // 头行左到全选（全选在筛选左侧），OK 全选 4 部。
    await _leftUntil(tester, 'tv-downloads-select-all');
    expect(_label, 'tv-downloads-select-all');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('已选 4 项'), findsOneWidget);
    // 下下下回列表再下到底栏：暂停钮。
    await _keys(tester, LogicalKeyboardKey.arrowDown, 7);
    expect(_label, startsWith('tv-downloads-bar-'));
    await _leftUntil(tester, 'tv-downloads-bar-0');
    expect(_label, 'tv-downloads-bar-0', reason: '左到导出已选');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-bar-1', reason: '右到暂停');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(repo.controls, ['pause|hongguo:a:2']);
    await tester.pump(const Duration(seconds: 5));
    await _pump(tester);
    // 继续/重试：只继续已暂停集（丁剧）。
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-bar-2');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(repo.controls.last, 'resume|hongguo:d:1');
    await tester.pump(const Duration(seconds: 5));
    await _pump(tester);
    // 保留视频：已下载未保留集归档（甲1/乙1），清勾选。
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-bar-3');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(
      repo.controls.where((c) => c.startsWith('archive|')).toList(),
      unorderedEquals(['archive|hongguo:a:1', 'archive|hongguo:b:1']),
    );
    expect(find.text('已选 0 项'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await _pump(tester);
    // 导出已选：重新全选后导出全部已完成集（含已保留丙）。
    await _keys(tester, LogicalKeyboardKey.arrowUp, 7);
    await _leftUntil(tester, 'tv-downloads-select-all');
    expect(_label, 'tv-downloads-select-all');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('已选 4 项'), findsOneWidget);
    await _keys(tester, LogicalKeyboardKey.arrowDown, 7);
    await _leftUntil(tester, 'tv-downloads-bar-0');
    expect(_label, 'tv-downloads-bar-0');
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    await _pump(tester);
    expect(exports.length, 3, reason: '甲1/乙1/丙1 三集导出落盘');
    await _expectSnack(tester, find.textContaining('已导出 3 集'));
    await tester.pump(const Duration(seconds: 5));
    await _pump(tester);
    opened.close();
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('TV下载更多菜单四项：全部暂停/继续/清理保留/刷新', (tester) async {
    final opened = await _open(tester, _jobs());
    final repo = opened.repo;
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await _keys(tester, LogicalKeyboardKey.arrowRight, 2);
    expect(_label, 'tv-downloads-more');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('全部暂停'), findsOneWidget);
    expect(find.text('全部继续'), findsOneWidget);
    expect(find.text('清理已完成任务，保留视频'), findsOneWidget);
    expect(find.text('刷新记录'), findsOneWidget);
    // 菜单首项聚焦，OK 全部暂停（甲剧进行中集）。
    await _key(tester, LogicalKeyboardKey.enter);
    expect(repo.controls, ['pause|hongguo:a:2']);
    expect(_label, 'tv-downloads-more', reason: '菜单关后还焦更多钮');
    await tester.pump(const Duration(seconds: 5));
    await _pump(tester);
    // 再开菜单下到全部继续。
    await _key(tester, LogicalKeyboardKey.enter);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(repo.controls.last, 'resume|hongguo:d:1');
    await tester.pump(const Duration(seconds: 5));
    await _pump(tester);
    // 清理已完成保留视频：二次确认后归档甲1/乙1。
    await _key(tester, LogicalKeyboardKey.enter);
    await _keys(tester, LogicalKeyboardKey.arrowDown, 2);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('清理已完成任务，保留视频？'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(
      repo.controls.where((c) => c.startsWith('archive|')).toList(),
      unorderedEquals(['archive|hongguo:a:1', 'archive|hongguo:b:1']),
    );
    expect(_label, 'tv-downloads-more', reason: '清理后还焦更多钮');
    await tester.pump(const Duration(seconds: 5));
    await _pump(tester);
    // ESC 关更多菜单还焦更多钮，不执行动作。
    final controlsBefore = repo.controls.length;
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('全部暂停'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.escape);
    expect(find.text('全部暂停'), findsNothing, reason: 'ESC 关更多菜单');
    expect(_label, 'tv-downloads-more');
    expect(repo.controls.length, controlsBefore);
    // 刷新记录真实重拉并反馈。
    final before = repo.downloadRequests;
    await _key(tester, LogicalKeyboardKey.enter);
    await _keys(tester, LogicalKeyboardKey.arrowDown, 3);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(repo.downloadRequests, greaterThan(before));
    await _expectSnack(tester, find.text('记录已刷新'));
    await tester.pump(const Duration(seconds: 5));
    await _pump(tester);
    opened.close();
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('TV下载行异步消失落相邻行', (tester) async {
    final opened = await _open(tester, _jobs());
    await _keys(tester, LogicalKeyboardKey.arrowDown, 3);
    expect(_label, 'tv-downloads-hongguo:c', reason: '下3下到丙剧行');
    opened.repo.jobs = [
      for (final job in opened.repo.jobs!)
        if (job.drama.id != 'hongguo:c') job,
    ];
    await tester.runAsync(() => opened.overview.refresh());
    await _pump(tester);
    await _pump(tester);
    expect(find.text('丙剧'), findsNothing);
    expect(_label, 'tv-downloads-hongguo:b', reason: '正聚焦行消失落原位置相邻行，不掉 scope');
    // 全部行消失落当前页签。
    opened.repo.jobs = const [];
    await tester.runAsync(() => opened.overview.refresh());
    await _pump(tester);
    await _pump(tester);
    expect(find.text('还没有下载任务'), findsOneWidget);
    expect(_label, 'tv-downloads-tab-all', reason: '无存活行落当前页签');
    opened.close();
  }, timeout: const Timeout(Duration(seconds: 90)));
}
