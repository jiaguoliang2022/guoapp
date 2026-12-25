import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show ChangeNotifier, Uint8List, kIsWeb;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path_lib;
import 'package:path_provider/path_provider.dart';

import 'app_language.dart';
import 'core_bridge.dart';
import 'python_spider_host.dart';

/// 等助手第一行日志的上限。PowerShell 冷启动+杀毒扫描超
/// 3 秒很常见，旧值 15×200ms=3s 等不到就 fallback 直装，
/// 随后醒来的助手再装一遍——双路同时安装竞态。放宽到
/// 12 秒，且超时但进程还活着时不 fallback（见下）。
const helperStartWaitTimeout = Duration(seconds: 12);
const helperStartPollInterval = Duration(milliseconds: 200);

enum HelperLaunchDecision { keepWaiting, useHelper, fallback }

/// 助手拉起判定（纯逻辑，可单测）：
/// - 日志已到 → 用助手（哪怕进程随后已退出，日志证明它跑过）；
/// - 拉起就失败（Process.start 抛错，进程根本没起）→ 兜底；
/// - 进程已退出且日志没到 → 助手在安装前就死了（它要等本
///   进程退出才装，本进程还活着时退出只可能是启动失败），
///   不会再装，兜底安全；
/// - 超时但进程还活着 → 慢启动，交助手，不兜底防双装；
/// - 其余 → 继续等。
HelperLaunchDecision decideHelperLaunch({
  required bool logSeen,
  required bool launchFailed,
  required int? exitCode,
  required bool deadlineExceeded,
}) {
  if (logSeen) return HelperLaunchDecision.useHelper;
  if (launchFailed) return HelperLaunchDecision.fallback;
  if (exitCode != null) return HelperLaunchDecision.fallback;
  if (deadlineExceeded) return HelperLaunchDecision.useHelper;
  return HelperLaunchDecision.keepWaiting;
}

/// 应用内更新桥接：安卓下载好的安装包交给系统安装器，覆盖
/// 安装完成后由 UpdateReceiver 尝试把新版本重新拉到前台（安卓
/// 安全限制不允许完全静默安装，系统确认无法绕过）。
/// Windows 不走浏览器：软件内下载安装包，拉起独立升级助手后
/// 关闭本进程，助手等进程退出后静默安装/解压覆盖，完成后
/// 自动重新启动糖果，用户不用手动下载、关软件、再打开。
class AppUpdater {
  static const _channel = MethodChannel('duanju/updater');

  static bool get supported =>
      !kIsWeb && (Platform.isAndroid || Platform.isWindows);

  static Future<bool> canInstall() async {
    if (!kIsWeb && Platform.isWindows) return true;
    return await _channel.invokeMethod<bool>('canInstall') ?? false;
  }

  /// data 分区剩余/总字节（316 空间预检）；非安卓或读不到
  /// 返回 null，不挡更新。
  static Future<({int available, int total})?> storageInfo() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      final result = await _channel.invokeMethod<Object?>('storageInfo');
      if (result is Map) {
        return (
          available: (result['availableBytes'] as num?)?.toInt() ?? 0,
          total: (result['totalBytes'] as num?)?.toInt() ?? 0,
        );
      }
    } catch (_) {}
    return null;
  }

  static Future<void> openInstallPermission() =>
      _channel.invokeMethod<void>('openInstallPermission');

  static Future<String> install(
    String path, {
    String targetVersion = '',
    String downloadUrl = '',
  }) async {
    if (!kIsWeb && Platform.isWindows) {
      return _installWindows(
        path,
        targetVersion: targetVersion,
        downloadUrl: downloadUrl,
      );
    }
    // 310 TV 安卓 9：拉安装器前先落待装记录。安装界面没
    // 起来/用户中途返回/授权后回来，下次启动凭记录直接
    // 继续装已下载的包，不重下、不埋私有 cache 逼手动装
    // （与 Windows pending 同闭环）。
    if (targetVersion.isNotEmpty) {
      await recordPendingAndroidInstall(
        targetVersion: targetVersion,
        packagePath: path,
      ).catchError((_) {});
    }
    _ensureInstallStatusHandler();
    final result = await _channel.invokeMethod<Object?>('installApk', {
      'path': path,
    });
    // 316：原生回 {outcome, publicPath}。publicPath 是落到
    // Download/Candy/updates 的手动安装副本，失败弹窗明示；
    // 旧原生回纯字符串时照常兼容。
    if (result is Map) {
      lastPublicPackagePath = '${result['publicPath'] ?? ''}';
      return '${result['outcome'] ?? ''}';
    }
    return result is String ? result : '';
  }

  /// 最近一次安卓安装的公共副本路径（Download/Candy/updates），
  /// 拉不起安装界面时给手动安装指引用；空=副本没落成。
  static String lastPublicPackagePath = '';

  /// PackageInstaller session 状态回调（316）：pending=系统
  /// 确认界面已拉起、success、failure+原因。界面层据此报
  /// 状态，不再 startActivity 不抛错就假报「已打开」。
  static void Function(String status, String message)? onInstallStatus;

  static var _installStatusHandlerReady = false;

  static void _ensureInstallStatusHandler() {
    if (_installStatusHandlerReady) return;
    _installStatusHandlerReady = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'installStatus') {
        final args = call.arguments;
        if (args is Map) {
          onInstallStatus?.call(
            '${args['status'] ?? ''}',
            '${args['message'] ?? ''}',
          );
        }
      }
      return null;
    });
  }

  /// Windows 升级助手：独立 PowerShell 进程，不随本进程退出而死。
  /// 等本进程完全退出（文件解锁）→ 静默运行安装包或解压便携包
  /// 覆盖（保留 userdata）→ 校验 exe 版本 → 无论成败都重新拉起
  /// 糖果。拉助手之前主程序先落 pending 状态与第一行日志：助手
  /// 没跑起来（执行策略/杀毒拦截）时，下次启动也能检测到升级
  /// 未完成并弹窗明示，不再静默循环提示更新（306 修复）。
  static Future<String> _installWindows(
    String packagePath, {
    required String targetVersion,
    required String downloadUrl,
  }) async {
    final exe = Platform.resolvedExecutable;
    final state = await UpdateStateStore.open();
    await state.beginPending(
      targetVersion: targetVersion,
      packagePath: packagePath,
      exePath: exe,
      downloadUrl: downloadUrl,
    );
    final script = File(
      path_lib.join(Directory.systemTemp.path, 'candy-update-helper.ps1'),
    );
    await script.writeAsString(windowsUpdateHelperScript());
    // 拉起助手并确认它真跑起来。判定见 decideHelperLaunch：
    // 进程还活着只是日志没到（PowerShell 冷启动/杀毒扫描慢）
    // 时绝不 fallback 直装——旧逻辑只等 3 秒就直装，随后醒来
    // 的助手又装一遍，双路同时安装竞态（309 路 B）。
    // 必须用 normal 模式：detached 的 exitCode 直接抛
    // Bad state，拿不到退出状态就分不清“慢”与“死了”；
    // Windows 下子进程不随父进程退出而死（Python worker
    // 孤儿锁文件即实证），助手照样能等本进程退出后安装。
    Process? helper;
    int? helperExitCode;
    var launchFailed = false;
    final stopwatch = Stopwatch()..start();
    try {
      helper = await Process.start('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-WindowStyle',
        'Hidden',
        '-File',
        script.path,
        '-WaitPid',
        '$pid',
        '-Package',
        packagePath,
        '-Exe',
        exe,
        '-TargetVersion',
        targetVersion,
        '-LogPath',
        state.logFile.path,
        '-ResultPath',
        state.resultFile.path,
      ]);
    } catch (failure) {
      launchFailed = true;
      await state.appendLog('helper launch failed: $failure');
    }
    if (helper != null) {
      final launched = helper;
      await state.appendLog('helper launched pid=${launched.pid}');
      // 排空 stdout/stderr 防管道写满堵死助手；内容不重要，
      // 助手日志走文件。stdin 关掉，助手不读控制台输入。
      launched.stdout.listen((_) {}, onError: (_) {});
      launched.stderr.listen((_) {}, onError: (_) {});
      unawaited(launched.stdin.close().catchError((_) {}));
      unawaited(launched.exitCode.then((code) => helperExitCode = code));
      while (true) {
        final logSeen = await state.helperAlive();
        final decision = decideHelperLaunch(
          logSeen: logSeen,
          launchFailed: launchFailed,
          exitCode: helperExitCode,
          deadlineExceeded: stopwatch.elapsed >= helperStartWaitTimeout,
        );
        if (decision == HelperLaunchDecision.useHelper) {
          await state.appendLog(
            logSeen
                ? 'helper-start confirmed pid=${launched.pid} '
                      'after ${stopwatch.elapsedMilliseconds}ms'
                : 'helper-start log timeout after '
                      '${helperStartWaitTimeout.inSeconds}s but pid='
                      '${launched.pid} still running; slow start, '
                      'no fallback to avoid double install',
          );
          return 'restarting';
        }
        if (decision == HelperLaunchDecision.fallback) {
          // 进程已退出且第一行日志没落盘：助手在等本进程
          // 退出前就死了（执行策略/杀毒拦截/脚本错误），
          // 不可能再装，fallback 安全。退出前最后一查日志，
          // 防日志落盘与退出同帧被漏看。
          if (await state.helperAlive()) return 'restarting';
          await state.appendLog(
            'helper failed to start: pid=${launched.pid} exited '
            'code=$helperExitCode before start log after '
            '${stopwatch.elapsedMilliseconds}ms; fallback direct install',
          );
          break;
        }
        await Future<void>.delayed(helperStartPollInterval);
      }
    }
    if (launchFailed) {
      await state.appendLog('helper never launched; fallback direct install');
    }
    if (packagePath.toLowerCase().endsWith('.exe')) {
      // 兜底：主程序直接拉起安装包非静默安装，指定装回运行
      // 目录，用户点几下下一步即可；本进程随后退出解锁文件。
      // 拉起本身失败（杀毒拦截等）明示原因，不抛原始异常被
      // 上层泛化成「请稍后再试」（310 同类排查）。
      final appDir = path_lib.dirname(exe);
      try {
        await Process.start(packagePath, [
          '/DIR=$appDir',
          '/CLOSEAPPLICATIONS',
          '/NORESTART',
        ], mode: ProcessStartMode.detached);
      } catch (failure) {
        await state.appendLog('fallback direct install failed: $failure');
        throw AppFailure(tr('升级助手与安装包都未能启动，请手动下载安装包覆盖安装'));
      }
      return 'restarting';
    }
    throw AppFailure(tr('升级助手未能启动，请手动下载安装包覆盖安装'));
  }

  /// 升级助手已拉起后关闭本进程，助手等它退出再装。
  /// exit 前先优雅关闭 Python worker：硬退出曾留孤儿
  /// 子进程锁 python-runtime 文件，覆盖安装混版后
  /// 运行时启动即退（307 根因修复）。关闭有界等待，
  /// 超时也照常退出，不卡升级。
  static Future<void> exitForUpdate() async {
    try {
      await DesktopPythonSpiderHost.disposeAll().timeout(
        const Duration(seconds: 3),
      );
    } catch (_) {}
    exit(0);
  }

  static Future<void> restart() async => _channel.invokeMethod<void>('restart');

  /// 安卓走 MediaStore 写入公共下载目录，文件管理器和电视文件管理器都能直接看到、删除。
  static Future<String> saveArchive(Uint8List bytes, String name) async =>
      await _channel.invokeMethod<String>('saveArchive', {
        'name': name,
        'data': base64Encode(bytes),
      }) ??
      '';

  /// 打开公共下载目录里的模块包目录（Download/Candy/modules）。
  /// 设备没有文件管理器时抛错，调用方退回复制路径提示。
  static Future<void> openArchiveDirectory() =>
      _channel.invokeMethod<void>('openArchiveDirectory');
}

class UpdateDownload {
  const UpdateDownload(this.file);
  final File file;
}

/// GitHub 静态资源在国内直连经常超时，这里只给 APK 下载加加速站兜底：
/// 清单仍然只走 GitHub Pages，播放和剧集接口完全不受影响。
/// 顺序按实测可用性排列，最后才是 GitHub 直连。
/// GitHub 静态资源在国内直连经常超时，这里只给 APK 下载加加速站兜底：
/// 清单仍然只走 GitHub Pages，播放和剧集接口完全不受影响。
/// 按 2026-12 实测速度排序：ghproxy.imciel.com 最快，gh-proxy.org 次之，
/// gh-proxy.com 明显偏慢放到最后，最后才是 GitHub 直连。
const updateAcceleratorHosts = [
  'ghproxy.imciel.com',
  'gh-proxy.org',
  'gh-proxy.com',
];

List<String> updateDownloadRoutes(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.isScheme('https')) return [url];
  final host = uri.host.toLowerCase();
  final onGitHub =
      host == 'github.com' ||
      host.endsWith('.github.com') ||
      host.endsWith('githubusercontent.com');
  if (!onGitHub) return [url];
  final full = uri.toString();
  return [
    'https://ghproxy.imciel.com/$full',
    'https://gh-proxy.org/$full',
    'https://gh-proxy.com/$full',
    full,
  ];
}

/// 给下载线路一个简短名字，进度弹窗里直接显示走了哪一条。
String updateRouteLabel(String route) {
  final host = Uri.tryParse(route)?.host ?? '';
  return switch (host) {
    'ghproxy.imciel.com' => 'ghproxy.imciel.com',
    'gh-proxy.org' => 'gh-proxy.org',
    'gh-proxy.com' => 'gh-proxy.com',
    _ when host == 'github.com' || host.endsWith('githubusercontent.com') => tr(
      'GitHub 直连',
    ),
    _ => host.isEmpty ? route : host,
  };
}

/// 低于这个速度就判定线路不通，直接换下一条：国内裸连 GitHub 常见只跑几 KB/s。
const _minSpeedBytes = 40 * 1024;
const _speedWindow = Duration(seconds: 12);

Future<Directory> _updateDirectory() async {
  final directory = Directory(
    path_lib.join((await getApplicationCacheDirectory()).path, 'updates'),
  );
  await directory.create(recursive: true);
  return directory;
}

/// 安卓待装记录：安装包已下载、安装未确认完成。310 TV
/// 安卓 9「下载完无安装界面」后凭此续装，不重下。
class PendingAndroidInstall {
  const PendingAndroidInstall({
    required this.targetVersion,
    required this.packagePath,
  });
  final String targetVersion;
  final String packagePath;
}

File _pendingAndroidInstallFile(Directory directory) =>
    File(path_lib.join(directory.path, 'candy-pending-install.json'));

Future<void> recordPendingAndroidInstall({
  required String targetVersion,
  required String packagePath,
  Directory? directory,
}) async {
  final dir = directory ?? await _updateDirectory();
  await _pendingAndroidInstallFile(dir).writeAsString(
    jsonEncode({'targetVersion': targetVersion, 'package': packagePath}),
  );
}

Future<void> clearPendingAndroidInstall({Directory? directory}) async {
  try {
    final dir = directory ?? await _updateDirectory();
    final file = _pendingAndroidInstallFile(dir);
    if (await file.exists()) await file.delete();
  } catch (_) {}
}

/// 启动时结算待装记录：已升到目标版或包已不在，清记录
/// 返回 null；仍是旧版且包还在，返回记录供弹窗续装。
Future<PendingAndroidInstall?> pendingAndroidInstall(
  String currentVersion, {
  Directory? directory,
}) async {
  try {
    final dir = directory ?? await _updateDirectory();
    final file = _pendingAndroidInstallFile(dir);
    if (!await file.exists()) return null;
    final decoded = jsonDecode(
      await file.readAsString(encoding: const Utf8Codec(allowMalformed: true)),
    );
    if (decoded is! Map) {
      await clearPendingAndroidInstall(directory: dir);
      return null;
    }
    final target = '${decoded['targetVersion'] ?? ''}';
    final packagePath = '${decoded['package'] ?? ''}';
    if (target.isEmpty ||
        packagePath.isEmpty ||
        compareUpdateBuilds(currentVersion, target) >= 0) {
      await clearPendingAndroidInstall(directory: dir);
      return null;
    }
    final package = File(packagePath);
    if (!await package.exists() || await package.length() == 0) {
      await clearPendingAndroidInstall(directory: dir);
      return null;
    }
    return PendingAndroidInstall(
      targetVersion: target,
      packagePath: packagePath,
    );
  } catch (_) {
    return null;
  }
}

/// 下载安装包到缓存目录，onProgress 回调 0~1（无法拿到总长度时回调 -1）。
///
/// 三条约定保证“下载一半能接上、授权回来不用重下”：
/// 1. 已经有完整的安装包（同名）直接复用，不再发起下载；
/// 2. 下载写的是 `.part`，中断后下次用 Range 从断点续传；
/// 3. 单条线路失败或速度过低自动换下一条，`.part` 保留给下一条线路继续用。
Future<File> downloadUpdatePackage(
  String url,
  void Function(double progress, int received, int total) onProgress, {
  String name = 'candy-update.apk',
  void Function(int index, int total, String route)? onRoute,
  int expectedSize = 0,
  String expectedSha256 = '',
}) async {
  if (url.isEmpty) throw AppFailure(tr('这个版本没有提供安装包下载地址'));
  final directory = await _updateDirectory();
  final file = File(path_lib.join(directory.path, name));
  final part = File('${file.path}.part');
  await _cleanOldPackages(directory, keep: name);
  // 进度回调节流：高速下载时每秒上百个 chunk，全推给 UI 会卡弹窗。
  var lastReport = DateTime.fromMillisecondsSinceEpoch(0);
  void report(double progress, int received, int total) {
    final now = DateTime.now();
    if (progress < 1 &&
        now.difference(lastReport) < const Duration(milliseconds: 100)) {
      return;
    }
    lastReport = now;
    onProgress(progress, received, total);
  }

  if (await file.exists()) {
    final size = await file.length();
    if (size > 1024 * 1024 &&
        await _verifyPackage(file, expectedSize, expectedSha256)) {
      report(1, size, size);
      return file;
    }
    // 校验不过的同名包不能复用：镜像污染/同版本资产重传都可能装到坏包。
    await file.delete();
  }
  final routes = updateDownloadRoutes(url);
  final failures = <String>[];
  for (final (index, route) in routes.indexed) {
    onRoute?.call(index + 1, routes.length, updateRouteLabel(route));
    try {
      return await _downloadInto(
        route,
        part,
        file,
        report,
        expectedSize: expectedSize,
        expectedSha256: expectedSha256,
      );
    } on AppFailure catch (failure) {
      failures.add('${updateRouteLabel(route)}：${failure.message}');
    } catch (failure) {
      failures.add('${updateRouteLabel(route)}：$failure');
    }
  }
  final resumed = await part.exists() ? await part.length() : 0;
  throw AppFailure(
    tr('安装包下载失败{0}：{1}', [
      resumed > 0 ? tr('（已下载 {0} KB，下次会从断点继续）', [resumed ~/ 1024]) : '',
      failures.join(tr('；')),
    ]),
  );
}

/// 清理 updates/ 里历代安装包（每个约 42MB），只留当前目标包及其断点文件。
Future<void> _cleanOldPackages(
  Directory directory, {
  required String keep,
}) async {
  try {
    await for (final entry in directory.list()) {
      if (entry is! File) continue;
      final base = entry.uri.pathSegments.last;
      if (base == keep || base == '$keep.part') continue;
      if (base.endsWith('.apk') ||
          base.endsWith('.apk.part') ||
          base.endsWith('.exe') ||
          base.endsWith('.exe.part') ||
          base.endsWith('.zip') ||
          base.endsWith('.zip.part')) {
        await entry.delete().catchError((_) => entry);
      }
    }
  } catch (_) {
    // 清理失败不阻断更新。
  }
}

/// 校验安装包大小与 SHA-256；清单没给校验信息时只查非空（向后兼容）。
Future<bool> _verifyPackage(
  File file,
  int expectedSize,
  String expectedSha256,
) async {
  final size = await file.length();
  if (size == 0) return false;
  if (expectedSize > 0 && size != expectedSize) return false;
  final expected = expectedSha256.trim().toLowerCase();
  if (expected.isEmpty) return true;
  final digest = await sha256.bind(file.openRead()).first;
  return digest.toString() == expected;
}

Future<File> _downloadInto(
  String url,
  File part,
  File target,
  void Function(double progress, int received, int total) onProgress, {
  int expectedSize = 0,
  String expectedSha256 = '',
}) async {
  var existing = await part.exists() ? await part.length() : 0;
  if (expectedSize > 0 && existing >= expectedSize) {
    // 断点文件已经不小于完整包：要么已下完要么是坏数据，清掉全量重下，
    // 避免拿着超长 .part 永远续不上。
    await part.delete();
    existing = 0;
  }
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
  try {
    final request = await client.getUrl(Uri.parse(url));
    request.headers.set('User-Agent', 'CandyUpdater');
    if (existing > 0) {
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$existing-');
    }
    final response = await request.close().timeout(const Duration(seconds: 20));
    var resuming =
        existing > 0 && response.statusCode == HttpStatus.partialContent;
    if (response.statusCode != HttpStatus.ok && !resuming) {
      throw AppFailure(tr('HTTP {0}', [response.statusCode]));
    }
    if (resuming) {
      // 续传必须核对 Content-Range：镜像忽略 Range 偏移或资产已更新时
      // 直接 append 会拼出坏包。偏移/总长对不上就清断点，换线全量重下。
      final range = response.headers.value(HttpHeaders.contentRangeHeader);
      final match = range == null
          ? null
          : RegExp(r'bytes\s+(\d+)-(\d+)/(\d+|\*)').firstMatch(range);
      final start = match == null ? -1 : int.parse(match.group(1)!);
      final rangeTotal = match == null || match.group(3) == '*'
          ? -1
          : int.parse(match.group(3)!);
      if (start != existing ||
          (expectedSize > 0 && rangeTotal > 0 && rangeTotal != expectedSize)) {
        await response.drain<void>().catchError((_) {});
        await part.delete().catchError((_) => part);
        throw AppFailure(tr('断点续传校验失败，已清除断点重新下载'));
      }
    }
    final declared = response.contentLength > 0 ? response.contentLength : -1;
    final total = expectedSize > 0
        ? expectedSize
        : declared > 0
        ? (resuming ? existing + declared : declared)
        : -1;
    var received = resuming ? existing : 0;
    final sink = part.openWrite(
      mode: resuming ? FileMode.append : FileMode.write,
    );
    final started = DateTime.now();
    final startedBytes = received;
    try {
      await for (final chunk in response.timeout(const Duration(seconds: 20))) {
        sink.add(chunk);
        received += chunk.length;
        // 清单没给大小时也不能无限下：硬上限防镜像填盘。
        if (received > 1024 * 1024 * 1024) {
          throw AppFailure(tr('安装包校验失败'));
        }
        onProgress(total > 0 ? received / total : -1, received, total);
        final elapsed = DateTime.now().difference(started);
        if (elapsed > _speedWindow &&
            (received - startedBytes) / (elapsed.inMilliseconds / 1000) <
                _minSpeedBytes) {
          throw AppFailure(tr('这条线路太慢'));
        }
      }
    } finally {
      await sink.close();
    }
    if (received == 0) throw AppFailure(tr('下载到的安装包为空'));
    if (total > 0 && received != total) {
      throw AppFailure(tr('安装包下载不完整：{0}/{1} 字节', [received, total]));
    }
    if (!await _verifyPackage(part, expectedSize, expectedSha256)) {
      // 校验失败说明这条线路给的包不可信：删断点，换下一条全量重下。
      await part.delete().catchError((_) => part);
      throw AppFailure(tr('安装包校验失败'));
    }
    onProgress(1, received, total > 0 ? total : received);
    if (await target.exists()) await target.delete();
    return await part.rename(target.path);
  } finally {
    client.close(force: true);
  }
}

/// 一次未完成的 Windows 升级（下次启动弹窗明示用）。
class PendingUpdateFailure {
  const PendingUpdateFailure({
    required this.targetVersion,
    required this.reason,
    required this.logPath,
    required this.downloadUrl,
  });
  final String targetVersion;
  final String reason;
  final String logPath;
  final String downloadUrl;
}

/// Windows 升级状态落盘：pending（已发起未确认）、result（助手
/// 结果）、failedVersion（同版本失败一次不再自动提示）、日志。
/// 全部放在应用支持目录（便携/安装版都可写），日志同时双写
/// %TEMP%\candy-update.log 方便用户按旧路径找。
class UpdateStateStore {
  UpdateStateStore(this.directory);
  final Directory directory;
  final List<File> _extraLogFiles = [];

  /// beginPending 时日志文件长度：helperAlive 只读此偏移后
  /// 的新增字节。等待放宽到 12 秒后每 200ms 轮询一次，
  /// 全文件读在日志历代累积后浪费；且旧轮次的
  /// 'helper start' 在偏移之前，天然不误判本轮。
  int? _logOffsetAtBegin;

  File get pendingFile =>
      File(path_lib.join(directory.path, 'candy-update-pending.json'));
  File get resultFile =>
      File(path_lib.join(directory.path, 'candy-update-result.json'));
  File get failedFile =>
      File(path_lib.join(directory.path, 'candy-update-failed.json'));
  File get logFile => File(path_lib.join(directory.path, 'candy-update.log'));
  File get tempLogFile =>
      File(path_lib.join(Directory.systemTemp.path, 'candy-update.log'));

  static Future<UpdateStateStore> open() async {
    final support = await getApplicationSupportDirectory();
    final directory = Directory(path_lib.join(support.path, 'updates'));
    await directory.create(recursive: true);
    return UpdateStateStore(directory);
  }

  Future<void> appendLog(String message) async {
    final line = '${DateTime.now().toIso8601String()} $message\n';
    for (final file in [logFile, tempLogFile, ..._extraLogFiles]) {
      try {
        await file.writeAsString(line, mode: FileMode.append);
      } catch (_) {}
    }
  }

  Future<void> beginPending({
    required String targetVersion,
    required String packagePath,
    required String exePath,
    required String downloadUrl,
  }) async {
    // 新一轮尝试先清旧结果/失败标记，手动重试不受上次失败压制。
    for (final file in [resultFile, failedFile]) {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    await pendingFile.writeAsString(
      jsonEncode({
        'targetVersion': targetVersion,
        'package': packagePath,
        'exe': exePath,
        'downloadUrl': downloadUrl,
        'startedAt': DateTime.now().toIso8601String(),
      }),
    );
    // 日志再双写 exe 同目录与文档 Candy：%TEMP% 被清/助手没跑
    // 时用户也能在熟悉位置找到（Jordan 实测 %TEMP% 无日志）。
    _extraLogFiles.add(
      File(path_lib.join(path_lib.dirname(exePath), 'candy-update.log')),
    );
    try {
      final documents = await getApplicationDocumentsDirectory();
      final candy = Directory(path_lib.join(documents.path, 'Candy'));
      await candy.create(recursive: true);
      _extraLogFiles.add(File(path_lib.join(candy.path, 'candy-update.log')));
    } catch (_) {}
    try {
      _logOffsetAtBegin = await logFile.exists() ? await logFile.length() : 0;
    } catch (_) {
      _logOffsetAtBegin = null;
    }
    await appendLog(
      'main start update target=$targetVersion package=$packagePath exe=$exePath',
    );
  }

  /// 助手第一行日志是否已落盘（主程序写的行不算，旧轮次
  /// 的 helper start 也不算）。
  Future<bool> helperAlive() async {
    try {
      if (!await logFile.exists()) return false;
      final offset = _logOffsetAtBegin;
      if (offset != null && await logFile.length() >= offset) {
        final log = await logFile
            .openRead(offset)
            .transform(const Utf8Decoder(allowMalformed: true))
            .join();
        return log.contains('helper start');
      }
      // 未走 beginPending（或日志被截断）：退回全读+标记定位。
      final log = await logFile.readAsString(
        encoding: const Utf8Codec(allowMalformed: true),
      );
      final marker = log.lastIndexOf('main start update');
      return (marker < 0 ? log : log.substring(marker)).contains(
        'helper start',
      );
    } catch (_) {
      return false;
    }
  }

  Future<String> failedVersion() async {
    try {
      if (!await failedFile.exists()) return '';
      final decoded = jsonDecode(
        await failedFile.readAsString(
          encoding: const Utf8Codec(allowMalformed: true),
        ),
      );
      return decoded is Map ? '${decoded['targetVersion'] ?? ''}' : '';
    } catch (_) {
      return '';
    }
  }

  /// 启动时结算上次升级：已升到目标版清状态返回 null；没升上去
  /// 返回失败信息并记 failedVersion（同版本不再自动提示）。
  Future<PendingUpdateFailure?> consumePending(String currentVersion) async {
    try {
      if (!await pendingFile.exists()) return null;
      final Object? decoded;
      try {
        decoded = jsonDecode(
          await pendingFile.readAsString(
            encoding: const Utf8Codec(allowMalformed: true),
          ),
        );
      } catch (_) {
        await pendingFile.delete().catchError((_) => pendingFile);
        return PendingUpdateFailure(
          targetVersion: '',
          reason: tr('升级状态文件损坏'),
          logPath: logFile.path,
          downloadUrl: '',
        );
      }
      if (decoded is! Map) return null;
      final target = '${decoded['targetVersion'] ?? ''}';
      final downloadUrl = '${decoded['downloadUrl'] ?? ''}';
      await pendingFile.delete().catchError((_) => pendingFile);
      if (target.isEmpty || compareUpdateBuilds(currentVersion, target) >= 0) {
        for (final file in [resultFile, failedFile]) {
          try {
            if (await file.exists()) await file.delete();
          } catch (_) {}
        }
        await appendLog('update confirmed current=$currentVersion');
        return null;
      }
      var reason = tr('升级助手未完成安装');
      try {
        if (await resultFile.exists()) {
          final result = jsonDecode(
            await resultFile.readAsString(
              encoding: const Utf8Codec(allowMalformed: true),
            ),
          );
          if (result is Map && '${result['reason'] ?? ''}'.isNotEmpty) {
            reason = '${result['reason']}';
            final exit = result['exitCode'];
            if (exit != null) reason = '$reason（退出码 $exit）';
          }
        }
      } catch (_) {}
      await failedFile.writeAsString(
        jsonEncode({'targetVersion': target, 'reason': reason}),
      );
      await appendLog('update failed target=$target reason=$reason');
      return PendingUpdateFailure(
        targetVersion: target,
        reason: reason,
        logPath: logFile.path,
        downloadUrl: downloadUrl,
      );
    } catch (_) {
      return null;
    }
  }

  Future<String> readLog() async {
    try {
      if (await logFile.exists())
        return await logFile.readAsString(
          encoding: const Utf8Codec(allowMalformed: true),
        );
      if (await tempLogFile.exists())
        return await tempLogFile.readAsString(
          encoding: const Utf8Codec(allowMalformed: true),
        );
    } catch (_) {}
    return '';
  }
}

/// 按 +build 号比较版本（与 Go 清单判定同口径）；无 build 号
/// 时退回字符串比较。返回负/0/正。
int compareUpdateBuilds(String a, String b) {
  int? buildOf(String version) =>
      int.tryParse(version.split('+').lastOrNull ?? '');
  final buildA = buildOf(a);
  final buildB = buildOf(b);
  if (buildA != null && buildB != null) return buildA.compareTo(buildB);
  return a.compareTo(b);
}

/// Windows 升级助手脚本（纯文本，可单测）：参数由 Process.start
/// 逐个传入，路径含空格/中文也不拼命令字符串。第一行就双写
/// 日志；setup 传 /DIR= 装回运行目录；装完校验 exe 文件版本
/// 升到目标版才算成功；结果写 result 文件供下次启动明示。
String windowsUpdateHelperScript() => r'''
param(
  [int]$WaitPid,
  [string]$Package,
  [string]$Exe,
  [string]$TargetVersion,
  [string]$LogPath,
  [string]$ResultPath
)
$ErrorActionPreference = 'Continue'
$tempLog = Join-Path $env:TEMP 'candy-update.log'
function Log($msg) {
  $line = "{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
  foreach ($path in @($LogPath, $tempLog)) {
    if ($path) { try { Add-Content -Path $path -Value $line -Encoding UTF8 } catch {} }
  }
}
function Write-Result($status, $exitCode, $reason, $versionAfter) {
  if (-not $ResultPath) { return }
  try {
    @{ status = $status; exitCode = $exitCode; reason = $reason;
       targetVersion = $TargetVersion; versionAfter = $versionAfter } |
      ConvertTo-Json | Set-Content -Path $ResultPath -Encoding UTF8
  } catch {}
}
function Exe-Build($path) {
  try {
    $info = (Get-Item -LiteralPath $path).VersionInfo
    foreach ($v in @($info.ProductVersion, $info.FileVersion)) {
      if ($v -match '\+(\d+)') { return [int]$Matches[1] }
      if ($v -match '^\d+\.\d+\.\d+\.(\d+)$') { return [int]$Matches[1] }
    }
  } catch {}
  return -1
}
$exitCode = $null
$reason = ''
try {
  Log "helper start pid=$WaitPid package=$Package exe=$Exe target=$TargetVersion"
  try { Wait-Process -Id $WaitPid -Timeout 60 -ErrorAction Stop } catch {}
  Start-Sleep -Milliseconds 800
  $appDir = Split-Path -Parent $Exe
  # 清理没随主进程退出的子进程（Python/播放内核锁 DLL 会让
  # 覆盖失败）：只杀运行目录下的进程，不碰安装包本身。
  try {
    $appPrefix = $appDir.TrimEnd('\') + '\'
    if (($appDir -split '\\').Count -ge 3) {
      Get-CimInstance Win32_Process | Where-Object {
        $_.ExecutablePath -and
        $_.ExecutablePath.StartsWith($appPrefix, [StringComparison]::OrdinalIgnoreCase) -and
        $_.ExecutablePath -ne $Package -and $_.ProcessId -ne $PID
      } | ForEach-Object {
      Log "kill leftover $($_.Name) pid=$($_.ProcessId)"
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
      }
    }
  } catch {}
  if ($Package -like '*.zip') {
    $staging = Join-Path $env:TEMP ('candy-update-' + [guid]::NewGuid().ToString('N'))
    Expand-Archive -LiteralPath $Package -DestinationPath $staging -Force
    Get-ChildItem -LiteralPath $staging -Force |
      Where-Object { $_.Name -ne 'userdata' } |
      ForEach-Object {
        $src = $_.FullName
        $done = $false
        for ($i = 0; $i -lt 10 -and -not $done; $i++) {
          try {
            Copy-Item -LiteralPath $src -Destination $appDir -Recurse -Force -ErrorAction Stop
            $done = $true
          } catch {
            Log "copy retry $src : $_"
            Start-Sleep -Milliseconds 500
          }
        }
        if (-not $done) { throw "copy failed: $src" }
      }
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    $exitCode = 0
    Log 'portable zip applied'
  } else {
    $setupArgs = @(
      '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART',
      '/CLOSEAPPLICATIONS', '/NOCANCEL', "/DIR=`"$appDir`""
    )
    # 装在 Program Files 需管理员：未提权静默安装必失败被吞
    # （Jordan 实测目录 C:\Program Files\com.jiaguoliang.candy）。
    # 提权拉起让 UAC 明示，用户点允许后装回运行目录。
    $needsAdmin = $appDir.StartsWith($env:ProgramFiles, [StringComparison]::OrdinalIgnoreCase) -or
      (${env:ProgramFiles(x86)} -and $appDir.StartsWith(${env:ProgramFiles(x86)}, [StringComparison]::OrdinalIgnoreCase))
    if ($needsAdmin) {
      Log 'program files install, elevating via RunAs (UAC)'
      $p = Start-Process -FilePath $Package -ArgumentList $setupArgs -Verb RunAs -Wait -PassThru
    } else {
      $p = Start-Process -FilePath $Package -ArgumentList $setupArgs -Wait -PassThru
    }
    $exitCode = $p.ExitCode
    Log "installer exit=$exitCode dir=$appDir"
    if ($exitCode -ne 0) { $reason = "installer failed" }
  }
} catch {
  $reason = "helper error: $_"
  Log $reason
}
$versionAfter = Exe-Build $Exe
$targetBuild = -1
if ($TargetVersion -match '\+(\d+)') { $targetBuild = [int]$Matches[1] }
if (-not $reason -and $versionAfter -lt 0) { $reason = 'cannot read exe version after install' }
if (-not $reason -and $targetBuild -ge 0 -and $versionAfter -lt $targetBuild) {
  $reason = "version not upgraded (exe build $versionAfter, target $targetBuild)"
}
# 装完校验 python-runtime 关键文件，不只 exe 版本：子进程
# 锁文件致覆盖混版时 exe 是新版、运行时残缺，旧校验放行
# 后 Python 站全报运行时退出（307）。缺失明示失败原因，
# 下次启动弹窗给手动覆盖安装入口。
if (-not $reason) {
  $runtimeDir = Join-Path $appDir 'python-runtime'
  $runtimeChecks = @(
    'python.exe', 'runtime-manifest.json',
    'host\desktop_host.py', 'host\spider_runner.py', 'host\base\spider.py',
    'host\jsonpath.py', 'host\cachetools.py', 'host\ujson.py',
    'host\base\htmlParser.py', 'host\base\__init__.py',
    'Lib\os.py', 'Lib\threading.py', 'Lib\encodings\__init__.py',
    'Lib\site-packages\requests\__init__.py',
    'Lib\site-packages\bs4\__init__.py',
    'Lib\site-packages\Crypto\__init__.py',
    'Lib\site-packages\pyquery\__init__.py',
    'Lib\site-packages\lxml\__init__.py',
    'Lib\site-packages\json5\__init__.py'
  )
  $runtimeMissing = @()
  foreach ($rel in $runtimeChecks) {
    $full = Join-Path $runtimeDir $rel
    if (-not (Test-Path -LiteralPath $full) -or
        (Get-Item -LiteralPath $full).Length -lt 10) {
      $runtimeMissing += $rel
    }
  }
  $pythonDll = Get-ChildItem -LiteralPath $runtimeDir -Filter 'python3*.dll' -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^python3\d+\.dll$' -and $_.Length -ge 1MB }
  if (-not $pythonDll) { $runtimeMissing += 'python3xx.dll' }
  if ($runtimeMissing.Count -gt 0) {
    $reason = "python runtime incomplete: $($runtimeMissing -join ', ')"
    Log "runtime check failed missing=$($runtimeMissing -join ',')"
  } else {
    Log 'runtime check ok'
  }
}
if ($reason) {
  Write-Result 'failed' $exitCode $reason $versionAfter
  Log "update failed: $reason"
} else {
  Write-Result 'success' $exitCode '' $versionAfter
  Log "update success exe build=$versionAfter"
}
if (Test-Path -LiteralPath $Exe) {
  Start-Process -FilePath $Exe
  Log 'relaunched'
}
''';

/// 让下载线程把进度安全地推回 UI。
class UpdateProgress extends ChangeNotifier {
  double value = 0;
  int received = 0;
  int total = 0;
  String stage = '';
  Object? error;

  void update(double progress, int bytes, int totalBytes) {
    value = progress < 0 ? 0 : progress;
    received = bytes;
    total = totalBytes;
    notifyListeners();
  }

  void setStage(String value) {
    stage = value;
    notifyListeners();
  }
}
