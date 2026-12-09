import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';

import 'module_export.dart';

/// 热加载模块：扫描模块包固定目录，把用户自己放进去的 zip 列出来直接安装。
///
/// 安卓优先按文件路径读取（低版本系统或用户已开启「所有文件访问」）；
/// 没开权限时退回 MediaStore，只能看到本应用自己写进去的那部分包。
/// 桌面端直接扫应用文档目录下的同一个相对路径。
const _channel = MethodChannel('duanju/updater');

class ModuleArchiveFile {
  const ModuleArchiveFile({
    required this.name,
    required this.location,
    this.size = 0,
    this.modified,
  });
  final String name;
  final String location;
  final int size;
  final DateTime? modified;

  String get sizeLabel {
    if (size <= 0) return '—';
    if (size < 1024) return '$size B';
    if (size < 1024 * 1024) return '${(size / 1024).toStringAsFixed(1)} KB';
    return '${(size / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  String get modifiedLabel {
    final time = modified;
    if (time == null) return '';
    String two(int value) => value.toString().padLeft(2, '0');
    return '${time.year}-${two(time.month)}-${two(time.day)} '
        '${two(time.hour)}:${two(time.minute)}';
  }
}

/// path：可按文件路径读写；media：只能读到本应用写入的条目；
/// unsupported：系统版本不支持开启全部文件访问。
Future<String> moduleArchiveAccess() async {
  if (!Platform.isAndroid) return 'path';
  try {
    return await _channel.invokeMethod<String>('moduleArchiveAccess') ??
        'media';
  } catch (_) {
    return 'media';
  }
}

Future<void> openModuleArchiveAccess() async {
  if (!Platform.isAndroid) return;
  await _channel.invokeMethod<String>('openModuleArchiveAccess');
}

Future<List<ModuleArchiveFile>> listModuleArchives() async {
  if (Platform.isAndroid) {
    final rows = await _channel.invokeListMethod<dynamic>('listModuleArchives');
    return [
          for (final row in rows ?? const <dynamic>[])
            if (row is Map)
              ModuleArchiveFile(
                name: row['name'] as String? ?? '',
                location: row['location'] as String? ?? '',
                size: (row['size'] as num?)?.toInt() ?? 0,
                modified: switch ((row['modified'] as num?)?.toInt()) {
                  final value? when value > 0 =>
                    DateTime.fromMillisecondsSinceEpoch(value),
                  _ => null,
                },
              ),
        ]
        .where((file) => file.name.isNotEmpty && file.location.isNotEmpty)
        .toList();
  }
  final directory = await moduleArchiveDirectory();
  if (!directory.existsSync()) return const [];
  final files =
      [
        for (final entity in directory.listSync())
          if (entity is File && entity.path.toLowerCase().endsWith('.zip'))
            ModuleArchiveFile(
              name: entity.uri.pathSegments.last,
              location: entity.path,
              size: entity.lengthSync(),
              modified: entity.lastModifiedSync(),
            ),
      ]..sort((a, b) {
        final left = a.modified, right = b.modified;
        if (left == null) return 1;
        if (right == null) return -1;
        return right.compareTo(left);
      });
  return files;
}

/// 读取模块包内容：安卓的 MediaStore 条目走通道，其余直接读文件。
Future<Uint8List> readModuleArchiveBytes(ModuleArchiveFile file) async {
  if (Platform.isAndroid && file.location.startsWith('content://')) {
    final data = await _channel.invokeMethod<String>('readModuleArchive', {
      'location': file.location,
    });
    if (data == null || data.isEmpty) {
      throw const FormatException('模块包读取失败');
    }
    return Uint8List.fromList(base64Decode(data));
  }
  return File(file.location).readAsBytes();
}
