import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
      await _channel.invokeMethod<String>('installApk', {'path': path}) ??
      '';

  static Future<void> restart() async =>
      _channel.invokeMethod<void>('restart');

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

/// 下载安装包到缓存目录，onProgress 回调 0~1（无法拿到总长度时回调 -1）。
Future<File> downloadUpdatePackage(
  String url,
  void Function(double progress, int received, int total) onProgress, {
  String name = 'candy-update.apk',
}) async {
  if (url.isEmpty) throw AppFailure(tr('这个版本没有提供安装包下载地址'));
  final directory = Directory(
    '${(await getApplicationCacheDirectory()).path}/updates',
  );
  await directory.create(recursive: true);
  final file = File('${directory.path}/$name');
  if (await file.exists()) await file.delete();

  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  try {
    final request = await client.getUrl(Uri.parse(url));
    request.headers.set('User-Agent', 'CandyUpdater');
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      throw AppFailure(tr('下载安装包失败：HTTP {0}', [response.statusCode]));
    }
    final total = response.contentLength;
    var received = 0;
    final sink = file.openWrite();
    try {
      await for (final chunk in response) {
        sink.add(chunk);
        received += chunk.length;
        onProgress(total > 0 ? received / total : -1, received, total);
      }
    } finally {
      await sink.close();
    }
    if (received == 0) throw AppFailure(tr('下载到的安装包为空'));
    return file;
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
