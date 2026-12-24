import 'package:duanju_app/models.dart';
import 'package:duanju_app/playback_session.dart';
import 'package:duanju_app/ui/player/episode_order.dart';
import 'package:duanju_app/ui/player/playback_handle.dart';
import 'package:duanju_app/sync/full_sync.dart';
import 'package:duanju_app/ui/player/television_player_page.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/update_prompt.dart';
import 'package:duanju_app/ui/widgets/choice_panel.dart';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_player.dart';
import 'support/fakes.dart';

class _Repository extends FakeRepository {
  var _sessions = 0;
  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) async {
    _sessions++;
    return PlaybackPlan(
      url: 'https://media.test/$_sessions.m3u8',
      session: 'session-$_sessions',
      quality: 720,
      qualities: const [720],
    );
  }
}

void main() {
  tearDown(EpisodeOrder.reset);

  testWidgets('312 TV OK纯暂停，上下/菜单键呼菜单，菜单显返回只关菜单', (tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final store = await openStore();
    final player = FakePlayer();
    final session = PlaybackSession(
      repository: _Repository(),
      store: store,
      detail: DramaDetail(drama('show', title: '测试剧'), [
        for (var n = 1; n <= 5; n++) Episode({'currentEpisode': n}, n),
      ]),
      player: player,
      index: 1,
    );
    addTearDown(session.dispose);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: const Scaffold(body: Text('详情页')),
      ),
    );
    navigator.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) =>
            TelevisionPlayerPage(handle: PlaybackHandle.forSession(session)),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(session.ready, isTrue);
    player.progress(
      const Duration(seconds: 30),
      duration: const Duration(seconds: 600),
    );
    await tester.pump();

    bool menuHit() =>
        find.bySemanticsLabel('播放设置').hitTestable().evaluate().isNotEmpty;
    Future<void> key(LogicalKeyboardKey k) async {
      await tester.sendKeyEvent(k);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
    }

    // 菜单自动藏后 OK 纯暂停：只中心图标，底栏不可达。
    await tester.pump(const Duration(seconds: 9));
    expect(menuHit(), isFalse, reason: '菜单已自动藏');
    await key(LogicalKeyboardKey.enter);
    expect(session.paused, isTrue, reason: 'OK暂停');
    expect(find.byKey(const Key('tv-paused-center-only')), findsOneWidget);
    expect(menuHit(), isFalse, reason: '纯暂停不出底部菜单');

    // 左右仍快进退且不呼菜单，仍纯暂停。
    await key(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 700));
    expect(player.seeks.last, const Duration(seconds: 40));
    expect(menuHit(), isFalse, reason: '右键快进不呼菜单');
    expect(find.byKey(const Key('tv-paused-center-only')), findsOneWidget);

    // 下键呼全菜单且不继续播放，中心图标消失。
    await key(LogicalKeyboardKey.arrowDown);
    expect(menuHit(), isTrue, reason: '下键呼全菜单');
    expect(session.paused, isTrue, reason: '呼菜单不继续');
    expect(find.byKey(const Key('tv-paused-center-only')), findsNothing);

    // 菜单显着焦点在播放钮 OK 继续，再 OK 纯暂停藏菜单。
    await key(LogicalKeyboardKey.enter);
    expect(session.paused, isFalse, reason: 'OK继续');
    await key(LogicalKeyboardKey.enter);
    expect(session.paused, isTrue, reason: '再OK暂停');
    expect(menuHit(), isFalse, reason: '菜单显着暂停也纯暂停');
    expect(find.byKey(const Key('tv-paused-center-only')), findsOneWidget);

    // 菜单键呼全菜单落下一集附近，不继续播放。
    await key(LogicalKeyboardKey.contextMenu);
    expect(menuHit(), isTrue, reason: '菜单键呼全菜单');
    expect(session.paused, isTrue);

    // 上键方向呼菜单路径同类：先OK继续+纯暂停，再上键呼菜单。
    await key(LogicalKeyboardKey.arrowLeft); // 下一集->播放钮
    await key(LogicalKeyboardKey.enter);
    expect(session.paused, isFalse);
    await key(LogicalKeyboardKey.enter);
    expect(menuHit(), isFalse);
    await key(LogicalKeyboardKey.arrowUp);
    expect(menuHit(), isTrue, reason: '上键呼全菜单');
    expect(session.paused, isTrue);

    // 菜单显着(暂停)按返回(Esc): 只关菜单回中心图标, 不回详情。
    expect(menuHit(), isTrue);
    await key(LogicalKeyboardKey.escape);
    expect(menuHit(), isFalse, reason: '返回只关菜单');
    expect(find.byKey(const Key('tv-paused-center-only')), findsOneWidget);
    expect(find.text('详情页'), findsNothing, reason: '未退回详情');
    expect(session.paused, isTrue, reason: '关菜单不继续播放');

    // 下键再呼菜单, 系统返回同样只关菜单不退页。
    await key(LogicalKeyboardKey.arrowDown);
    expect(menuHit(), isTrue);
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(menuHit(), isFalse, reason: '系统返回只关菜单');
    expect(find.text('详情页'), findsNothing, reason: '系统返回未退页');

    // 313真机: 同一次遥控返回 goBack键+系统back双触发,
    // 只关菜单不进详情(700ms防重)。
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('详情页'), findsNothing, reason: '双触发不退页');
    // 菜单藏着过防重窗再按系统返回: 退回详情。
    await tester.pump(const Duration(milliseconds: 800));
    await tester.binding.handlePopRoute();
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('详情页'), findsOneWidget, reason: '菜单藏着返回退详情');

    await tester.pumpWidget(const SizedBox.shrink());
    session.dispose();
    await tester.pump();
  });

  testWidgets('312 TV更新横幅焦点落查看更新，左忽略右回', (tester) async {
    var viewed = false;
    await tester.pumpWidget(
      AppScope(
        repository: _Repository(),
        formFactor: FormFactor.television,
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: FilledButton(
                  autofocus: true,
                  onPressed: () => showAppUpdateBanner(
                    context,
                    version: '2.6.18+312',
                    onView: () async => viewed = true,
                  ),
                  child: const Text('内容钮'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('查看更新'), findsOneWidget);
    final focusRect = tester.getRect(
      find.byWidget(FocusManager.instance.primaryFocus!.context!.widget),
    );
    expect(
      focusRect.contains(tester.getCenter(find.text('查看更新'))),
      isTrue,
      reason: 'TV横幅焦点自动落查看更新，不用上键够',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    final leftRect = tester.getRect(
      find.byWidget(FocusManager.instance.primaryFocus!.context!.widget),
    );
    expect(
      leftRect.contains(tester.getCenter(find.text('忽略'))),
      isTrue,
      reason: '左键到忽略',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(viewed, isTrue, reason: '右回查看更新 OK触发');
  });

  testWidgets('312站源抽屉加宽全高，打开模块钉底，焦点格不遮挡', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppScope(
        repository: _Repository(),
        formFactor: FormFactor.television,
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => FilledButton(
                autofocus: true,
                onPressed: () => showChoicePanel<String>(
                  context: context,
                  title: '全部站源',
                  options: [
                    for (var i = 0; i < 40; i++)
                      ChoiceOption(
                        's$i',
                        '站源$i',
                        translate: 'Python',
                        group: 'Python',
                      ),
                  ],
                  selected: 's0',
                  grid: ChoiceGrid.sources,
                  fixedGroups: const ['Python'],
                  showAllGroup: false,
                  action: (
                    label: '打开模块',
                    icon: Icons.extension_rounded,
                    onPressed: () {},
                  ),
                ),
                child: const Text('打开站源'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 400));
    final actionRect = tester.getRect(find.text('打开模块'));
    expect(actionRect.bottom, greaterThan(640), reason: '打开模块钉抽屉底部');
    expect(actionRect.left, greaterThan(640), reason: '抽屉在右侧');
    // 可视区：首屏至少露 6 行站源（旧定高只有约3行）。
    expect(find.text('站源17'), findsOneWidget, reason: '网格可视区加大');
    // 焦点下移多行后焦点格完整在屏内不被动作行遮。
    for (var i = 0; i < 8; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(const Duration(milliseconds: 220));
    }
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'choice-cell|Python|24',
    );
    await tester.pump(const Duration(seconds: 1));
    final focusRect = tester.getRect(find.text('站源24'));
    expect(focusRect.top, greaterThanOrEqualTo(0));
    expect(focusRect.bottom, lessThan(actionRect.top), reason: '焦点格不被底部动作遮挡');
  });

  FullSyncScript script(String path, String body, int at) => FullSyncScript(
    path: path,
    content: base64Encode(utf8.encode(body)),
    modifiedAt: at,
    sha256: sha256.convert(utf8.encode(body)).toString(),
  );

  test('312完全同步合并: 配置/mihomo新者胜, 脚本三方含删除传播', () {
    final a = script('py/a.py', 'a1', 100);
    final bOld = script('js/b.js', 'b1', 100);
    final bNew = script('js/b.js', 'b2', 200);
    final gone = script('py/gone.py', 'g', 100);
    final onlyPhone = script('py/phone.py', 'p', 100);
    final local = FullSyncPayload(
      vodConfig: 'https://old.test/config.json',
      vodConfigUpdatedAt: 100,
      mihomoSubscription: 'https://sub.test/old',
      mihomoUpdatedAt: 300,
      scripts: [a, bOld, onlyPhone],
      baseManifest: {
        a.path: a.sha256,
        bOld.path: bOld.sha256,
        gone.path: gone.sha256,
      },
    );
    final remote = FullSyncPayload(
      vodConfig: 'https://new.test/config.json',
      vodConfigUpdatedAt: 200,
      mihomoSubscription: 'https://sub.test/new',
      mihomoUpdatedAt: 200,
      scripts: [a, bNew, gone],
      baseManifest: {
        a.path: a.sha256,
        bOld.path: bOld.sha256,
        gone.path: gone.sha256,
      },
    );
    final merged = mergeFullSync(local, remote);
    expect(merged.vodConfig, 'https://new.test/config.json', reason: '配置新者胜');
    expect(
      merged.mihomoSubscription,
      'https://sub.test/old',
      reason: 'mihomo本机更新胜',
    );
    final paths = merged.scripts.map((s) => s.path).toSet();
    expect(paths, {
      'py/a.py',
      'js/b.js',
      'py/phone.py',
    }, reason: 'gone单边删除传播, phone独有保留');
    expect(
      merged.scripts.firstWhere((s) => s.path == 'js/b.js').sha256,
      bNew.sha256,
      reason: '脚本改过版胜',
    );
    // 载荷往返校验: 哈希不对拒绝。
    final round = FullSyncPayload.fromJson(merged.toJson());
    expect(round?.scripts.length, 3);
    final bad = merged.toJson();
    (bad['scripts'] as List).first['sha256'] = 'bad';
    expect(FullSyncPayload.fromJson(bad), isNull);
    expect(isValidFullSyncScriptPath('py/../evil.py'), isFalse);
    expect(isValidFullSyncScriptPath('js/sub/x.js'), isTrue);
    // 空不覆盖非空: 新装手机(空,时间戳0/更新)点电视不清接口订阅。
    final emptyNew = mergeFullSync(
      const FullSyncPayload(
        vodConfig: 'https://keep.test/c.json',
        vodConfigUpdatedAt: 100,
        mihomoSubscription: 'https://sub.test/keep',
        mihomoUpdatedAt: 100,
      ),
      const FullSyncPayload(vodConfigUpdatedAt: 999, mihomoUpdatedAt: 999),
    );
    expect(emptyNew.vodConfig, 'https://keep.test/c.json');
    expect(emptyNew.mihomoSubscription, 'https://sub.test/keep');
    // 大写文件名基线小写键: 单边删除仍传播不复活。
    final upper = script('py/Upper.py', 'u', 100);
    final delMerged = mergeFullSyncScripts(
      const [],
      [upper],
      {'py/upper.py': upper.sha256},
      const {},
    );
    expect(delMerged, isEmpty, reason: '大写脚本删除传播');
    // 重复路径(大小写)载荷拒绝。
    final dup = merged.toJson();
    (dup['scripts'] as List).add(script('PY/A.py', 'a1', 100).toJson());
    expect(FullSyncPayload.fromJson(dup), isNull);
  });
}
