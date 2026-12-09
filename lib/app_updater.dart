import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show ChangeNotifier, Uint8List, kIsWeb;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'app_language.dart';
import 'core_bridge.dart';

/// 安卓端应用内更新的桥接：下载好的安装包交给系统安装器，
/// 覆盖安装完成后由 UpdateReceiver 尝试把新版本重新拉到前台。
/// 安卓出于安全限制不允许完全静默安装，系统安装确认无法绕过。
class AppUpdater {
  static const _channel = MethodChannel('duanju/updater');

  static bool get supported => !kIsWeb && Platform.isAndroid;

  static Future<bool> canInstall() async =>
      await _channel.invokeMethod<bool>('canInstall') ?? false;

  static Future<void> openInstallPermission() =>
      _channel.invokeMethod<void>('openInstallPermission');

  static Future<String> install(String path) async =>
      await _channel.invokeMethod<String>('installApk', {'path': path}) ?? '';

  static Future<void> restart() async => _channel.invokeMethod<void>('restart');

  /// 安卓走 MediaStore 写入公共下载目录，文件管理器和电视文件管理器都能直接看到、删除。
  static Future<String> saveArchive(Uint8List bytes, String name) async =>
      await _channel.invokeMethod<String>('saveArchive', {
        'name': name,
        'data': base64Encode(bytes),
      }) ??
      '';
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
    '${(await getApplicationCacheDirectory()).path}/updates',
  );
  await directory.create(recursive: true);
  return directory;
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
  final file = File('${directory.path}/$name');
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
      if (base.endsWith('.apk') || base.endsWith('.apk.part')) {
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
