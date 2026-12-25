import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../background_playback.dart';
import '../core_bridge.dart';

enum FormFactor { phone, pad, window, television }

const televisionInset = 58.0;

/// PC 照 TV 版式的内容边距（315）：无 overscan，侧栏旁
/// 不留 TV 的 40 大空档，内容更靠左（315 定 16）；
/// 真 TV 不用此值。
const pcContentInset = 16.0;

/// 形态判定（手机触摸 / PC 鼠标键盘 / TV 遥控是三套环境，不能串）：
/// 电视包或设备本身是电视时固定电视形态，存档/同步来的
/// pad/window/phone 显示模式不得把盒子降级成 PC 形态——降级后
/// 方向键会被当键盘焦点键吞掉，遥控完全触发不了（真机反馈）。
/// 返回 null 表示自动（按窗口尺寸分 phone/pad/window）。
FormFactor? resolveFormFactor({
  required bool televisionFlavor,
  required bool deviceTelevision,
  required String? displayMode,
  required bool desktop,
}) {
  if (televisionFlavor || deviceTelevision) return FormFactor.television;
  return switch (displayMode) {
    'television' => FormFactor.television,
    'phone' => FormFactor.phone,
    'pad' => FormFactor.pad,
    'window' => desktop ? FormFactor.window : FormFactor.pad,
    _ => null,
  };
}

bool get desktopPlatform => switch (defaultTargetPlatform) {
  TargetPlatform.windows ||
  TargetPlatform.macOS ||
  TargetPlatform.linux => true,
  _ => false,
};

enum _Breakpoint {
  formFactor,
  roomy,
  wideSearch,
  playerRoomy,
  sidebarRoomy,
  ultraWide,
}

FormFactor _autoFormFactor(Size size) {
  if (desktopPlatform) {
    return size.width >= 600 ? FormFactor.window : FormFactor.phone;
  }
  return size.shortestSide >= 600 ? FormFactor.pad : FormFactor.phone;
}

class WindowBreakpoints extends StatelessWidget {
  const WindowBreakpoints({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return _WindowBreakpointsModel(
      formFactor: _autoFormFactor(size),
      roomy: size.width >= 840,
      wideSearch: size.width >= 900,
      playerRoomy: size.width - 32 >= 840,
      // 侧栏展开另需高度够（横屏矮屏收窄）；V3 窗口超宽才展开带字侧栏。
      sidebarRoomy: size.width >= 840 && size.height >= 540,
      ultraWide: size.width >= 1560,
      child: child,
    );
  }
}

class _WindowBreakpointsModel extends InheritedModel<_Breakpoint> {
  const _WindowBreakpointsModel({
    required this.formFactor,
    required this.roomy,
    required this.wideSearch,
    required this.playerRoomy,
    required this.sidebarRoomy,
    required this.ultraWide,
    required super.child,
  });

  final FormFactor formFactor;
  final bool roomy;
  final bool wideSearch;
  final bool playerRoomy;
  final bool sidebarRoomy;
  final bool ultraWide;

  static _WindowBreakpointsModel? maybeOf(
    BuildContext context,
    _Breakpoint aspect,
  ) => InheritedModel.inheritFrom<_WindowBreakpointsModel>(
    context,
    aspect: aspect,
  );

  @override
  bool updateShouldNotify(_WindowBreakpointsModel oldWidget) =>
      formFactor != oldWidget.formFactor ||
      roomy != oldWidget.roomy ||
      wideSearch != oldWidget.wideSearch ||
      playerRoomy != oldWidget.playerRoomy ||
      sidebarRoomy != oldWidget.sidebarRoomy ||
      ultraWide != oldWidget.ultraWide;

  @override
  bool updateShouldNotifyDependent(
    _WindowBreakpointsModel oldWidget,
    Set<_Breakpoint> dependencies,
  ) {
    for (final aspect in dependencies) {
      final changed = switch (aspect) {
        _Breakpoint.formFactor => formFactor != oldWidget.formFactor,
        _Breakpoint.roomy => roomy != oldWidget.roomy,
        _Breakpoint.wideSearch => wideSearch != oldWidget.wideSearch,
        _Breakpoint.playerRoomy => playerRoomy != oldWidget.playerRoomy,
        _Breakpoint.sidebarRoomy => sidebarRoomy != oldWidget.sidebarRoomy,
        _Breakpoint.ultraWide => ultraWide != oldWidget.ultraWide,
      };
      if (changed) return true;
    }
    return false;
  }
}

class AppScope extends InheritedWidget {
  const AppScope({
    super.key,
    required this.repository,
    this.backgroundPlayback,
    this.formFactor,
    this.pcTvLayout = false,
    this.deviceTelevision = false,
    this.systemColorAvailable = false,
    this.version = '',
    required super.child,
  });
  final AppRepository repository;
  final BackgroundPlaybackController? backgroundPlayback;
  final FormFactor? formFactor;

  /// PC 全套照 TV 版式（A 方案）：window 形态复用 TV 版式分支，
  /// 输入层仍按 PC 双模（鼠标+键盘），遥控专属逻辑只看 television。
  final bool pcTvLayout;

  /// 设备本身是电视（原生判定），与用户手动选的显示模式区分：
  /// 设置页据此锁定界面模式，避免误切后遥控失效又切不回来。
  final bool deviceTelevision;
  final bool systemColorAvailable;
  final String version;

  bool get television => formFactor == FormFactor.television;

  /// 版式走 TV 同族（真 TV 或 PC A 方案）：页面版式分支用这个，
  /// 遥控专属（内置键盘/扫码/六键自救/overscan）仍只看 television。
  bool get tvLayout => television || pcTvLayout;

  static bool tvLayoutOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppScope>()?.tvLayout ??
      false;

  static bool pcTvLayoutOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppScope>()?.pcTvLayout ??
      false;

  static AppScope of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppScope>()!;

  /// 焦点环等通用控件在无 AppScope 的子树（如独立日记页）里
  /// 也要能渲染：拿不到作用域按非电视处理，不崩。
  static bool televisionOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppScope>()?.television ??
      false;

  static FormFactor formFactorOf(BuildContext context) {
    if (context.dependOnInheritedWidgetOfExactType<AppScope>()?.formFactor
        case final form?) {
      return form;
    }
    if (_WindowBreakpointsModel.maybeOf(context, _Breakpoint.formFactor)
        case final model?) {
      return model.formFactor;
    }
    return _autoFormFactor(MediaQuery.sizeOf(context));
  }

  static bool roomyOf(BuildContext context) =>
      _WindowBreakpointsModel.maybeOf(context, _Breakpoint.roomy)?.roomy ??
      MediaQuery.sizeOf(context).width >= 840;

  static bool wideSearchOf(BuildContext context) =>
      _WindowBreakpointsModel.maybeOf(
        context,
        _Breakpoint.wideSearch,
      )?.wideSearch ??
      MediaQuery.sizeOf(context).width >= 900;

  static bool sidebarRoomyOf(BuildContext context) =>
      _WindowBreakpointsModel.maybeOf(
        context,
        _Breakpoint.sidebarRoomy,
      )?.sidebarRoomy ??
      (MediaQuery.sizeOf(context).width >= 840 &&
          MediaQuery.sizeOf(context).height >= 540);

  static bool ultraWideOf(BuildContext context) =>
      _WindowBreakpointsModel.maybeOf(
        context,
        _Breakpoint.ultraWide,
      )?.ultraWide ??
      MediaQuery.sizeOf(context).width >= 1560;

  static bool playerRoomyOf(BuildContext context) =>
      _WindowBreakpointsModel.maybeOf(
        context,
        _Breakpoint.playerRoomy,
      )?.playerRoomy ??
      MediaQuery.sizeOf(context).width - 32 >= 840;

  @override
  bool updateShouldNotify(AppScope oldWidget) =>
      repository != oldWidget.repository ||
      backgroundPlayback != oldWidget.backgroundPlayback ||
      formFactor != oldWidget.formFactor ||
      pcTvLayout != oldWidget.pcTvLayout ||
      deviceTelevision != oldWidget.deviceTelevision ||
      systemColorAvailable != oldWidget.systemColorAvailable ||
      version != oldWidget.version;
}
