import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/ui/app.dart';
import 'package:duanju_app/ui/downloads/downloads_page.dart';
import 'package:duanju_app/ui/follow/follow_page.dart';
import 'package:duanju_app/ui/history/history_page.dart';
import 'package:duanju_app/ui/mine/mine_page.dart';
import 'package:duanju_app/ui/search/search_page.dart';
import 'package:duanju_app/ui/settings/settings_page.dart';
import 'package:duanju_app/ui/swipe/swipe_feed_page.dart';
import 'package:duanju_app/ui/terms_page.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

/// PC A 方案批1壳层：window 默认 TV 窄侧栏六入口+顶功能区，
/// 鼠标点击/hover 与键盘（方向段表/Ctrl+K/F/1~6/Esc）双模；
/// 315：侧栏恒窄栏图标+汉字无展开钮，固定宽 64 不随窗放大。
/// 旧形态保险开关回原宽侧栏。真实 DuanjuApp 页面验证。
String? _label() => FocusManager.instance.primaryFocus?.debugLabel;

Finder _sideText(String text) => find.descendant(
  of: find.byKey(const ValueKey('side-bar')),
  matching: find.text(text),
);

double _sideWidth(WidgetTester tester) =>
    tester.getSize(find.byKey(const ValueKey('side-bar'))).width;

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  // EscapePopGate 按真实时间防连退，测试动作太快会误挡
  // 下一次 Esc；真人按键间隔远大于 350ms，这里等够。
  if (key == LogicalKeyboardKey.escape) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 380)),
    );
  }
  await tester.sendKeyEvent(key);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

Future<void> _ctrl(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
}

/// tap 后先泵一帧让路由/动画起步，再泵时长走完转场；
/// 单次大 pump 只出一帧，隐式动画与路由都停在起点。
Future<void> _tapSettle(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 800));
}

Future<LocalStore> _pumpPc(
  WidgetTester tester, {
  bool legacy = false,
  Size size = const Size(1600, 900),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final store = await openStore({'remoteReceiverEnabled': false});
  await store.setAcceptedTerms(termsVersion);
  // 显式 window 形态（PC 显示模式口径）；auto 大屏当前被
  // app 层误判常显焦点环，属核心层待修，不在本批壳层。
  await store.setDisplayMode('window');
  if (legacy) await store.setPcLegacyLayout(true);
  await tester.pumpWidget(
    DuanjuApp(repository: FakeRepository(), store: store),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
  return store;
}

void main() {
  testWidgets(
    'PC 六入口鼠标点击切页/打开，动作页 Ctrl+数字替换/同项关闭不叠栈，Esc 退页还焦',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      await _pumpPc(tester);
      // PC 窄侧栏：固定 64 不随窗放大（315，真 TV 仍 120），
      // 六入口齐（308「我的」已并入设置，侧栏无「我的」）。
      expect(_sideWidth(tester), 64);
      for (final text in ['发现', '推荐', '追剧', '历史', '下载', '设置']) {
        expect(_sideText(text), findsOneWidget, reason: text);
      }
      expect(_sideText('我的'), findsNothing);
      expect(find.byKey(const ValueKey('nav-mine')), findsNothing);
      expect(find.byKey(const ValueKey('nav-follow')), findsOneWidget);
      expect(find.byKey(const ValueKey('nav-history')), findsOneWidget);
      expect(find.text('推荐剧一'), findsWidgets);

      // 历史 <-> 发现点击切 tab（「我的」页 PC 不再达）。
      await tester.tap(find.byKey(const ValueKey('nav-history')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(HistoryPage), findsOneWidget);
      expect(find.byType(MinePage), findsNothing);
      expect(find.text('推荐剧一'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('nav-explore')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('推荐剧一'), findsWidgets);

      // 推荐 push 打开，Esc 关闭且焦点还回推荐钮。
      await _tapSettle(tester, find.byKey(const ValueKey('side-recommend')));
      expect(find.byType(SwipeFeedPage), findsOneWidget);
      await _key(tester, LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byType(SwipeFeedPage), findsNothing);
      expect(_label(), 'side-recommend');

      // 下载页根路由全屏（自带侧栏）；Ctrl+6 替换成设置
      // 不叠栈，Ctrl+6 再按同项关闭回发现。
      await _tapSettle(tester, find.byKey(const ValueKey('side-downloads')));
      expect(find.byType(DownloadsPage), findsOneWidget);
      await _ctrl(tester, LogicalKeyboardKey.digit6);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(find.byType(DownloadsPage), findsNothing);
      await _ctrl(tester, LogicalKeyboardKey.digit6);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(find.byType(SettingsPage), findsNothing);
      expect(find.text('推荐剧一'), findsWidgets);

      // 设置 Esc 退页还焦；根页 Esc 不退出不乱跳。
      await _tapSettle(tester, find.byKey(const ValueKey('side-settings')));
      expect(find.byType(SettingsPage), findsOneWidget);
      await _key(tester, LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byType(SettingsPage), findsNothing);
      expect(_label(), 'side-settings');
      await _key(tester, LogicalKeyboardKey.escape);
      expect(find.text('推荐剧一'), findsWidgets);
      await tester.pump(const Duration(seconds: 3));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'PC 方向键走侧栏/顶栏段表，焦点白边键盘显鼠标隐，hover 高亮接线',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      await _pumpPc(tester);
      // 先点发现钮落侧栏焦点（内容页可能 autofocus 抢焦，
      // 壳层段表从侧栏钮起走）：下到推荐、上回发现。
      await tester.tap(find.byKey(const ValueKey('nav-history')));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(const ValueKey('nav-explore')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(_label(), 'nav-explore');
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(_label(), 'side-recommend');
      // 回车激活侧栏动作项，Esc 退回且焦点还回推荐钮。
      await _key(tester, LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(find.byType(SwipeFeedPage), findsOneWidget);
      await _key(tester, LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byType(SwipeFeedPage), findsNothing);
      expect(_label(), 'side-recommend');
      await _key(tester, LogicalKeyboardKey.arrowUp);
      expect(_label(), 'nav-explore');
      // 右进顶功能区首钮（站源），左原路回侧栏发现。
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'top-source');
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      expect(_label(), 'nav-explore');
      // 键盘操作焦点环 traditional 显边。
      expect(
        FocusManager.instance.highlightMode,
        FocusHighlightMode.traditional,
      );

      // 鼠标点击切历史：环切 touch 隐藏。
      await tester.tap(find.byKey(const ValueKey('nav-history')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(HistoryPage), findsOneWidget);
      expect(FocusManager.instance.highlightMode, FocusHighlightMode.touch);

      // hover 下载入口：InkWell hover 高亮已接线且不切页。
      final downloads = find.byKey(const ValueKey('side-downloads'));
      expect(tester.widget<InkWell>(downloads).hoverColor, isNotNull);
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: tester.getCenter(downloads));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(HistoryPage), findsOneWidget);
      await gesture.removePointer();
      await tester.pump(const Duration(seconds: 3));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    '315 PC 无展开钮/Ctrl+B 无效，侧栏恒窄栏图标+汉字，缩放保焦',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      await _pumpPc(tester);
      // 1600 窗侧栏固定 64（旧 120），无汉堡展开钮，六入口
      // 图标+汉字都在。
      expect(_sideWidth(tester), 64);
      expect(find.byKey(const ValueKey('side-toggle')), findsNothing);
      for (final text in ['发现', '推荐', '追剧', '历史', '下载', '设置']) {
        expect(_sideText(text), findsOneWidget, reason: text);
      }
      await tester.tap(find.byKey(const ValueKey('nav-history')));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(const ValueKey('nav-explore')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(_label(), 'nav-explore');
      // 内容左距收窄：分类胶囊左缘 = 侧栏 64 + inset 16 起。
      final chip = find.text('推荐').last;
      expect(tester.getTopLeft(chip).dx, lessThan(64 + 16 + 40));

      // Ctrl+B 已去掉：不展开、不移焦、宽度不变。
      await _ctrl(tester, LogicalKeyboardKey.keyB);
      expect(_sideWidth(tester), 64);
      expect(_label(), 'nav-explore');

      // 缩到 1000 侧栏仍固定 64、焦点保留；拉回 1600 不变宽。
      tester.view.physicalSize = const Size(1000, 800);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(_sideWidth(tester), 64);
      expect(find.byKey(const ValueKey('side-toggle')), findsNothing);
      expect(_label(), 'nav-explore');
      tester.view.physicalSize = const Size(1600, 900);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(_sideWidth(tester), 64);
      expect(_label(), 'nav-explore');

      // 缩到最小窗 720×480（315）：侧栏 64、六入口汉字在、
      // 无溢出异常，内容重排不挤压。
      tester.view.physicalSize = const Size(720, 480);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(_sideWidth(tester), 64);
      expect(tester.takeException(), isNull);
      for (final text in ['发现', '推荐', '追剧', '历史', '下载', '设置']) {
        expect(_sideText(text), findsOneWidget, reason: text);
      }
      tester.view.physicalSize = const Size(1600, 900);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(_sideWidth(tester), 64);

      // 下键逐格六入口循环：六下回发现，无第七个展开钮。
      for (var i = 0; i < 6; i++) {
        await _key(tester, LogicalKeyboardKey.arrowDown);
      }
      expect(_label(), 'nav-explore');
      await tester.pump(const Duration(seconds: 3));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'PC Ctrl+1~6 六入口、Ctrl+K/F 搜索，Esc 逐层退回',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      await _pumpPc(tester);
      await _ctrl(tester, LogicalKeyboardKey.digit3);
      expect(find.byType(FollowPage), findsOneWidget);
      await _ctrl(tester, LogicalKeyboardKey.digit4);
      expect(find.byType(HistoryPage), findsOneWidget);
      await _ctrl(tester, LogicalKeyboardKey.digit5);
      expect(find.byType(DownloadsPage), findsOneWidget);
      await _key(tester, LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byType(DownloadsPage), findsNothing);
      await _ctrl(tester, LogicalKeyboardKey.digit1);
      expect(find.text('推荐剧一'), findsWidgets);
      expect(_label(), 'nav-explore');

      await _ctrl(tester, LogicalKeyboardKey.digit6);
      expect(find.byType(SettingsPage), findsOneWidget);
      await _key(tester, LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byType(SettingsPage), findsNothing);
      expect(_label(), 'side-settings');

      await _ctrl(tester, LogicalKeyboardKey.digit2);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(SwipeFeedPage), findsOneWidget);
      await _key(tester, LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byType(SwipeFeedPage), findsNothing);
      expect(_label(), 'side-recommend');

      // Ctrl+K / Ctrl+F 搜索；输入框聚焦时第一下 Esc 让给
      // 输入框、第二下退页（与旧形态同口径）。
      for (final key in [LogicalKeyboardKey.keyK, LogicalKeyboardKey.keyF]) {
        await _ctrl(tester, key);
        expect(find.byType(SearchPage), findsOneWidget);
        await _key(tester, LogicalKeyboardKey.escape);
        await _key(tester, LogicalKeyboardKey.escape);
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.byType(SearchPage), findsNothing);
      }
      await tester.pump(const Duration(seconds: 3));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'PC 旧形态保险开关：开启回原宽侧栏四 tab，关闭重启恢复 TV 六入口',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      final store = await _pumpPc(tester, legacy: true);
      // 原 _wide：展开 208、首页/追剧/我的 tab、无推荐/下载入口。
      expect(_sideWidth(tester), 208);
      for (final text in ['首页', '追剧', '我的']) {
        expect(_sideText(text), findsOneWidget, reason: text);
      }
      expect(find.byKey(const ValueKey('side-recommend')), findsNothing);
      expect(find.byKey(const ValueKey('side-downloads')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('nav-follow')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(FollowPage), findsOneWidget);

      // 开关文案明示重启生效：关掉后重泵应用恢复六入口窄栏（无我的）。
      await tester.runAsync(() => store.setPcLegacyLayout(false));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        DuanjuApp(repository: FakeRepository(), store: store),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(_sideWidth(tester), 64);
      for (final text in ['发现', '推荐', '追剧', '历史', '下载', '设置']) {
        expect(_sideText(text), findsOneWidget, reason: text);
      }
      expect(_sideText('我的'), findsNothing);
      expect(find.byKey(const ValueKey('nav-follow')), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  testWidgets(
    'PC 照 TV 顶栏眼睛钮：模糊封面三项有钮可切，关开关钮消失',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      final store = await _pumpPc(tester);
      // 默认开按钮+开屏仅限制级：发现页顶栏有眼睛钮，
      // 初始为模糊态（显示封面），点一下恢复、再点模糊。
      expect(find.byTooltip('显示封面'), findsOneWidget);
      expect(find.byIcon(Icons.visibility_off_rounded), findsWidgets);
      await tester.tap(find.byTooltip('显示封面'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byTooltip('模糊封面'), findsOneWidget);
      await tester.tap(find.byTooltip('模糊封面'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byTooltip('显示封面'), findsOneWidget);
      // 键盘段表可达：侧栏右键进顶栏站源，再右键落眼睛钮，
      // 回车激活同样切换。
      await tester.tap(find.byKey(const ValueKey('nav-history')));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(const ValueKey('nav-explore')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(_label(), 'nav-explore');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'top-source');
      await _key(tester, LogicalKeyboardKey.arrowRight);
      expect(_label(), 'top-blur');
      await _key(tester, LogicalKeyboardKey.enter);
      expect(find.byTooltip('模糊封面'), findsOneWidget);
      // 设置里关掉按钮开关：顶栏钮消失，不留死钮。
      await tester.runAsync(() => store.setBlurCoversButton(false));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byTooltip('显示封面'), findsNothing);
      expect(find.byTooltip('模糊封面'), findsNothing);
      await tester.pump(const Duration(seconds: 3));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
