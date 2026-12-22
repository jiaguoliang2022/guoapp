import 'dart:async';
import 'dart:convert';

import 'package:duanju_app/listen/listen_page.dart';
import 'package:duanju_app/local_profiles.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/remote/scan_push_page.dart';
import 'package:duanju_app/reserve/reservation_book.dart';
import 'package:duanju_app/reserve/reserve_page.dart';
import 'package:duanju_app/stats/watch_stats_page.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// 我的页四子页（听剧/预约/观看统计/扫码推送）TV 六键闭环：
/// 进页首焦、逐格移动、行尾钮左右可达、空态落点、统计纯
/// 展示段滚到底。手机形态不自动聚焦（不动口径）。
Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 220));
  await tester.pump();
}

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await _pump(tester);
}

FocusNode? get _primary => FocusManager.instance.primaryFocus;

bool get _hasRealFocus => _primary != null && _primary is! FocusScopeNode;

Rect _primaryRect() {
  final box = _primary!.context!.findRenderObject()! as RenderBox;
  return box.localToGlobal(Offset.zero) & box.size;
}

bool _primaryIn<T extends Widget>() =>
    _primary?.context?.findAncestorWidgetOfExactType<T>() != null;

String? get _primaryTooltip =>
    _primary?.context?.findAncestorWidgetOfExactType<IconButton>()?.tooltip;

/// detail 挂起的仓储：听剧 loading 保焦用例控制加载时长。
class _PendingDetailRepository extends FakeRepository {
  final pending = Completer<DramaDetail>();

  @override
  Future<DramaDetail> detail(Drama drama) {
    detailRequests++;
    return pending.future;
  }
}

Future<void> _open(
  WidgetTester tester,
  Widget page, {
  FormFactor formFactor = FormFactor.television,
  Size size = const Size(1280, 720),
  FakeRepository? repository,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    AppScope(
      repository: repository ?? FakeRepository(),
      formFactor: formFactor,
      child: MaterialApp(theme: ThemeData.dark(), home: page),
    ),
  );
  await _pump(tester);
  await _pump(tester);
}

void main() {
  testWidgets('听剧 TV：首焦第一行，上下逐格；空态有落点', (tester) async {
    final store = await openStore();
    for (var i = 1; i <= 3; i++) {
      await store.saveWatch(watching(drama('l$i', title: '听剧第$i部')));
    }
    await _open(tester, ListenPage(store: store));
    expect(_hasRealFocus, isTrue, reason: '进页首焦不掉 scope');
    // 测试封面必失败：TV 小封面不渲染重试钮，方向键落点
    // 不被重试海报劫走。
    expect(find.byTooltip('重试海报'), findsNothing, reason: 'TV 无封面重试钮');
    // 首焦行在三行标题之一上（同时间记录排序不作断言）。
    expect(
      [
        for (var i = 1; i <= 3; i++)
          _primaryRect().contains(tester.getCenter(find.text('听剧第$i部'))),
      ].where((hit) => hit).length,
      1,
      reason: '首焦落听剧行',
    );
    final first = _primary;
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_primary, isNot(first), reason: '下键逐格');
    final second = _primary;
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_primary, isNot(second));
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_primary, second, reason: '上键回上一行');

    final empty = await openStore();
    await _open(tester, ListenPage(store: empty));
    expect(find.text('先看一部剧，这里就能接着听。'), findsOneWidget);
    expect(_hasRealFocus, isTrue, reason: '空态落点不掉 scope');
    final landing = _primary;
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_primary, landing, reason: '空态下键停住不乱跳');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('听剧 TV loading 行保焦：确认后加载中焦点不掉 scope', (tester) async {
    final store = await openStore();
    final item = drama('loading1', title: '加载中的剧');
    await store.saveWatch(watching(item));
    final repository = _PendingDetailRepository();
    await _open(tester, ListenPage(store: store), repository: repository);
    expect(_hasRealFocus, isTrue, reason: '进页首焦');
    final row = _primary;
    await _key(tester, LogicalKeyboardKey.enter);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    // loading 行 onTap 若置 null 禁用，正聚焦行掉焦回
    // scope；noop 保焦口径下焦点仍在本行。
    expect(_primary, row, reason: 'loading 保焦不掉 scope');
    // 加载中再确认无动作、不重复发 detail。
    await _key(tester, LogicalKeyboardKey.enter);
    expect(_primary, row, reason: 'loading 再确认仍保焦');
    expect(repository.detailRequests, 1, reason: 'loading 不重复请求');
    repository.pending.complete(DramaDetail(item, const []));
    await _pump(tester);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(_primary, row, reason: '加载结束焦点仍在本行');
    // 无集数走错误 SnackBar，等它自动消失免留挂起定时器。
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 1));
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('听剧手机形态不自动聚焦（手机不动）', (tester) async {
    final store = await openStore();
    await store.saveWatch(watching(drama('p1', title: '手机听剧')));
    await _open(
      tester,
      ListenPage(store: store),
      formFactor: FormFactor.phone,
      size: const Size(400, 800),
    );
    expect(_hasRealFocus, isFalse, reason: '手机进页不抢焦点');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('预约 TV：首焦已预约行，右键逐格到行尾钮，下键到预约钮', (tester) async {
    final store = await openStore();
    final reserved = drama('r1', title: '已预约的剧');
    await ReservationBook(
      store.preferences,
      profileId: store.profile.id,
    ).reserve(reserved);
    await store.toggleFavorite(drama('r2', title: '候选的剧'));
    await _open(tester, ReservePage(store: store));
    expect(_hasRealFocus, isTrue, reason: '进页首焦');
    expect(
      _primaryRect().contains(tester.getCenter(find.text('已预约的剧'))),
      isTrue,
      reason: '首焦落已预约行',
    );
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_primaryTooltip, '备注与预计日期', reason: '右键到行尾备注钮');
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_primaryTooltip, '取消预约', reason: '再右到取消钮');
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(_primaryTooltip, '备注与预计日期', reason: '左键回备注钮');
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(_primaryTooltip, isNull, reason: '再左回行主体');
    expect(_hasRealFocus, isTrue);
    // 测试封面必失败：TV 小封面不渲染重试钮。候选行封面
    // 在行主体外，此前下键会落到候选封面的重试海报钮，
    // 而不是预约钮（真 bug）。
    expect(find.byTooltip('重试海报'), findsNothing, reason: 'TV 无封面重试钮');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_primaryTooltip, isNot('重试海报'), reason: '下键不落封面重试钮');
    // FilledButton.tonalIcon 运行时是子类，精确类型祖先查不到，
    // 用落点矩形含候选行「预约」钮文字中心断言。
    expect(
      _primaryRect().contains(tester.getCenter(find.text('预约').last)),
      isTrue,
      reason: '下键到候选预约钮',
    );
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(_primaryTooltip, isNot('重试海报'), reason: '上键不落封面重试钮');
    // 预约钮上键走显式链回已预约行主体，绝不落同列取消钮
    // （顺手 OK 误取消，P2）。
    expect(_primaryTooltip, isNull, reason: '上键回行主体不落取消钮');
    expect(
      _primaryRect().contains(tester.getCenter(find.text('已预约的剧'))),
      isTrue,
      reason: '回已预约行主体',
    );
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('预约 TV：取消预约后焦点落回本页不掉 scope', (tester) async {
    final store = await openStore();
    await ReservationBook(
      store.preferences,
      profileId: store.profile.id,
    ).reserve(drama('c1', title: '要取消的剧'));
    await store.toggleFavorite(drama('c2', title: '候选的剧'));
    await _open(tester, ReservePage(store: store));
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(_primaryTooltip, '取消预约');
    await _key(tester, LogicalKeyboardKey.enter);
    await _pump(tester);
    expect(find.text('要取消的剧'), findsNothing, reason: '已取消移出已预约');
    expect(_hasRealFocus, isTrue, reason: '取消后还焦本页，六键不中断');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('预约 TV 空态：无预约无候选时空态卡落点', (tester) async {
    final store = await openStore();
    await _open(tester, ReservePage(store: store));
    expect(find.text('还没有预约，从下面挑一部等下一季吧。'), findsOneWidget);
    expect(_hasRealFocus, isTrue, reason: '空态落点不掉 scope');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('观看统计 TV：首焦周期分段，左右切段，下键逐段滚到底', (tester) async {
    final store = await openStore();
    await store.saveWatch(watching(drama('s1', title: '常看的剧')));
    await _open(tester, WatchStatsPage(store: store));
    expect(_hasRealFocus, isTrue, reason: '进页首焦');
    // 测试封面必失败：常看行 TV 小封面不渲染重试钮。
    expect(find.byTooltip('重试海报'), findsNothing, reason: 'TV 无封面重试钮');
    expect(
      _primaryRect().contains(tester.getCenter(find.text('本周'))),
      isTrue,
      reason: '首焦落当前周期分段',
    );
    await _key(tester, LogicalKeyboardKey.arrowRight);
    expect(
      _primaryRect().contains(tester.getCenter(find.text('本月'))),
      isTrue,
      reason: '右键切到本月分段',
    );
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    expect(
      _primaryRect().contains(tester.getCenter(find.text('本周'))),
      isTrue,
      reason: '左键回本周分段',
    );
    // 纯展示段逐段落焦滚动：注脚滚入视口即到底，全程不掉 scope。
    final footnote = find.textContaining('总时长按观看进度估算');
    var reachedBottom = false;
    for (var i = 0; i < 16 && !reachedBottom; i++) {
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(_hasRealFocus, isTrue, reason: '第 ${i + 1} 下焦点不掉 scope');
      reachedBottom = tester.getRect(footnote).bottom <= 720;
    }
    expect(reachedBottom, isTrue, reason: '下键能滚到底看注脚');
    expect(find.text('活跃时段'), findsOneWidget);
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('观看统计 TV：常看段消失后日历段焦点不漂移', (tester) async {
    final store = await openStore();
    await store.saveWatch(watching(drama('s2', title: '常看的剧二')));
    await _open(tester, WatchStatsPage(store: store));
    expect(find.textContaining('常看'), findsWidgets, reason: '常看段在场');
    // 下键逐段走到观看日历展示段。
    var onCalendar = false;
    for (var i = 0; i < 16 && !onCalendar; i++) {
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(_hasRealFocus, isTrue, reason: '第 ${i + 1} 下焦点不掉 scope');
      onCalendar = _primaryRect().contains(tester.getCenter(find.text('观看日历')));
    }
    expect(onCalendar, isTrue, reason: '下键能落到日历段');
    final calendarFocus = _primary;
    // 清历史让常看段消失：四展示段无 ValueKey 时同类型
    // FocusRing 按位置错位复用，日历焦点节点被活跃时段
    // 段接管漂移一整段；带 key 后焦点仍停日历段。
    await store.clearHistory();
    await _pump(tester);
    expect(find.textContaining('常看'), findsNothing, reason: '常看段已消失');
    expect(_primary, calendarFocus, reason: '焦点节点不漂移');
    expect(
      _primaryRect().contains(tester.getCenter(find.text('观看日历'))),
      isTrue,
      reason: '焦点仍在日历段',
    );
    expect(
      _primaryRect().contains(tester.getCenter(find.text('活跃时段'))),
      isFalse,
      reason: '焦点没漂到时段段',
    );
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('扫码推送 TV：首焦接收开关；非管理员空态有落点', (tester) async {
    final store = await openStore();
    await _open(tester, ScanPushPage(store: store));
    expect(_hasRealFocus, isTrue, reason: '进页首焦');
    expect(_primaryIn<Switch>(), isTrue, reason: '首焦落接收开关');
    await _key(tester, LogicalKeyboardKey.arrowDown);
    expect(_hasRealFocus, isTrue, reason: '接收关闭时下键不掉 scope');
    // 305 F2 段表化：下键落发送端地址字段（此前几何够不着
    // 停在开关，发送半边遥控不可达）。
    expect(_primary?.debugLabel, 'scan-push-manual-url', reason: '下键落发送端地址');

    final viewer = await openStore(viewerPreferences);
    await _open(tester, ScanPushPage(store: viewer));
    expect(find.textContaining('当前用户不是管理员'), findsOneWidget);
    expect(_hasRealFocus, isTrue, reason: '非管理员空态落点不掉 scope');
    expect(_primaryIn<Switch>(), isFalse, reason: '禁用开关不落焦');
  }, timeout: const Timeout(Duration(seconds: 90)));

  testWidgets('扫码推送 TV：非管理员切回管理员后还焦接收开关', (tester) async {
    // 管理员无密码版访客配置：切回管理员不用 PIN。
    final store = await openStore({
      'profiles': jsonEncode([
        const LocalProfile(id: 'default', name: '管理员', admin: true).toJson(),
        const LocalProfile(
          id: 'viewer',
          name: '访客',
          sources: ['hongguo'],
          download: false,
        ).toJson(),
      ]),
      'activeProfile': 'viewer',
    });
    await _open(tester, ScanPushPage(store: store));
    expect(find.textContaining('当前用户不是管理员'), findsOneWidget);
    expect(_hasRealFocus, isTrue, reason: '空态落点不掉 scope');
    expect(_primaryIn<Switch>(), isFalse, reason: '禁用开关不落焦');
    // 切回管理员：空态说明被拆、其焦点掉 scope，postFrame
    // 必须还焦接收开关（autofocus 只在开关首挂时生效，
    // 开关早已挂树不会自己落焦）。
    await store.switchProfile('default');
    await _pump(tester);
    await _pump(tester);
    expect(find.textContaining('当前用户不是管理员'), findsNothing);
    expect(_hasRealFocus, isTrue, reason: '切回管理员焦点不掉 scope');
    expect(_primaryIn<Switch>(), isTrue, reason: '还焦接收开关');
  }, timeout: const Timeout(Duration(seconds: 90)));
}
