import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'app_device.dart';
import 'app_flavor.dart';
import 'app_language.dart';
import 'boss_key.dart';
import 'crash_reporter.dart';
import 'core_bridge.dart';
import 'diary_service.dart';
import 'desktop_window_visibility.dart';
import 'image_cache_budget.dart';
import 'local_files.dart';
import 'local_resources.dart';
import 'local_store.dart';
import 'mini_edge_snap.dart';
import 'picture_in_picture.dart';
import 'playback_session.dart';
import 'portable_data.dart';
import 'remote_switch.dart';
import 'signature_guard.dart';
import 'source_modules.dart';
import 'sync/sync_service.dart';
import 'ui/app.dart';
import 'ui/modules/module_restore.dart';
import 'ui/player/playback_handle.dart';
import 'ui/theme/app_theme.dart';
import 'window_frame.dart';
import 'window_on_top.dart';
import 'windows_data_migration.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  CrashReporter.install();
  // 图片解码缓存先按渠道保守档，探到设备总内存后按分档
  // 预算校正（低内存盒子收紧，避免与播放缓冲/Python
  // 解释器叠加被 LMK 杀进程）。
  PaintingBinding.instance.imageCache.maximumSizeBytes =
      (isTelevisionFlavor ? ImageCacheBudget.low : ImageCacheBudget.high)
          .decodeBytes;
  if (Platform.isMacOS || Platform.isLinux) {
    AppLifecycleListener(
      onExitRequested: () async {
        // 退出前把本机新记录推上云（限时，失败不挡退出）。
        // 限时内没传完就取消在途请求，不留半截云端文件。
        await SyncService.instance.pushOnBackground(
          deadline: const Duration(seconds: 6),
        );
        await PlaybackSession.disposeForAppExit();
        return AppExitResponse.exit;
      },
    );
  }
  final Future<void>? edgeToEdge = Platform.isAndroid
      ? SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge)
      : null;
  // 设备探测与桌面窗口初始化/恢复并行（308 流畅度）：
  // 原顺序是窗口全恢复完才开始探测，探测的通道往返
  // 纯串行叠在启动路径上；两者互不依赖。
  final deviceFuture = AppDevice.detect();
  if (Platform.isAndroid) {
    SystemChrome.setSystemUIOverlayStyle(AppTheme.systemBars(Brightness.dark));
  }
  if (Platform.isWindows) {
    enablePortableData();
    if (portableDataPath == null) await migrateWindowsData();
    await windowManager.ensureInitialized();
    // Windows 启动设最小尺寸；记住的窗口大小照常恢复。
    try {
      await windowManager.setMinimumSize(desktopMinimumSize);
    } catch (_) {}
    await rememberWindowFrame(rememberMaximized: true);
  }
  if (Platform.isMacOS || Platform.isLinux) {
    await windowManager.ensureInitialized();
    try {
      await windowManager.waitUntilReadyToShow(
        const WindowOptions(
          size: Size(1280, 800),
          minimumSize: desktopMinimumSize,
          center: true,
        ),
        () async {
          if (Platform.isMacOS) await rememberWindowFrame();
          await windowManager.show();
        },
      );
    } catch (_) {}
    if (Platform.isLinux) {
      await _installLinuxExitGuard();
    }
  }
  if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
    // 置顶/老板键/贴边三恢复互不依赖（各读各的偏好键、
    // 各发各的原生调用），并行等齐，不串行叠通道往返。
    await Future.wait([
      restoreWindowOnTop(),
      if (Platform.isWindows || Platform.isMacOS) restoreBossKey(),
      if (Platform.isWindows || Platform.isMacOS) restoreWindowMaximizeKey(),
      if (Platform.isWindows) restoreMiniEdgeSnap(),
    ]);
  }
  if (!Platform.isAndroid) {
    ensureMediaKitInitialized();
  }
  if (edgeToEdge != null) await edgeToEdge;
  final device = await deviceFuture;
  final imageBudget = ImageCacheBudget.forDevice(
    totalMemoryBytes: device.totalMemoryBytes,
    lowMemoryDevice: device.lowMemoryDevice,
    television: device.television || isTelevisionFlavor,
  );
  PaintingBinding.instance.imageCache.maximumSizeBytes =
      imageBudget.decodeBytes;
  PaintingBinding.instance.imageCache.maximumSize = imageBudget.decodeEntries;
  NativeRepository.applyImageCacheBudget(imageBudget);
  AppDevice.setLowMemory(
    device.lowMemoryDevice ||
        (device.totalMemoryBytes > 0 &&
            device.totalMemoryBytes <= 3 * 1024 * 1024 * 1024),
  );
  final rendering = Platform.isAndroid
      ? ', 渲染: ${device.usesCompatibleRendering ? 'skia' : 'impeller'}'
      : '';
  CrashReporter.version = device.version;
  DiaryService.add(
    '[App] 应用启动，版本: ${device.version}, 图片缓存档: ${imageBudget.tier.name}, '
    '平台: ${Platform.operatingSystem}$rendering',
  );
  runApp(AppBootstrap(device: device, imageBudget: imageBudget));
}

Future<void> _installLinuxExitGuard() async {
  try {
    await windowManager.setPreventClose(true);
    windowManager.addListener(_LinuxExitGuard());
  } catch (_) {}
}

class _LinuxExitGuard with WindowListener {
  bool _closing = false;

  @override
  Future<void> onWindowClose() async {
    if (_closing) return;
    _closing = true;
    try {
      await SyncService.instance.pushOnBackground(
        deadline: const Duration(seconds: 6),
      );
      await PlaybackSession.disposeForAppExit();
    } finally {
      windowManager.removeListener(this);
      await windowManager.destroy();
    }
  }
}

class AppBootstrap extends StatefulWidget {
  const AppBootstrap({
    super.key,
    this.device = const AppDevice(),
    this.imageBudget = ImageCacheBudget.high,
  });
  final AppDevice device;
  final ImageCacheBudget imageBudget;
  @override
  State<AppBootstrap> createState() => _AppBootstrapState();
}

class _AppBootstrapState extends State<AppBootstrap>
    with WidgetsBindingObserver {
  final repository = NativeRepository();
  LocalStore? store;
  Object? error;
  late AppDevice device = widget.device;

  /// 远程服务开关结论：null = 还没拉到（首屏先行不等结论，
  /// 明确停用结论到达后才切停用页；超时/失败放行）。
  RemoteSwitchVerdict? _remoteSwitch;
  bool _remoteSwitchChecking = false;
  Timer? _remoteSwitchTimer;
  int _remoteSwitchBackoffSeconds = 60;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 服务开关检查与初始化并行，首屏不等结论。
    unawaited(_checkRemoteSwitch());
    _initialize();
  }

  @override
  void dispose() {
    _remoteSwitchTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    store?.dispose();
    super.dispose();
  }

  @override
  void didHaveMemoryPressure() {
    // 低内存盒子：系统告警先释放图片/封面内存缓存自救，
    // 否则 LMK 直接杀进程闪退回桌面且无堆栈。磁盘缓存与
    // 播放缓冲不动，恢复显示走磁盘。
    DiaryService.add('[App] 系统低内存告警，释放图片缓存');
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    NativeRepository.releaseMemoryCovers();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    DiaryService.add('[App] 生命周期：${state.name}');
    // 切后台/退出上传：指纹未变直接跳过，失败不阻塞，
    // 状态在设置「数据中心」里可见。
    if ((state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden ||
            state == AppLifecycleState.detached) &&
        !desktopAppVisible(state)) {
      unawaited(SyncService.instance.pushOnBackground());
    }
    if (state == AppLifecycleState.resumed) {
      if (Platform.isAndroid) {
        unawaited(_refreshDevice());
        // 授权文件访问回前台后，热加载恢复自动继续。
        final current = store;
        if (current != null) {
          unawaited(
            restoreHotloadModules(
              repository,
              current,
              confirm: _confirmHotloadRestore,
            ),
          );
        }
      }
      if (Platform.isAndroid || Platform.isIOS) {
        unawaited(repository.resetNetwork().catchError((Object _) {}));
      }
    }
    if (!Platform.isIOS) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(
        NativeRepository(
          background: true,
        ).controlDownloads('pauseAll').catchError((Object _) {}),
      );
    }
  }

  /// 热加载目录里的新模块恢复前确认：公共目录任何应用都能放
  /// zip，不确认不自动安装执行；重装恢复时点一次即可。
  Future<bool> _confirmHotloadRestore(List<SourceModule> modules) async {
    if (!mounted) return false;
    final names = modules.map((m) => '${m.name} ${m.version}').join('\n');
    final approved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('恢复热加载模块？')),
        content: Text(
          tr('热加载目录里有 {0} 个未安装的模块，确认后才会安装：\n{1}', [modules.length, names]),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: Text(tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(tr('恢复')),
          ),
        ],
      ),
    );
    return approved ?? false;
  }

  Future<void> _checkRemoteSwitch() async {
    if (_remoteSwitchChecking) return;
    _remoteSwitchChecking = true;
    if (mounted && _remoteSwitch?.blocked == true) setState(() {});
    try {
      final verdict = await RemoteSwitch.check(currentVersion: device.version);
      if (!mounted) return;
      setState(() => _remoteSwitch = verdict);
      _remoteSwitchTimer?.cancel();
      if (verdict.blocked) {
        DiaryService.add('[App] 远程服务开关停用${verdict.fromCache ? '（缓存）' : ''}');
        // 停用复查退避 60→120→240→300 秒封顶，不每分钟打服务器；
        // 手动重新检查仍立即。
        final wait = _remoteSwitchBackoffSeconds;
        _remoteSwitchBackoffSeconds = (wait * 2).clamp(60, 300);
        _remoteSwitchTimer = Timer(
          Duration(seconds: wait),
          () => unawaited(_checkRemoteSwitch()),
        );
      } else {
        _remoteSwitchBackoffSeconds = 60;
      }
    } catch (_) {
      // 服务开关检查自身异常绝不挡启动：放行。
      if (mounted && _remoteSwitch == null) {
        setState(() => _remoteSwitch = RemoteSwitchVerdict.allowed);
      }
    } finally {
      _remoteSwitchChecking = false;
      if (mounted && _remoteSwitch?.blocked == true) setState(() {});
    }
  }

  Future<void> _refreshDevice() async {
    final detected = await AppDevice.detect(fallback: device);
    if (!mounted ||
        (device.television == detected.television &&
            device.touchscreen == detected.touchscreen &&
            device.emulator == detected.emulator &&
            device.version == detected.version &&
            device.signatureSha256 == detected.signatureSha256)) {
      return;
    }
    setState(() => device = detected);
  }

  Future<void> _initialize() async {
    setState(() => error = null);
    try {
      final (preferences, support, cache, external) = await (
        SharedPreferences.getInstance(),
        getApplicationSupportDirectory(),
        getApplicationCacheDirectory(),
        Platform.isAndroid
            ? getExternalStorageDirectory()
            : Future<Directory?>.value(null),
      ).wait;
      final (_, local) = await (
        repository.initialize(
          supportDirectory: support,
          cacheDirectory: cache,
          externalDirectory: external,
          imageCacheBudget: widget.imageBudget,
        ),
        LocalStore.open(
          preferences,
          LocalFiles(Directory(path.join(support.path, 'store'))),
        ),
      ).wait;
      local.sourcesChanged();
      unawaited(CrashReporter.flush(userEnabled: local.crashReports));
      if (!mounted) return;
      setState(() {
        store = local;
        repository.access = local;
      });
      // WebDAV 自动同步：接线后启动拉取一次，不阻塞首屏；
      // 云端较新才恢复，冲突保留本机并在设置里提示。
      unawaited(
        SyncService.instance
            .attach(
              local,
              moduleIds: () async => [
                for (final module in await repository.modules()) module.id,
              ],
            )
            .then((_) => SyncService.instance.pullOnStartup())
            .catchError((Object _) => SyncOutcome.failed),
      );
      // 首启不弹权限框：通知在首次追剧/预约时申请，存储在进
      // 热加载页签时申请（AppPermissions.requestWhenNeeded）。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // 重装后热加载目录里的包自动装回，不用手动导入。
        // 本地资源热加载：启动建 Candy 三文件夹并扫描 py、js 生成
        // 配置，当前接口是本地资源时站点同步到最新。
        unawaited(refreshLocalResourcesOnStartup(repository, local));
        if (local.transformed) {
          unawaited(
            restoreHotloadModules(
              repository,
              local,
              confirm: _confirmHotloadRestore,
            ),
          );
        }
      });
    } catch (failure) {
      if (mounted) setState(() => error = failure);
    }
  }

  @override
  Widget build(BuildContext context) {
    // 包签名不符（重签名/改包）直接停用页，不进主界面；
    // 指纹读不到/调试包放行，防误杀。
    if (signatureBlocked(device.signatureSha256)) {
      return RemoteSwitchBlockedApp(
        message: tr('此安装包签名与官方不一致，请从官方下载页重新下载。'),
        version: device.version,
        checking: false,
        onRetry: () => unawaited(_refreshDevice()),
      );
    }
    // 首屏先行：结论未到先正常进主界面，明确停用结论
    // 到达后再切停用页，不为检查拖慢启动。
    final verdict = _remoteSwitch;
    if (verdict != null && verdict.blocked) {
      return RemoteSwitchBlockedApp(
        message: verdict.message,
        version: device.version,
        checking: _remoteSwitchChecking,
        onRetry: () => unawaited(_checkRemoteSwitch()),
      );
    }
    return DuanjuApp(
      repository: repository,
      store: store,
      bootstrapError: error?.toString(),
      onRetry: _initialize,
      television: device.television,
      touchscreen: device.touchscreen,
      emulator: device.emulator,
      version: device.version,
    );
  }
}
