import 'package:duanju_app/app_device.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ranking_models.dart';
import 'package:duanju_app/ui/app.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/downloads/downloads_page.dart';
import 'package:duanju_app/ui/follow/follow_page.dart';
import 'package:duanju_app/ui/history/history_page.dart';
import 'package:duanju_app/ui/ranking/ranking_page.dart';
import 'package:duanju_app/ui/search/search_page.dart';
import 'package:duanju_app/ui/shell/app_shell.dart';
import 'package:duanju_app/ui/v3/v3_home.dart';
import 'package:duanju_app/ui/settings/settings_page.dart';
import 'package:duanju_app/ui/swipe/swipe_feed_page.dart';
import 'package:duanju_app/ui/terms_page.dart';
import 'package:duanju_app/ui/v3/v3_chips.dart';
import 'package:duanju_app/ui/widgets/drama_grid.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';
import 'support/pump_until.dart';

void main() {
  group('形态判定：TV/PC/手机分开', () {
    test('电视包固定电视形态，不看存档模式', () {
      for (final mode in ['auto', 'phone', 'pad', 'window', null]) {
        expect(
          resolveFormFactor(
            televisionFlavor: true,
            deviceTelevision: false,
            displayMode: mode,
            desktop: false,
          ),
          FormFactor.television,
        );
      }
    });

    test('设备是电视时，同步来的 pad/window 不得降级成 PC 形态', () {
      for (final mode in ['auto', 'phone', 'pad', 'window', null]) {
        expect(
          resolveFormFactor(
            televisionFlavor: false,
            deviceTelevision: true,
            displayMode: mode,
            desktop: false,
          ),
          FormFactor.television,
          reason: 'displayMode=$mode',
        );
      }
    });

    test('非电视设备按用户选择，window 在安卓落平板、自动返回 null', () {
      FormFactor? resolve(String? mode, {bool desktop = false}) =>
          resolveFormFactor(
            televisionFlavor: false,
            deviceTelevision: false,
            displayMode: mode,
            desktop: desktop,
          );
      expect(resolve('television'), FormFactor.television);
      expect(resolve('phone'), FormFactor.phone);
      expect(resolve('pad'), FormFactor.pad);
      expect(resolve('window'), FormFactor.pad);
      expect(resolve('window', desktop: true), FormFactor.window);
      expect(resolve('auto'), isNull);
      expect(resolve(null), isNull);
    });
  });

  group('按键吞没：遥控键不能被当键盘焦点键吞掉', () {
    bool block({
      bool television = false,
      bool desktop = false,
      FormFactor? formFactor,
      LogicalKeyboardKey key = LogicalKeyboardKey.arrowDown,
      bool textField = false,
      bool controls = false,
    }) => shouldBlockFocusKey(
      television: television,
      desktop: desktop,
      formFactor: formFactor,
      key: key,
      textFieldFocused: textField,
      keyboardControls: controls,
    );

    test('电视形态方向键/确认键/Tab 永不吞', () {
      for (final key in [
        LogicalKeyboardKey.arrowUp,
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.arrowRight,
        LogicalKeyboardKey.select,
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.tab,
      ]) {
        expect(block(television: true, key: key), isFalse, reason: '$key');
      }
    });

    test('盒子误判平板形态时方向键与确认键放行走焦点', () {
      for (final key in [
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.arrowRight,
        LogicalKeyboardKey.select,
        LogicalKeyboardKey.enter,
      ]) {
        expect(
          block(formFactor: FormFactor.pad, key: key),
          isFalse,
          reason: '$key',
        );
      }
    });

    test('自动形态大屏安卓（盒子误判）同样放行', () {
      expect(
        shouldBlockFocusKey(
          television: false,
          desktop: false,
          formFactor: null,
          key: LogicalKeyboardKey.arrowDown,
          textFieldFocused: false,
          keyboardControls: false,
          logicalSize: const Size(1280, 720),
        ),
        isFalse,
      );
      expect(
        shouldBlockFocusKey(
          television: false,
          desktop: false,
          formFactor: null,
          key: LogicalKeyboardKey.arrowDown,
          textFieldFocused: false,
          keyboardControls: false,
          logicalSize: const Size(400, 800),
        ),
        isTrue,
      );
    });

    test('盒子误判手机形态时无触摸横屏大屏不吞遥控键', () {
      for (final key in [
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.select,
      ]) {
        expect(
          shouldBlockFocusKey(
            television: false,
            desktop: false,
            formFactor: FormFactor.phone,
            key: key,
            textFieldFocused: false,
            keyboardControls: false,
            logicalSize: const Size(640, 360),
            touchscreen: false,
          ),
          isFalse,
          reason: '$key',
        );
      }
      // 真手机（有触摸）横屏仍吞，不套用 TV 逻辑。
      expect(
        shouldBlockFocusKey(
          television: false,
          desktop: false,
          formFactor: FormFactor.phone,
          key: LogicalKeyboardKey.arrowDown,
          textFieldFocused: false,
          keyboardControls: false,
          logicalSize: const Size(800, 360),
          touchscreen: true,
        ),
        isTrue,
      );
    });

    test('touchscreen 缺省为未知（false）：漏传不把盒子当真手机吞键', () {
      // 与 DuanjuApp/AppDevice 同口径，默认不假设有触摸。
      expect(
        shouldBlockFocusKey(
          television: false,
          desktop: false,
          formFactor: FormFactor.phone,
          key: LogicalKeyboardKey.arrowDown,
          textFieldFocused: false,
          keyboardControls: false,
          logicalSize: const Size(800, 360),
        ),
        isFalse,
      );
    });

    test('大屏横屏最短边不足600方向键也不吞（侧栏已显示）', () {
      for (final key in [
        LogicalKeyboardKey.arrowUp,
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.arrowRight,
      ]) {
        expect(
          shouldBlockFocusKey(
            television: false,
            desktop: false,
            formFactor: null,
            key: key,
            textFieldFocused: false,
            keyboardControls: false,
            logicalSize: const Size(960, 540),
            touchscreen: true,
          ),
          isFalse,
          reason: '$key',
        );
      }
    });

    test('手机触摸与 PC 鼠标键盘仍吞焦点键，文本框/播放控件不吞', () {
      expect(block(formFactor: FormFactor.phone), isTrue);
      expect(block(desktop: true, formFactor: FormFactor.window), isTrue);
      expect(block(formFactor: FormFactor.phone, textField: true), isFalse);
      expect(block(formFactor: FormFactor.phone, controls: true), isFalse);
      expect(
        block(formFactor: FormFactor.phone, key: LogicalKeyboardKey.keyA),
        isFalse,
      );
    });
  });

  group('遥控自救键', () {
    test('纯遥控键无条件算遥控，空格不算', () {
      expect(remoteConfirmKey(LogicalKeyboardKey.select), isTrue);
      expect(remoteConfirmKey(LogicalKeyboardKey.gameButtonA), isTrue);
      // 菜单键同为纯遥控键：模拟器装手机包测 TV 时按菜单键
      // 必须切电视形态，不能无效（Jordan 雷电模拟器实测）。
      expect(remoteConfirmKey(LogicalKeyboardKey.contextMenu), isTrue);
      expect(remoteConfirmKey(LogicalKeyboardKey.enter), isFalse);
      expect(remoteConfirmKey(LogicalKeyboardKey.space), isFalse);
      // 纯遥控键不受尺寸/触摸/文本框门槛限制。
      for (final key in [
        LogicalKeyboardKey.select,
        LogicalKeyboardKey.gameButtonA,
        LogicalKeyboardKey.contextMenu,
      ]) {
        expect(
          remoteRescueKey(
            key,
            touchscreen: true,
            logicalSize: const Size(400, 800),
            textFieldFocused: true,
          ),
          isTrue,
          reason: '$key',
        );
      }
    });

    test('回车只在无触摸横屏大屏算遥控 OK，平板键盘不误切', () {
      bool rescue(
        LogicalKeyboardKey key, {
        bool touchscreen = false,
        Size size = const Size(1280, 720),
        bool textField = false,
      }) => remoteRescueKey(
        key,
        touchscreen: touchscreen,
        logicalSize: size,
        textFieldFocused: textField,
      );
      // 部分盒子 OK 发 ENTER/小键盘回车：无触摸横屏必须能自救，
      // 含 720p 密度 2 的 640×360 逻辑尺寸。
      for (final key in [
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.numpadEnter,
      ]) {
        expect(rescue(key), isTrue, reason: '$key');
        expect(rescue(key, size: const Size(640, 360)), isTrue);
        // 平板/手机外接键盘：有触摸屏，不误切。
        expect(rescue(key, touchscreen: true), isFalse);
        // 竖屏不是盒子形态。
        expect(rescue(key, size: const Size(720, 1280)), isFalse);
        // 正在打字按回车是提交，不切形态。
        expect(rescue(key, textField: true), isFalse);
      }
      // 空格型 OK 盒子同回车门槛自救（Jordan 六键口径）。
      expect(rescue(LogicalKeyboardKey.space), isTrue);
      expect(rescue(LogicalKeyboardKey.space, touchscreen: true), isFalse);
    });

    test('方向键只在无触摸横屏大屏算遥控，平板/手机键盘不误切', () {
      bool rescue(bool touchscreen, Size size, {bool textField = false}) =>
          remoteRescueKey(
            LogicalKeyboardKey.arrowDown,
            touchscreen: touchscreen,
            logicalSize: size,
            textFieldFocused: textField,
          );
      expect(rescue(false, const Size(1280, 720)), isTrue);
      expect(rescue(false, const Size(960, 540)), isTrue);
      // 720p 盒子密度 2 逻辑 640×360，旧 900×500 门槛挡掉过。
      expect(rescue(false, const Size(640, 360)), isTrue);
      expect(rescue(true, const Size(1280, 720)), isFalse);
      expect(rescue(false, const Size(720, 1280)), isFalse);
      expect(rescue(false, const Size(1280, 720), textField: true), isFalse);
    });

    test('模拟器横屏方向/回车/空格算遥控，竖屏不切', () {
      // 雷电等模拟器有虚拟触摸屏，无触摸判据永远不成立；
      // 横屏键盘模拟遥控必须能切电视形态，竖屏测手机版不切。
      for (final key in [
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.space,
      ]) {
        expect(
          remoteRescueKey(
            key,
            touchscreen: true,
            logicalSize: const Size(1280, 720),
            emulator: true,
          ),
          isTrue,
          reason: '$key',
        );
        expect(
          remoteRescueKey(
            key,
            touchscreen: true,
            logicalSize: const Size(720, 1280),
            emulator: true,
          ),
          isFalse,
          reason: '$key 竖屏',
        );
        // 打字中不切。
        expect(
          remoteRescueKey(
            key,
            touchscreen: true,
            logicalSize: const Size(1280, 720),
            textFieldFocused: true,
            emulator: true,
          ),
          isFalse,
          reason: '$key 文本框',
        );
      }
    });

    test('touchscreen 未知默认 false，不堵死方向键自救', () {
      // 探不到设备信息时默认有触摸会让盒子方向键永远
      // 切不回电视形态；未知必须按无触摸处理，尺寸门槛兜底。
      expect(const AppDevice().touchscreen, isFalse);
      expect(
        remoteRescueKey(
          LogicalKeyboardKey.arrowDown,
          touchscreen: const AppDevice().touchscreen,
          logicalSize: const Size(1280, 720),
        ),
        isTrue,
      );
    });
  });

  group('TV 栅格列数：窄侧栏后卡宽约 150', () {
    test('侧栏宽占比钳制：960/1067/1280/1920/3840 逻辑宽', () {
      // 糖葫芦实测 120px/1600px=7.5%，密度 1.5 换算
      // 80 逻辑单位；公式逻辑宽 7.5% 钳 72–120dp。
      expect(televisionSideBarWidth(960), 72);
      expect(televisionSideBarWidth(1067), closeTo(80, 0.1));
      expect(televisionSideBarWidth(1280), 96);
      expect(televisionSideBarWidth(1920), 120);
      expect(televisionSideBarWidth(3840), 120);
    });

    test('1920/1280/960 内容宽列数与卡宽', () {
      // 内容宽 = 屏宽 - 侧栏（7.5% 钳制）- 40*2 首页 inset。
      final cases = <(double, int, double)>[
        (1920 - 120 - 80, 10, 156),
        (1280 - 96 - 80, 7, 142),
        (960 - 72 - 80, 5, 147),
      ];
      for (final (width, columns, tile) in cases) {
        final (actual, gap, _) = dramaGridLayoutFor(
          FormFactor.television,
          width,
        );
        expect(actual, columns, reason: 'width=$width');
        expect(
          (width - (actual - 1) * gap) / actual,
          closeTo(tile, 1),
          reason: 'width=$width',
        );
      }
      // 手机/平板公式不动。
      expect(dramaGridLayoutFor(FormFactor.phone, 390).$1, 3);
      expect(dramaGridLayoutFor(FormFactor.pad, 1280).$1, 7);
    });
  });

  testWidgets(
    'TV 三档尺寸：720p/1080p/4K 侧栏宽/列数/无溢出',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      addTearDown(tester.view.reset);
      final store = (await tester.runAsync(
        () => openStore({}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      await tester.runAsync(() => store.setAcceptedTerms(termsVersion));
      await tester.runAsync(() => store.setDisplayMode('television'));
      // (物理宽, 物理高, density, 期望侧栏逻辑宽, 发现列数)
      final cases = <(double, double, double, double, int)>[
        (1280, 720, 1, 96, 5),
        (1920, 1080, 1, 120, 5),
        (3840, 2160, 2, 120, 5),
        (3840, 2160, 1, 120, 9),
        (1600, 900, 1.5, 80, 5),
      ];
      for (final (width, height, dpr, sideWidth, discoverCols) in cases) {
        tester.view.physicalSize = Size(width, height);
        tester.view.devicePixelRatio = dpr;
        await tester.pumpWidget(
          DuanjuApp(
            repository: FakeRepository(),
            store: store,
            television: true,
            touchscreen: false,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(
          tester.takeException(),
          isNull,
          reason: '${width}x$height@$dpr 无溢出',
        );
        expect(
          tester.getSize(find.byKey(const ValueKey('side-bar'))).width,
          sideWidth,
          reason: '${width}x$height@$dpr 侧栏宽',
        );
        final logicalWidth = width / dpr;
        final gridWidth = logicalWidth - sideWidth - 80;
        expect(
          V3HomeState.tvDiscoverColumns(gridWidth),
          discoverCols,
          reason: '${width}x$height@$dpr 发现列数',
        );
        // 六入口都在（308「我的」并入设置）：下键到推荐。
        for (final text in ['发现', '推荐', '追剧', '历史', '下载', '设置']) {
          expect(
            find.descendant(
              of: find.byKey(const ValueKey('side-bar')),
              matching: find.text(text),
            ),
            findsOneWidget,
            reason: '${width}x$height@$dpr $text',
          );
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
      await tester.pump(const Duration(seconds: 3));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    '盒子误判平板：按遥控确认键切回电视形态并持久化，顶栏可达',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      // store 打开/落盘走平台通道（shared_preferences/凭据库），
      // 在 FakeAsync 区 await 通道回复可能永不达而挂死（CI 实证
      // 本项挂满 10 分钟）；放真实区执行。
      final store = (await tester.runAsync(
        () => openStore({}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      await tester.runAsync(() => store.setAcceptedTerms(termsVersion));
      await tester.runAsync(() => store.setDisplayMode('pad'));
      await tester.pumpWidget(
        DuanjuApp(
          repository: FakeRepository(),
          store: store,
          television: false,
          touchscreen: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      // 平板形态是 PC 式左侧栏，不是 TV 顶胶囊。
      expect(find.byKey(const ValueKey('side-bar')), findsOneWidget);
      // TV/平板侧栏收窄（Jordan 反馈太宽）：图标宽不超过 72，
      // 不再占电视逻辑宽度近四分之一。
      expect(
        tester.getSize(find.byKey(const ValueKey('side-bar'))).width,
        lessThanOrEqualTo(72),
      );

      expect(await tester.sendKeyEvent(LogicalKeyboardKey.select), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(store.displayMode, 'television');
      // TV 壳层是窄左侧栏（1280 逻辑宽 7.5%=96，对齐
      // 糖葫芦），不再是顶胶囊。
      expect(find.byKey(const ValueKey('side-bar')), findsOneWidget);
      expect(tester.getSize(find.byKey(const ValueKey('side-bar'))).width, 96);
      expect(find.byKey(const ValueKey('nav-explore')), findsOneWidget);
      // 自救后初始焦点落在侧栏发现钮，不是只有整页
      // FocusScope 的悬空焦点（画面无可见落点）。
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'nav-explore');
      // 右键进顶功能区首钮（站源），下键进分类胶囊，
      // 上键回顶功能区，左键回侧栏发现钮。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await pumpUntil(
        tester,
        () => FocusManager.instance.primaryFocus?.debugLabel == 'top-source',
        stableFrames: 3,
        reason: '侧栏右键进顶功能区站源钮',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => (FocusManager.instance.primaryFocus?.debugLabel ?? '').startsWith(
          'home-category-',
        ),
        stableFrames: 3,
        reason: '顶功能区下键进分类胶囊',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'top-source');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'nav-explore');
      await tester.pump(const Duration(seconds: 3));
      // 切页新挂的封面加载有 200ms 定时器，再泵一轮收尾，
      // 免得 pending timer 把本项判失败。
      await tester.pump(const Duration(seconds: 1));
    },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'TV shell 焦点：切 tab 焦点同步、焦点丢失自救落内容首键不吞',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = (await tester.runAsync(
        () => openStore({}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      await tester.runAsync(() => store.setAcceptedTerms(termsVersion));
      await tester.pumpWidget(
        DuanjuApp(
          repository: FakeRepository(),
          store: store,
          television: true,
          touchscreen: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      String? label() => FocusManager.instance.primaryFocus?.debugLabel;
      expect(label(), 'nav-explore');

      // 焦点在推荐动作钮时点选「历史」切 tab：焦点同步
      // 到历史钮，选中与焦点不脱节。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(label(), 'side-recommend');
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('side-bar')),
          matching: find.text('历史'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(label(), 'nav-history', reason: '切 tab 焦点同步新 tab 钮');

      // 焦点丢失（只剩 scope）按方向键：自救排除侧栏/
      // 顶栏壳层钮落内容区，且首键不吞交段表移格，
      // 不落回侧栏当前 tab。
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final rescued = label() ?? '';
      expect(
        FocusManager.instance.primaryFocus,
        isNot(isA<FocusScopeNode>()),
        reason: '自救落真实节点',
      );
      expect(rescued.startsWith('nav-'), isFalse, reason: '不落侧栏 $rescued');
      expect(rescued.startsWith('side-'), isFalse, reason: '不落侧栏 $rescued');
      expect(rescued.startsWith('top-'), isFalse, reason: '不落顶栏 $rescued');
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'TV 形态启动即左侧栏六项，下键移焦不切页、确认键分发',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = (await tester.runAsync(
        () => openStore({}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      await tester.runAsync(() => store.setAcceptedTerms(termsVersion));
      // 存档模式是 pad 也不能把电视设备降级。
      await tester.runAsync(() => store.setDisplayMode('pad'));
      await tester.pumpWidget(
        DuanjuApp(
          repository: FakeRepository(),
          store: store,
          television: true,
          touchscreen: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      String? label() => FocusManager.instance.primaryFocus?.debugLabel;
      // 窄侧栏六项竖排：发现/推荐/追剧/历史/下载/设置
      // （308「我的」并入设置），
      // 无菜单钮；初始焦点侧栏发现钮（可见落点）。
      // 1920 逻辑宽侧栏钳上限 120。
      expect(find.byKey(const ValueKey('side-bar')), findsOneWidget);
      expect(tester.getSize(find.byKey(const ValueKey('side-bar'))).width, 120);
      // 选中发现红字，未选中推荐非红（无白色大胶囊）。
      final discoverText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const ValueKey('side-bar')),
          matching: find.text('发现'),
        ),
      );
      expect(discoverText.style?.color, const Color(0xFFF50F23));
      final recommendText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const ValueKey('side-bar')),
          matching: find.text('推荐'),
        ),
      );
      expect(recommendText.style?.color, isNot(const Color(0xFFF50F23)));
      for (final key in [
        'nav-explore',
        'side-recommend',
        'nav-follow',
        'nav-history',
        'side-downloads',
        'side-settings',
      ]) {
        expect(find.byKey(ValueKey(key)), findsOneWidget, reason: key);
      }
      for (final text in ['发现', '推荐', '追剧', '历史', '下载', '设置']) {
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('side-bar')),
            matching: find.text(text),
          ),
          findsOneWidget,
          reason: text,
        );
      }
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('side-bar')),
          matching: find.text('我的'),
        ),
        findsNothing,
        reason: '侧栏无我的',
      );
      expect(find.byKey(const ValueKey('nav-mine')), findsNothing);
      expect(find.byIcon(Icons.menu_rounded), findsNothing);
      expect(label(), 'nav-explore');

      // 下键只移焦不切页：发现→推荐→追剧→历史，
      // 页面仍是发现（307 历史追剧独立侧栏）。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(label(), 'side-recommend');
      for (final expected in ['nav-follow', 'nav-history']) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        expect(label(), expected);
      }
      // OK 才切到历史，焦点停在侧栏历史钮；「我的」入口
      // 已并入设置，内容区无扫码推送瓷砖。
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await pumpUntil(
        tester,
        () =>
            find.byType(HistoryPage).evaluate().isNotEmpty &&
            label() == 'nav-history',
        stableFrames: 3,
        reason: 'OK 切历史页且焦点落稳侧栏历史钮',
      );
      expect(label(), 'nav-history');
      expect(find.text('扫码推送'), findsNothing);

      // 右键进顶功能区，横穿到搜索钮，左端回侧栏历史钮。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(label(), 'top-source');
      for (var i = 0; i < 3 && label() != 'top-search'; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
      }
      expect(label(), 'top-search');
      for (var i = 0; i < 3 && label() != 'top-source'; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
      }
      expect(label(), 'top-source');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(label(), 'nav-history');

      // 侧栏上下循环：历史→下载→设置→绕回发现→绕回设置。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(label(), 'side-downloads');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(label(), 'side-settings');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(label(), 'nav-explore');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(label(), 'side-settings');

      // 动作项 OK push、返回落回对应侧栏钮（设置/下载/推荐）。
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await pumpUntil(
        tester,
        () => find.byType(SettingsPage).evaluate().isNotEmpty,
        reason: '侧栏设置 OK push 设置页',
      );
      Navigator.of(tester.element(find.byType(SettingsPage))).pop();
      await pumpUntil(
        tester,
        () => label() == 'side-settings',
        reason: '设置页返回落回侧栏设置钮',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(label(), 'side-downloads');
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await pumpUntil(
        tester,
        () => find.byType(DownloadsPage).evaluate().isNotEmpty,
        reason: '侧栏下载 OK push 下载页',
      );
      Navigator.of(tester.element(find.byType(DownloadsPage))).pop();
      await pumpUntil(
        tester,
        () => label() == 'side-downloads',
        reason: '下载页返回落回侧栏下载钮',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(label(), 'nav-history');
      for (final expected in ['nav-follow', 'side-recommend']) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump();
        expect(label(), expected);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await pumpUntil(
        tester,
        () => find.byType(SwipeFeedPage).evaluate().isNotEmpty,
        reason: '侧栏推荐 OK push 刷一刷',
      );
      Navigator.of(tester.element(find.byType(SwipeFeedPage))).pop();
      await pumpUntil(
        tester,
        () => label() == 'side-recommend',
        reason: '刷一刷返回落回侧栏推荐钮',
      );
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    '盒子 OK 发 ENTER：误判平板时按回车也自救切电视形态',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = (await tester.runAsync(
        () => openStore({}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      await tester.runAsync(() => store.setAcceptedTerms(termsVersion));
      await tester.runAsync(() => store.setDisplayMode('pad'));
      await tester.pumpWidget(
        DuanjuApp(
          repository: FakeRepository(),
          store: store,
          television: false,
          touchscreen: false,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const ValueKey('side-bar')), findsOneWidget);

      expect(await tester.sendKeyEvent(LogicalKeyboardKey.enter), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      expect(store.displayMode, 'television');
      expect(find.byKey(const ValueKey('side-bar')), findsOneWidget);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'nav-explore');
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'TV糖葫芦首页：图标侧栏循环，顶栏分类栅格焦点链',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = (await tester.runAsync(
        () => openStore({}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      await tester.runAsync(() => store.setAcceptedTerms(termsVersion));
      await tester.runAsync(() => store.setDisplayMode('pad'));
      final repository = _GridRepository()
        ..recommended = [
          for (var i = 1; i <= 10; i++)
            Drama(
              id: 'hongguo:r$i',
              source: 'hongguo',
              title: '推荐剧$i',
              cover: 'https://example.com/r$i.jpg',
              episodes: 80,
            ),
        ];
      await tester.pumpWidget(
        DuanjuApp(
          repository: repository,
          store: store,
          television: false,
          touchscreen: true,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      String? label() => FocusManager.instance.primaryFocus?.debugLabel;
      // 默认首页、无展开钮、初始焦点首页钮。
      expect(find.byKey(const ValueKey('side-bar')), findsOneWidget);
      expect(find.byIcon(Icons.menu_rounded), findsNothing);
      expect(label(), 'nav-explore');
      // 六钮上下循环：下到追剧，上回首页，再上绕到设置，下绕回首页。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(label(), 'nav-follow');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(label(), 'nav-explore');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(label(), 'side-settings');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(label(), 'nav-explore');
      // 右键进顶栏：站源→搜索→隐藏/刷一刷；下键到全部分类。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(label(), 'home-source');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(label(), 'home-search');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(label(), isIn(['home-hide', 'home-swipe']));
      // 糖葫芦首页：顶栏下键到分类胶囊，左右原地切换分类，
      // 下键进单栅格第一张图，栅格行列走、首行上回胶囊、
      // 首列左回侧栏。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(label(), startsWith('home-category-'));
      final firstCategory = label();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 800));
      expect(label(), startsWith('home-category-'));
      expect(label(), isNot(firstCategory));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump(const Duration(milliseconds: 800));
      expect(label(), firstCategory);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => label() == 'home-grid-first',
        maxFrames: 60,
        reason: '分类下键进栅格第一张图',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(label(), startsWith('grid-tile-'));
      final secondTile = label();
      // 卡片下键先进追剧钮（六键快速追剧），再下键走同列下一行。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(find.textContaining('追剧'), findsWidgets, reason: '卡片下键进追剧钮');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => (label() ?? '').startsWith('grid-tile-') && label() != secondTile,
        maxFrames: 60,
        reason: '追剧钮下键走同列下一行',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await pumpUntil(
        tester,
        () => label() == secondTile,
        maxFrames: 60,
        reason: '栅格上键原路回',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(label(), 'home-grid-first');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(label(), startsWith('home-category-'));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(label(), 'home-grid-first');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(label(), 'nav-explore', reason: '栅格首列左键回侧栏首页');
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'TV 首页：分类首个左键与栅格首列左键回侧栏，胶囊高64全圆角',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = (await tester.runAsync(
        () => openStore({}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      await tester.runAsync(() => store.setAcceptedTerms(termsVersion));
      final repository = _GridRepository()
        ..recommended = [
          for (var i = 1; i <= 10; i++)
            Drama(
              id: 'hongguo:r$i',
              source: 'hongguo',
              title: '推荐剧$i',
              cover: 'https://example.com/r$i.jpg',
              episodes: 80,
            ),
        ];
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
      String? label() => FocusManager.instance.primaryFocus?.debugLabel;
      expect(label(), 'nav-explore');

      // 分类胶囊 TV 尺寸：高 64、全圆角（301 糖葫芦
      // 胶囊行，局部覆盖不改全局 chip token）。
      final capsules = find.byWidgetPredicate(
        (widget) =>
            widget is DecoratedBox &&
            widget.decoration is BoxDecoration &&
            (widget.decoration as BoxDecoration).borderRadius ==
                BorderRadius.circular(999),
      );
      expect(capsules, findsWidgets);
      expect(tester.getSize(capsules.first).height, 64);

      // 右键进顶功能区、下键进分类；左走到第一个分类，
      // 再左回侧栏发现钮。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(label(), 'top-source');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => (label() ?? '').startsWith('home-category-'),
        reason: '顶功能区下键进分类胶囊',
      );
      for (var i = 0; i < 30; i++) {
        final before = label();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump(const Duration(milliseconds: 300));
        if (label() == 'nav-explore') break;
        if (label() == before) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
          await tester.pump(const Duration(milliseconds: 300));
          break;
        }
      }
      expect(label(), 'nav-explore', reason: '分类首个左键回侧栏发现钮');

      // 再进分类、下键进发现栅格第一张图（301 五列大
      // 海报，1920 逻辑宽卡宽约 328），首列左键回侧栏。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(label(), 'top-source');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => (label() ?? '').startsWith('home-category-'),
        reason: '再次下键进分类胶囊',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => label() == 'home-grid-first',
        maxFrames: 60,
        reason: '分类下键进栅格第一张图',
      );
      final tileBox =
          FocusManager.instance.primaryFocus!.context!.findRenderObject()!
              as RenderBox;
      expect(tileBox.size.width, closeTo(328, 14));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(label(), 'nav-explore', reason: '栅格首列左键回侧栏发现钮');

      // 307 追剧/历史独立侧栏：发现下下到追剧 OK 切页，
      // 右进顶栏、下进内容空态落点，左回侧栏追剧钮；
      // 再下到历史 OK 切历史页（308 无「我的」入口）。
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(label(), 'nav-follow');
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await pumpUntil(
        tester,
        () =>
            find.byType(FollowPage).evaluate().isNotEmpty &&
            label() == 'nav-follow',
        stableFrames: 3,
        reason: 'OK 切追剧页且焦点落稳侧栏追剧钮',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(label(), 'top-source');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await pumpUntil(
        tester,
        () => label() == 'follow-entry',
        reason: '追剧页空态初始落点',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(label(), 'nav-follow', reason: '追剧内容左边缘回侧栏追剧钮');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(label(), 'nav-history');
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await pumpUntil(
        tester,
        () =>
            find.byType(HistoryPage).evaluate().isNotEmpty &&
            label() == 'nav-history',
        stableFrames: 3,
        reason: 'OK 切历史页且焦点落稳侧栏历史钮',
      );
      expect(find.text('扫码推送'), findsNothing);
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets('V3Chip：TV 遥控可聚焦，确认键触发，外部节点不被架空', (tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    addTearDown(
      () => FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic,
    );
    var taps = 0;
    final external = FocusNode(debugLabel: 'chip-external');
    addTearDown(external.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Row(
            children: [
              V3Chip(
                label: '歌曲',
                selected: true,
                television: true,
                autofocus: true,
                onTap: () => taps++,
              ),
              V3Chip(
                label: '歌单',
                selected: false,
                television: true,
                focusNode: external,
                onTap: () => taps += 10,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    // autofocus 胶囊拿到真实焦点（不是 scope 悬空）。
    expect(FocusManager.instance.primaryFocus, isNotNull);
    expect(FocusManager.instance.primaryFocus, isNot(isA<FocusScopeNode>()));
    for (final key in [
      LogicalKeyboardKey.select,
      LogicalKeyboardKey.enter,
      LogicalKeyboardKey.numpadEnter,
      LogicalKeyboardKey.gameButtonA,
    ]) {
      expect(await tester.sendKeyEvent(key), isTrue, reason: '$key');
      await tester.pump();
    }
    expect(taps, 4);
    // 方向键移到外部节点胶囊：焦点落在调用方节点上。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(external.hasPrimaryFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump();
    expect(taps, 14);
    // 点按仍可用（手机/PC 鼠标不回归）。
    await tester.tap(find.text('歌曲'));
    await tester.pump();
    expect(taps, 15);
  }, timeout: const Timeout(Duration(seconds: 90)));

  for (final (name, keyboard) in [('字母键盘', true), ('输入框', false)]) {
    testWidgets('TV 搜索初始焦点落$name', (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = (await tester.runAsync(
        () => openStore({}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      if (!keyboard) {
        await tester.runAsync(() => store.setTelevisionKeyboard(false));
      }
      await tester.pumpWidget(
        AppScope(
          repository: FakeRepository(),
          formFactor: FormFactor.television,
          child: MaterialApp(
            home: SearchPage(
              store: store,
              source: const SourceSite(
                'hongguo',
                '红果',
                '',
                pagedSearch: true,
                searchSuggestions: true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      final focus = FocusManager.instance.primaryFocus;
      expect(focus, isNotNull);
      expect(focus, isNot(isA<FocusScopeNode>()));
      final box = focus!.context!.findRenderObject()! as RenderBox;
      final rect = box.localToGlobal(Offset.zero) & box.size;
      if (keyboard) {
        // 左栏字母键盘首键 A。
        expect(rect.left, lessThan(200));
        expect(find.text('A'), findsOneWidget);
      } else {
        // 整宽输入框。
        expect(rect.width, greaterThan(1000));
        expect(rect.top, lessThan(100));
      }
      await tester.pump(const Duration(seconds: 2));
    }, timeout: const Timeout(Duration(seconds: 90)));
  }

  testWidgets(
    'TV 排行榜：初始焦点在返回键，方向键进胶囊、确认键切榜',
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final repository = _RankingRepository();
      final store = (await tester.runAsync(
        () => openStore({}, null, null, false),
      ))!;
      addTearDown(store.dispose);
      await tester.pumpWidget(
        AppScope(
          repository: repository,
          formFactor: FormFactor.television,
          // 与 app.dart 相同的遥控确认键映射：select/gameButtonA 触发激活。
          child: Shortcuts(
            shortcuts: const {
              SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
              SingleActivator(LogicalKeyboardKey.gameButtonA): ActivateIntent(),
            },
            child: MaterialApp(home: RankingsPage(store: store)),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(find.text('全部热播第1名'), findsOneWidget);
      expect(FocusManager.instance.primaryFocus, isNotNull);

      // 方向键能离开初始落点移动焦点。
      final initial = FocusManager.instance.primaryFocus;
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, isNot(same(initial)));
      // 焦点落到新剧胶囊后，遥控确认键切榜（不用鼠标点）。
      // Focus 的 State 是私有的（没有公开 FocusState 类型）；
      // 胶囊文字最近的 Focus 祖先是 InkWell 内部的可聚焦节点
      // （FocusRing 的 canRequestFocus=false 在更外层），
      // Focus.of 取到的正是它。
      final chipFocus = Focus.of(tester.element(find.text('新剧').first));
      chipFocus.requestFocus();
      await tester.pump();
      expect(chipFocus.hasPrimaryFocus, isTrue);
      expect(await tester.sendKeyEvent(LogicalKeyboardKey.select), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(find.text('全部新剧第1名'), findsOneWidget);
    },
    // testWidgets 默认超时 10 分钟且 --timeout 压不住，显式封顶 90 秒防挂死拖整步。
    timeout: const Timeout(Duration(seconds: 90)),
  );
}

class _RankingRepository extends FakeRepository {
  _RankingRepository() {
    boardList = [
      const RankingBoard(
        id: 'hongguo-rank:all:热播',
        source: 'hongguo',
        name: '热播',
        group: 'all',
        groupName: '全部',
      ),
      const RankingBoard(
        id: 'hongguo-rank:all:新剧',
        source: 'hongguo',
        name: '新剧',
        group: 'all',
        groupName: '全部',
      ),
    ];
  }

  @override
  Future<RankingPage> rankings(
    RankingBoard board, {
    int page = 1,
    bool force = false,
  }) async => RankingPage(
    items: [
      RankingItem(
        1,
        Drama(
          id: 'hongguo:${board.id}-1',
          source: 'hongguo',
          title: '${board.groupName}${board.name}第1名',
          category: '真人剧',
          episodes: 80,
        ),
      ),
    ],
    page: page,
    hasMore: false,
  );
}

/// 分类页网格给足条目，验方向键行列落点。
class _GridRepository extends FakeRepository {
  @override
  CatalogPage pageFor(String source, String category, String query, int page) =>
      CatalogPage([
        for (var i = 0; i < 24; i++)
          drama('grid-$i', source: source, title: '网格剧$i'),
      ], page: page);
}
