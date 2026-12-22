import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'app_language.dart';
import 'core_bridge.dart';

class AppDevice {
  const AppDevice({
    this.television = false,
    // 默认 false = 未知/未探到，不能默认 true：探不到时默认
    // 有触摸会堵死盒子遥控自救的方向键判据（无触摸大屏
    // 横屏），误判平板后方向键永远切不回电视形态。真手机/
    // 平板由 detect() 探到 FINGER 后明确报 true；未知时
    // 方向键自救还有大屏横屏尺寸门槛兜底，不误切手机。
    this.touchscreen = false,
    this.emulator = false,
    this.version = '',
    this.usesCompatibleRendering = false,
    this.totalMemoryBytes = 0,
    this.lowMemoryDevice = false,
    this.signatureSha256 = '',
  });
  final bool television;

  /// 设备声明有触摸屏。盒子误判成平板时，遥控自救靠它区分
  /// 「无触摸的大屏横屏 = 盒子」与平板外接键盘。
  final bool touchscreen;

  /// 安卓模拟器（雷电/Nox/MuMu/官方 AVD 等）：有虚拟触摸屏，
  /// 遥控自救靠它放行横屏键盘模拟遥控（方向/回车/空格），
  /// 否则模拟器装手机包测 TV 永远切不进电视形态。
  final bool emulator;
  final String version;
  final bool usesCompatibleRendering;

  /// 设备总内存字节（0=未知）：图片缓存分档依据。
  final int totalMemoryBytes;

  /// 系统声明低内存设备（Android isLowRamDevice）。
  final bool lowMemoryDevice;

  /// 安卓包签名证书 SHA-256 指纹（小写 hex）；非安卓/调试包/读不到为空。
  final String signatureSha256;
  static const channel = MethodChannel('duanju/device');
  static var _televisionMode = false;

  /// 当前是否电视形态（壳层按形态判定后同步进来）：
  /// 权限申请等按形态分流的地方读它，TV 不弹系统权限框。
  static bool get televisionMode => _televisionMode;
  static var _lowMemory = false;

  /// 低内存判定（≤3GB 或系统 lowRam）：播放预算/双播放器分档用，
  /// 不只认电视形态，误判手机形态的盒子也覆盖。
  static bool get lowMemory => _lowMemory;
  static void setLowMemory(bool value) => _lowMemory = value;
  static var _phoneMode = false;
  static var _orientation = PlayerOrientation.auto;
  static PlayerOrientation? _heldOrientation;

  static Future<AppDevice> detect({
    AppDevice fallback = const AppDevice(),
  }) async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      // iOS 设备必有触摸屏，明确报 true，不让未知默认值
      // 把 iPad 外接键盘方向键误判成遥控自救；桌面端
      // 自救已被 desktopPlatform 门控，报 false 无碍。
      final touchscreen = defaultTargetPlatform == TargetPlatform.iOS;
      var memory = fallback.totalMemoryBytes;
      // 内存探测与版本读取互不依赖并行发（308 流畅度），
      // 不串行叠两次通道往返在启动路径上；任一失败各自
      // 兜底，口径不变。
      final memoryFuture = () async {
        try {
          final value = await channel
              .invokeMethod<int>('deviceMemory')
              .timeout(const Duration(seconds: 2));
          if (value != null && value > 0) memory = value;
        } catch (_) {}
      }();
      try {
        final info = await PackageInfo.fromPlatform();
        await memoryFuture;
        return AppDevice(
          version: info.version,
          touchscreen: touchscreen,
          totalMemoryBytes: memory,
        );
      } catch (_) {
        await memoryFuture;
        return AppDevice(
          version: fallback.version,
          touchscreen: touchscreen,
          usesCompatibleRendering: fallback.usesCompatibleRendering,
          totalMemoryBytes: memory,
          lowMemoryDevice: fallback.lowMemoryDevice,
        );
      }
    }
    try {
      final data = await channel
          .invokeMapMethod<String, dynamic>('deviceInfo')
          .timeout(const Duration(seconds: 2));
      final television = data?['television'];
      if (television is! bool) return fallback;
      final version = data?['version'];
      final compatible = data?['compatibleRendering'];
      final touchscreen = data?['touchscreen'];
      final emulator = data?['emulator'];
      final totalMemory = data?['totalMemory'];
      final lowMemory = data?['lowMemoryDevice'];
      final signature = data?['signatureSha256'];
      return AppDevice(
        television: television,
        touchscreen: touchscreen is bool ? touchscreen : fallback.touchscreen,
        emulator: emulator is bool ? emulator : fallback.emulator,
        version: version is String && version.isNotEmpty
            ? version
            : fallback.version,
        usesCompatibleRendering: compatible is bool
            ? compatible
            : fallback.usesCompatibleRendering,
        totalMemoryBytes: totalMemory is num && totalMemory > 0
            ? totalMemory.toInt()
            : fallback.totalMemoryBytes,
        lowMemoryDevice: lowMemory is bool
            ? lowMemory
            : fallback.lowMemoryDevice,
        signatureSha256: signature is String
            ? signature
            : fallback.signatureSha256,
      );
    } on PlatformException {
      return fallback;
    } on MissingPluginException {
      return fallback;
    } on TimeoutException {
      return fallback;
    }
  }

  static Future<bool> compatibleRendering() async {
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await channel.invokeMethod<bool>('compatibleRendering') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> setCompatibleRendering(bool enabled) async {
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      await channel.invokeMethod('setCompatibleRendering', {
        'enabled': enabled,
      });
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> setTelevisionMode(bool enabled) async {
    _televisionMode = enabled;
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      return setPlayerOrientation(PlayerOrientation.auto);
    }
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await SystemChrome.setEnabledSystemUIMode(
        enabled ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      );
    } catch (_) {}
    try {
      await channel.invokeMethod<void>('setTelevisionMode', {
        'enabled': enabled,
      });
    } catch (_) {}
  }

  static Future<void> setPhoneMode(bool enabled) {
    _phoneMode = enabled;
    return releaseOrientation();
  }

  static Future<void> releaseOrientation() => setPlayerOrientation(
    _phoneMode ? PlayerOrientation.lockedPortrait : PlayerOrientation.auto,
  );

  static Future<void> setPlayerOrientation(PlayerOrientation orientation) {
    _orientation = orientation;
    _heldOrientation = null;
    return defaultTargetPlatform == TargetPlatform.android
        ? _sendOrientation(orientation.name)
        : _preferOrientation(orientation);
  }

  static Future<void> holdOrientation({required bool landscape}) {
    _heldOrientation ??= _orientation;
    return defaultTargetPlatform == TargetPlatform.android
        ? _sendOrientation('hold')
        : _preferOrientation(
            landscape
                ? PlayerOrientation.lockedLandscape
                : PlayerOrientation.lockedPortrait,
          );
  }

  static Future<void> releaseHeldOrientation() async {
    final held = _heldOrientation;
    if (held == null) return;
    _heldOrientation = null;
    return defaultTargetPlatform == TargetPlatform.android
        ? _sendOrientation('release')
        : _preferOrientation(held);
  }

  static Future<void> _sendOrientation(String mode) async {
    try {
      await channel.invokeMethod<void>('setPlayerOrientation', {'mode': mode});
    } catch (_) {}
  }

  static Future<void> _preferOrientation(PlayerOrientation orientation) async {
    try {
      await SystemChrome.setPreferredOrientations(switch (_televisionMode
          ? PlayerOrientation.landscape
          : orientation) {
        PlayerOrientation.landscape ||
        PlayerOrientation.lockedLandscape => const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ],
        PlayerOrientation.portrait || PlayerOrientation.lockedPortrait =>
          const [DeviceOrientation.portraitUp],
        PlayerOrientation.auto => const [],
      });
    } catch (_) {}
  }

  static Future<double?> brightness() async {
    try {
      return await channel.invokeMethod<double>('getBrightness');
    } catch (_) {
      return null;
    }
  }

  static Future<void> setBrightness(double value) async {
    try {
      await channel.invokeMethod<void>('setBrightness', {'brightness': value});
    } catch (_) {}
  }

  static Future<void> resetBrightness() async {
    try {
      await channel.invokeMethod<void>('resetBrightness');
    } catch (_) {}
  }

  static Future<double?> volume() async {
    try {
      return await channel.invokeMethod<double>('volume');
    } catch (_) {
      return null;
    }
  }

  static Future<void> setVolume(double value) async {
    try {
      await channel.invokeMethod<void>('setVolume', {'volume': value});
    } catch (_) {}
  }

  static Future<String?> createDocument(String name, String mimeType) async {
    try {
      return await channel.invokeMethod<String>('createDocument', {
        'name': name,
        'mimeType': mimeType,
      });
    } on PlatformException catch (error) {
      throw AppFailure(error.message ?? tr('无法创建文件'));
    }
  }

  static Future<bool> requestVideoExport() async {
    try {
      return await channel.invokeMethod<bool>('requestVideoExport') ?? false;
    } on PlatformException catch (error) {
      throw AppFailure(error.message ?? tr('无法申请存储权限'));
    }
  }

  static Future<void> exportVideo(
    String source,
    String folder,
    String name,
  ) async {
    try {
      await channel.invokeMethod<void>('exportVideo', {
        'source': source,
        'folder': folder,
        'name': name,
      });
    } on PlatformException catch (error) {
      throw AppFailure(error.message ?? tr('导出失败'));
    }
  }

  static Future<void> deleteDocument(String uri) async {
    try {
      await channel.invokeMethod<bool>('deleteDocument', {'uri': uri});
    } catch (_) {}
  }

  static Future<({int level, bool charging})?> battery() async {
    try {
      final data = await channel.invokeMapMethod<String, dynamic>('battery');
      final level = data?['level'];
      if (level is! int) return null;
      return (level: level, charging: data?['charging'] == true);
    } catch (_) {
      return null;
    }
  }
}

enum PlayerOrientation {
  landscape,
  lockedLandscape,
  portrait,
  lockedPortrait,
  auto,
}
