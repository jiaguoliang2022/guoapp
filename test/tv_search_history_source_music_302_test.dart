import 'dart:async';
import 'dart:io';

import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/music/music_models.dart';
import 'package:duanju_app/music/music_player.dart';
import 'package:duanju_app/music/music_store.dart';
import 'package:duanju_app/ranking_models.dart';
import 'package:duanju_app/source_modules.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/explore/source_actions.dart';
import 'package:duanju_app/ui/history/history_page.dart';
import 'package:duanju_app/ui/mine/vod_config_page.dart';
import 'package:duanju_app/ui/modules/modules_page.dart';
import 'package:duanju_app/ui/music/music_player_page.dart';
import 'package:duanju_app/ui/search/search_page.dart';
import 'package:duanju_app/ui/widgets/choice_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';
import 'support/source_fixture.dart';

/// 302 F 路：搜索/历史撤销条、历史列记忆、站源清除落点/
/// busy 停止/进度弹窗 BACK、文件浏览器、站源弹窗空签、
/// 音乐队列 autofocus 门控。真实页面 + TV 六键逐边断言。

Widget _app(
  FakeRepository repository,
  LocalStore store,
  Widget page, {
  FormFactor form = FormFactor.television,
}) => AppScope(
  repository: repository,
  formFactor: form,
  child: MaterialApp(
    home: Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.select, includeRepeats: false):
            ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.gameButtonA, includeRepeats: false):
            ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.enter, includeRepeats: false):
            ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.numpadEnter, includeRepeats: false):
            ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.space, includeRepeats: false):
            ActivateIntent(),
      },
      child: page,
    ),
  ),
);

void _tv(WidgetTester tester, [Size size = const Size(1280, 720)]) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump();
}

Future<void> _flush(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 250)),
  );
  await _settle(tester);
}

Future<void> _waitText(WidgetTester tester, String text) async {
  for (var i = 0; i < 40; i++) {
    if (find.text(text).evaluate().isNotEmpty) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
  }
}

Future<void> _key(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  int times = 1,
}) async {
  for (var i = 0; i < times; i++) {
    await tester.sendKeyEvent(key);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();
  }
}

/// 系统 BACK：走 Navigator maybePop（PopScope 拦截点）。
Future<void> _back(WidgetTester tester) async {
  final navigator = tester.state<NavigatorState>(find.byType(Navigator).first);
  await navigator.maybePop();
  await _settle(tester);
}

String? get _label => FocusManager.instance.primaryFocus?.debugLabel;

bool _focusLost() {
  final primary = FocusManager.instance.primaryFocus;
  return primary == null || primary is FocusScopeNode;
}

bool _focusedWithin(Finder finder) {
  if (_focusLost()) return false;
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;
  final targets = <Element>{};
  void collect(Element element) {
    targets.add(element);
    element.visitChildElements(collect);
  }

  for (final element in finder.evaluate()) {
    collect(element);
  }
  if (targets.contains(context)) return true;
  var found = false;
  context.visitAncestorElements((element) {
    if (targets.contains(element)) {
      found = true;
      return false;
    }
    return true;
  });
  if (found) return true;
  // 焦点节点常在卡片 InkWell 上、标题是其后代：目标的
  // 祖先链含焦点 element 也算落在该卡。
  for (final target in targets) {
    target.visitAncestorElements((element) {
      if (element == context) {
        found = true;
        return false;
      }
      return true;
    });
    if (found) return true;
  }
  return false;
}

Future<LocalStore> _historyStore(WidgetTester tester, int count) async {
  final store = await openStore();
  final today = DateTime.now();
  final noon = DateTime(today.year, today.month, today.day, 12);
  await tester.runAsync(
    () => store.restoreHistory([
      for (var i = 1; i <= count; i++)
        WatchEntry(
          drama: drama('h$i', title: '历史剧$i'),
          episode: 1,
          position: 10,
          duration: 100,
          updatedAt: noon.subtract(Duration(minutes: i)),
        ),
    ]),
  );
  return store;
}

class _SearchRepository extends FakeRepository {
  @override
  Future<RankingPage> rankings(
    RankingBoard board, {
    int page = 1,
    bool force = false,
  }) async => RankingPage(
    items: [RankingItem(1, drama('hot1', title: '热搜剧甲'))],
    page: page,
  );

  @override
  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
    String lane = '',
    bool force = false,
  }) async {
    if (query.isEmpty) return CatalogPage(const [], page: page);
    return CatalogPage(
      [
        for (var i = 0; i < 12; i++)
          Drama(
            id: '$source:s$i',
            source: source,
            title: '$source搜到第$i部',
            category: '真人剧',
            episodes: 80,
          ),
      ],
      page: page,
    );
  }
}

const _searchSource = SourceSite(
  'hongguo',
  '红果',
  '',
  pagedSearch: true,
  searchSuggestions: true,
);

class _GateRepository extends FakeRepository {
  Completer<List<CatvodSite>>? sitesGate;
  Completer<ModuleCode>? codeGate;

  @override
  Future<List<SourceModule>> modules() async => const [
    SourceModule(id: 'mod-a', name: '模块甲', version: '1', installed: true),
  ];

  @override
  Future<List<CatvodSite>> catvodSites({
    String url = '',
    String text = '',
  }) => sitesGate?.future ?? Future.value(const []);

  @override
  Future<ModuleCode> moduleCode(String id) =>
      codeGate?.future ??
      Future.value(const ModuleCode(id: 'mod-a', name: '模块甲', version: '1', manifest: '{}', code: ''));
}

void main() {
  testWidgets('历史删除撤销条：六键够得着、左右走、OK 撤销还焦首项', (tester) async {
    _tv(tester);
    final store = await _historyStore(tester, 3);
    await tester.pumpWidget(
      _app(FakeRepository(), store, HistoryPage(store: store)),
    );
    await _settle(tester);
    expect(_focusedWithin(find.text('历史剧1')), isTrue, reason: '首焦首项');

    // 上到头行，右到「编辑」进编辑态。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_focusLost(), isFalse, reason: '上到头行有落点');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'history-edit', reason: '头行右到编辑');
    await _key(tester, LogicalKeyboardKey.space);
    await _settle(tester);
    expect(_focusedWithin(find.text('历史剧1')), isTrue, reason: '编辑态落首项');
    await _key(tester, LogicalKeyboardKey.space);
    await _settle(tester);
    // 上到编辑头行显式落「全选」（305 B 显式段表，不再
    // 按列几何猜删除），右1下到「删除」。
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_label, 'history-select-all', reason: '头行显式落全选');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, 'history-delete', reason: '右1下到删除');
    await _key(tester, LogicalKeyboardKey.space);
    await _flush(tester);

    expect(store.history.length, 2, reason: '单条已删');
    expect(find.byKey(const ValueKey('undo-bar-undo')), findsOneWidget);
    expect(
      _focusedWithin(find.byKey(const ValueKey('undo-bar-undo'))),
      isTrue,
      reason: '撤销条首焦落撤销钮（SnackBar 够不着的修复）',
    );
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(
      _focusedWithin(find.byKey(const ValueKey('undo-bar-close'))),
      isTrue,
      reason: '右到关闭',
    );
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(
      _focusedWithin(find.byKey(const ValueKey('undo-bar-undo'))),
      isTrue,
      reason: '左回撤销',
    );
    await _key(tester, LogicalKeyboardKey.space);
    await _flush(tester);
    expect(store.history.length, 3, reason: '撤销恢复记录');
    expect(find.byKey(const ValueKey('undo-bar-undo')), findsNothing);
    expect(_focusedWithin(find.text('历史剧1')), isTrue, reason: '关条还焦首项');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('历史头行与网格上下往返记列', (tester) async {
    _tv(tester);
    final store = await _historyStore(tester, 14);
    await tester.pumpWidget(
      _app(FakeRepository(), store, HistoryPage(store: store)),
    );
    await _settle(tester);
    await _key(tester, LogicalKeyboardKey.arrowRight, times: 2);
    expect(_focusedWithin(find.text('历史剧3')), isTrue, reason: '右移两格到第3列');
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_focusLost(), isFalse, reason: '上到头行');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(
      _focusedWithin(find.text('历史剧3')),
      isTrue,
      reason: '头行下回原列第3格，不落头行正下方右侧格',
    );
    // 网格内下行再上行同列。
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_focusLost(), isFalse);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_focusedWithin(find.text('历史剧3')), isTrue, reason: '下行上回同列');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('搜索追剧不抢焦：OK 追剧保焦、再按一次撤销', (tester) async {
    // ONLY_HONGGUO 单站源无聚合行追剧钮，本用例不适用
    // （CI 双变体阻塞，302 整合实证）。
    if (!allSourcesEnabled) return;
    _tv(tester);
    final store = await openStore({'transformed': true, 'configLoaded': true});
    await tester.runAsync(() => store.setSearchAggregate(true));
    final repository = _SearchRepository()
      ..boardList = const [
        RankingBoard(
          id: 'hongguo-rank:all:ranklist_hot_search_sc',
          source: 'hongguo',
          name: '热搜榜',
          group: 'all',
          groupName: '全部',
        ),
      ];
    await tester.pumpWidget(
      _app(
        repository,
        store,
        SearchPage(store: store, source: _searchSource, query: '剧'),
      ),
    );
    await _settle(tester);
    await _flush(tester);
    expect(_focusLost(), isFalse, reason: '搜索结果有首焦');
    // 聚合流式到达时序不定（CI 慢机首焦先落本站网格）：
    // 有界轮询等聚合行首焦落定再按右键，不靠固定等待。
    for (var i = 0; i < 40 && !(_label ?? '').startsWith('aggRow|'); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
    }
    expect(_label, startsWith('aggRow|'), reason: '聚合行首焦落定');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_label, startsWith('aggFollow|'), reason: '行右进追剧钮');
    final followLabel = _label;
    await _key(tester, LogicalKeyboardKey.space);
    await _flush(tester);
    expect(store.favoritesAll.length, 1, reason: '已追剧');
    // G 路口径：追剧不弹撤销条抢焦/遮挡，焦点保在追剧钮，
    // 再按一次即撤销（六键可达）。
    expect(_label, followLabel, reason: '切换后保焦不被撤销条抢走');
    expect(find.byKey(const ValueKey('undo-bar-undo')), findsNothing);
    await _key(tester, LogicalKeyboardKey.space);
    await _flush(tester);
    expect(store.favoritesAll.length, 0, reason: '再按一次撤销追剧');
    expect(_label, followLabel, reason: '撤销后仍保焦追剧钮');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('站源弹窗默认空签：落有站源签、全空落分类签可换签', (tester) async {
    _tv(tester);
    final store = await openStore();
    Widget home(List<ChoiceOption<String>> options) => Scaffold(
      body: Builder(
        builder: (context) => ElevatedButton(
          autofocus: true,
          onPressed: () => showChoicePanel<String>(
            context: context,
            title: '全部站源',
            options: options,
            selected: 'missing',
            grid: ChoiceGrid.sources,
            fixedGroups: const ['模块', 'Python', 'JS', '在线'],
            showAllGroup: false,
            action: (label: '打开模块', icon: Icons.extension, onPressed: () {}),
          ),
          child: const Text('打开站源'),
        ),
      ),
    );
    await tester.pumpWidget(
      _app(
        FakeRepository(),
        store,
        home(const [
          ChoiceOption('py1', 'Python站甲', group: 'Python'),
          ChoiceOption('py2', 'Python站乙', group: 'Python'),
        ]),
      ),
    );
    await _settle(tester);
    await _key(tester, LogicalKeyboardKey.space);
    await _settle(tester);
    expect(find.text('Python站甲'), findsOneWidget, reason: '默认落有站源的 Python 签');
    expect(_focusLost(), isFalse, reason: '打开有首焦，不停空签');
    expect(_focusedWithin(find.text('Python站甲')), isTrue, reason: '首焦首格');
    await _back(tester);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(_app(FakeRepository(), store, home(const [])));
    await _settle(tester);
    await _key(tester, LogicalKeyboardKey.space);
    await _settle(tester);
    expect(find.text('这个分类里还没有站源'), findsOneWidget);
    expect(_focusLost(), isFalse, reason: '全空打开有首焦');
    expect(_focusedWithin(find.text('模块')), isTrue, reason: '首焦落当前分类签');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_focusLost(), isFalse, reason: '分类签右移有落点');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('文件浏览器：空目录落取消、BACK 是取消不是系统选择器', (tester) async {
    _tv(tester);
    final store = await openStore();
    final root = Directory.systemTemp.createTempSync('candy-browser-');
    addTearDown(() => root.deleteSync(recursive: true));
    Directory('${root.path}/空夹').createSync();
    File('${root.path}/甲.py').writeAsStringSync('# py');
    List<File>? result;
    var completed = false;
    Widget home() => Scaffold(
      body: Builder(
        builder: (context) => ElevatedButton(
          autofocus: true,
          onPressed: () async {
            result = await showDialog<List<File>>(
              context: context,
              builder: (_) =>
                  LocalFileBrowser(extension: 'py', rootPath: root.path),
            );
            completed = true;
          },
          child: const Text('选文件'),
        ),
      ),
    );
    await tester.pumpWidget(_app(FakeRepository(), store, home()));
    await _settle(tester);
    await _key(tester, LogicalKeyboardKey.space);
    await _waitText(tester, '空夹');
    await _settle(tester);
    expect(find.text('空夹'), findsOneWidget);
    expect(_focusedWithin(find.text('空夹')), isTrue, reason: '首焦首个文件夹');
    await _key(tester, LogicalKeyboardKey.space);
    await _waitText(tester, '这个文件夹里没有 .py 文件');
    await _settle(tester);
    expect(find.textContaining('没有 .py 文件'), findsOneWidget);
    expect(_label, 'file-browser-cancel', reason: '空目录落取消钮');
    await _back(tester);
    await _flush(tester);
    expect(completed, isTrue);
    expect(result, isNotNull, reason: 'BACK 返回空表（取消），不是 null 系统选择器');
    expect(result, isEmpty);
    expect(find.text('选文件'), findsOneWidget, reason: '回到原页');

    // 点「系统选择器」才返回 null。
    completed = false;
    result = const [];
    await _key(tester, LogicalKeyboardKey.space);
    await _waitText(tester, '系统选择器');
    await _settle(tester);
    await tester.tap(find.text('系统选择器'));
    await _flush(tester);
    expect(completed, isTrue);
    expect(result, isNull, reason: '只有系统选择器钮返回 null');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('清除接口后焦点落本地资源钮，不落禁用载入钮', (tester) async {
    _tv(tester);
    final store = await openStore({
      'vodConfigAddress': 'https://example.com/config.json',
    });
    await tester.pumpWidget(
      _app(_GateRepository(), store, VodConfigPage(store: store)),
    );
    await _flush(tester);
    await tester.tap(find.text('清除接口'));
    await _settle(tester);
    expect(find.text('清除影视配置？'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await _key(tester, LogicalKeyboardKey.space);
    await _flush(tester);
    expect(store.vodConfigAddress, isEmpty, reason: '接口已清除');
    expect(_label, 'vod-local-resources', reason: '焦点落常启用本地资源钮');
    expect(_focusLost(), isFalse);
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('仓库签 busy：BACK 送焦停止钮、OK 停止保留当前接口', (tester) async {
    _tv(tester);
    final store = await openStore({
      'vodConfigAddress': 'https://example.com/config.json',
    });
    final repository = _GateRepository()..sitesGate = Completer();
    await tester.pumpWidget(
      _app(repository, store, VodConfigPage(store: store, embedded: true)),
    );
    await _flush(tester);
    await tester.tap(find.text('载入接口'));
    await _settle(tester);
    expect(find.text('停止载入'), findsOneWidget, reason: '拉站点阶段就有停止钮');
    await _back(tester);
    expect(find.text('停止载入'), findsOneWidget, reason: 'BACK 被拦不退页');
    expect(_label, 'vod-apply', reason: 'BACK 把焦点送到停止钮');
    await _key(tester, LogicalKeyboardKey.space);
    await _settle(tester);
    expect(find.text('正在停止…'), findsOneWidget);
    repository.sitesGate!.complete(const []);
    await _flush(tester);
    expect(find.textContaining('已取消载入'), findsOneWidget);
    expect(store.vodConfigAddress, 'https://example.com/config.json');
    expect(find.text('载入接口'), findsOneWidget, reason: '停止后按钮恢复');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('站源弹窗载入进度：BACK 请求取消、完成不误退整页', (tester) async {
    _tv(tester);
    // 预填当前接口地址，载入钮直接可用（不碰 E 路输入组件）。
    final store = await openStore({
      'transformed': true,
      'configLoaded': true,
      'vodConfigAddress': 'https://example.com/config.json',
    });
    final repository = _GateRepository()..sitesGate = Completer();
    await tester.pumpWidget(
      _app(
        repository,
        store,
        Scaffold(
          body: Builder(
            builder: (context) => ElevatedButton(
              autofocus: true,
              onPressed: () => pickSource(context, store),
              child: const Text('站源'),
            ),
          ),
        ),
      ),
    );
    await _flush(tester);
    await _key(tester, LogicalKeyboardKey.space);
    await _flush(tester);
    expect(find.text('全部站源'), findsOneWidget);
    await tester.tap(find.text('载入'));
    await _settle(tester);
    expect(find.text('正在载入接口…'), findsOneWidget);
    expect(find.text('停止载入'), findsOneWidget, reason: '进度弹窗有停止入口');
    expect(_focusLost(), isFalse, reason: '停止钮首焦');
    await _back(tester);
    expect(find.text('正在载入接口…'), findsOneWidget, reason: 'BACK 请求取消不关弹窗裸跑');
    repository.sitesGate!.complete(const []);
    await _flush(tester);
    await _flush(tester);
    expect(find.text('正在载入接口…'), findsNothing, reason: '完成关进度弹窗');
    expect(find.text('站源'), findsOneWidget, reason: '不误退整页');
    expect(find.text('全部站源'), findsOneWidget, reason: '重开站源弹窗');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('导出进度弹窗 BACK 请求取消、完成不误退模块页', (tester) async {
    _tv(tester);
    final store = await openStore({'transformed': true, 'configLoaded': true});
    final repository = _GateRepository()..codeGate = Completer();
    await tester.pumpWidget(
      _app(repository, store, ModulesPage(store: store)),
    );
    await _flush(tester);
    await tester.tap(find.text('已安装').first);
    await _flush(tester);
    expect(find.text('一键导出全部'), findsOneWidget);
    await tester.tap(find.text('一键导出全部'));
    await _settle(tester);
    expect(find.text('取消导出'), findsOneWidget);
    expect(_focusLost(), isFalse, reason: '取消钮首焦');
    await _back(tester);
    expect(find.text('取消导出'), findsOneWidget, reason: 'BACK 请求取消不关弹窗');
    expect(find.textContaining('正在取消'), findsOneWidget);
    repository.codeGate!.complete(
      const ModuleCode(id: 'mod-a', name: '模块甲', version: '1', manifest: '{}', code: ''),
    );
    await _flush(tester);
    await _flush(tester);
    expect(find.text('取消导出'), findsNothing, reason: '完成关进度弹窗');
    expect(find.byType(ModulesPage), findsOneWidget, reason: '模块页还在，不误退');
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('音乐队列：手机不抢焦、TV 落当前曲、变空落空态', (tester) async {
    final store = await openStore();
    final music = MusicStore(store);
    addTearDown(music.dispose);
    final player = MusicPlayer.instance;
    MusicSong song(String name) =>
        MusicSong(source: 'wy', name: name, singer: '歌手$name');
    player.queue = [song('甲'), song('乙'), song('丙')];
    player.index = 1;
    addTearDown(() {
      player.queue = [];
      player.index = -1;
    });

    // 手机形态打开队列不抢焦。
    _tv(tester, const Size(420, 800));
    await tester.pumpWidget(
      _app(
        FakeRepository(),
        store,
        MusicPlayerPage(store: store, music: music),
        form: FormFactor.phone,
      ),
    );
    await _settle(tester);
    await tester.tap(find.byIcon(Icons.queue_music));
    await _settle(tester);
    expect(find.text('丙'), findsOneWidget, reason: '队列底单打开');
    expect(
      _focusedWithin(find.text('乙')),
      isFalse,
      reason: '手机打开队列不 autofocus 当前曲',
    );
    await _back(tester);

    // TV 落当前曲；队列变空落空态。
    await tester.pumpWidget(const SizedBox());
    _tv(tester);
    await tester.pumpWidget(
      _app(
        FakeRepository(),
        store,
        MusicPlayerPage(store: store, music: music),
      ),
    );
    await _settle(tester);
    await tester.tap(find.byIcon(Icons.queue_music));
    await _settle(tester);
    expect(_focusLost(), isFalse, reason: 'TV 队列有落点');
    player.queue = [];
    player.index = -1;
    player.simulatePositionTick();
    await _settle(tester);
    expect(find.text('队列里还没有歌曲'), findsOneWidget);
    expect(_label, 'music-queue-empty', reason: '变空落空态不悬空');
    expect(tester.takeException(), isNull);
  }, timeout: const Timeout(Duration(seconds: 90)));
}
