import 'package:duanju_app/download_converter.dart';
import 'package:duanju_app/download_overview.dart';
import 'package:duanju_app/merge_queue.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/downloads/downloads_page.dart';
import 'package:duanju_app/ui/widgets/focus_ring.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 305 模拟器 304 基线同类修复：批量模式残留白边（任务行+
/// 筛选图标+底部禁用钮同时描边）、禁用底栏钮跳过焦点链、
/// 已选行边框不与焦点环同色。真实页面按键断言落点，
/// 可见描边数以 FocusOutline.visible 计（真焦点至多一处，
/// 侧栏选中项描边同理只认一处）。
Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 220));
  await tester.pump();
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await _pump(tester);
}

String? get _label => FocusManager.instance.primaryFocus?.debugLabel;

int _visibleOutlines(WidgetTester tester) => tester
    .widgetList<FocusOutline>(find.byType(FocusOutline))
    .where((outline) => outline.visible)
    .length;

DownloadJob _job(Drama drama, {String state = 'completed'}) => DownloadJob(
  id: '${drama.id}:1',
  drama: drama,
  episode: Episode(const {}, 1),
  state: state,
  created: 1,
  progress: state == 'completed' ? 1 : .5,
  bytes: 1024,
);

Future<void> _open(WidgetTester tester, List<DownloadJob> jobs) async {
  final store = await openStore();
  final repo = FakeRepository()..jobs = jobs;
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
}

void main() {
  testWidgets('批量进出无残留白边：真焦点一处描边', (tester) async {
    await _open(tester, [_job(drama('a', title: '甲剧'))]);
    expect(_label, 'tv-downloads-tab-all');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'tv-downloads-filter');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-batch');
    expect(_visibleOutlines(tester), 1, reason: '进批量前只有批量钮描边');
    // OK 进批量：头部插入全选钮、焦点落首行，筛选图标
    // 不得残留上一位置的描边状态。
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('已选 0 项'), findsOneWidget);
    expect(_label, 'tv-downloads-hongguo:a', reason: '进批量落首行');
    expect(_visibleOutlines(tester), 1, reason: '进批量只有任务行描边，无筛选残留');
    // 勾选后下到底栏：已选行边框是选中标识不是焦点，
    // 可见焦点描边仍只有底栏一处。
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(_visibleOutlines(tester), 1, reason: '勾选后只有任务行焦点描边');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, startsWith('tv-downloads-bar-'), reason: '下到底栏可用钮');
    expect(_visibleOutlines(tester), 1, reason: '底栏聚焦时任务行/筛选无残留描边');
    // 返回退出批量还焦批量钮，描边仍只一处。
    await tester.binding.handlePopRoute();
    await _pump(tester);
    expect(find.text('下载任务'), findsOneWidget);
    expect(_label, 'tv-downloads-batch', reason: '退出批量还焦批量钮');
    expect(_visibleOutlines(tester), 1, reason: '退出批量只有批量钮描边');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('批量底栏禁用钮跳过焦点链且不困死', (tester) async {
    // 已完成 1 集：可用=导出/保留/删除，禁用=暂停/继续重试。
    await _open(tester, [_job(drama('a', title: '甲剧'))]);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await _key(tester, LogicalKeyboardKey.enter);
    expect(_label, 'tv-downloads-hongguo:a');
    // 未选时五钮全禁用：下键停在任务行，不落灰钮、不掉 scope。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-hongguo:a', reason: '未选底栏全禁用，下键停行不困死');
    // 勾选后下到底栏可用钮，左右跳过禁用钮逐格走可用钮。
    await _key(tester, LogicalKeyboardKey.enter);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(
      _label,
      isIn(['tv-downloads-bar-0', 'tv-downloads-bar-3', 'tv-downloads-bar-4']),
      reason: '下键只落可用钮，不落暂停/继续重试灰钮',
    );
    // 左到最左可用钮（导出），右跳暂停+继续重试落保留，再右删除。
    for (var i = 0; i < 4 && _label != 'tv-downloads-bar-0'; i++) {
      await _key(tester, LogicalKeyboardKey.arrowLeft);
    }
    expect(_label, 'tv-downloads-bar-0', reason: '左到导出已选');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-bar-3', reason: '右跳过禁用暂停/继续重试落保留视频');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'tv-downloads-bar-4', reason: '右到删除');
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(_label, 'tv-downloads-bar-3', reason: '左回保留视频');
    // 上回任务行取消勾选：底栏重新全禁用，下键仍停行。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'tv-downloads-hongguo:a', reason: '上回任务行');
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.text('已选 0 项'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_label, 'tv-downloads-hongguo:a', reason: '取消勾选后下键停行');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('批量动作后正聚焦钮变禁用：落明确可用落点', (tester) async {
    await _open(tester, [_job(drama('a', title: '甲剧'))]);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await _key(tester, LogicalKeyboardKey.enter);
    await _key(tester, LogicalKeyboardKey.enter); // 勾选
    await _key(tester, LogicalKeyboardKey.arrowDown);
    for (var i = 0; i < 4 && _label != 'tv-downloads-bar-3'; i++) {
      await _key(
        tester,
        _label == 'tv-downloads-bar-4'
            ? LogicalKeyboardKey.arrowLeft
            : LogicalKeyboardKey.arrowRight,
      );
    }
    expect(_label, 'tv-downloads-bar-3', reason: '落保留视频钮');
    // 保留后清勾选、五钮全禁用：焦点不得掉 scope/停灰钮，
    // 落回任务行可继续操作。
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    expect(find.text('已选 0 项'), findsOneWidget, reason: '保留后清勾选');
    expect(_label, 'tv-downloads-hongguo:a', reason: '底栏全禁用后落回任务行不困死');
    expect(_visibleOutlines(tester), 1, reason: '落回任务行只有一处描边');
  }, timeout: const Timeout(Duration(seconds: 90)));
}
