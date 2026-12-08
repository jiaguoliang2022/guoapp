import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../app_language.dart';
import '../../app_updater.dart';
import '../../core_bridge.dart';
import '../../source_modules.dart';

/// 模块包统一落在设备的固定目录，方便用文件管理器拷走、比对或再安装。
/// 安卓优先写到公共存储的 Candy/modules，没有权限时退回应用外部目录，
/// 桌面端放在应用文档目录，都不需要额外申请敏感权限。
Future<Directory> moduleArchiveDirectory() async {
  // 安卓正常走 MediaStore 的公共下载目录（见 saveModuleArchive），
  // 这里只作为桌面端和保存失败时的兜底位置。
  if (Platform.isAndroid) {
    final external = await getExternalStorageDirectory();
    if (external != null) {
      final directory = Directory('${external.path}/Candy/modules');
      await directory.create(recursive: true);
      return directory;
    }
  }
  final documents = await getApplicationDocumentsDirectory();
  final directory = Directory('${documents.path}/Candy/modules');
  await directory.create(recursive: true);
  return directory;
}

/// 保存模块 zip：安卓写入 `/storage/emulated/0/Download/Candy/modules`，
/// 这是公共下载目录，文件管理器和电视文件管理器都能直接看到并删除；
/// 其它平台写入应用文档目录。
Future<String> saveModuleArchive(Uint8List bytes, String name) async {
  if (AppUpdater.supported) {
    final path = await AppUpdater.saveArchive(bytes, name);
    if (path.isNotEmpty) return path;
  }
  final directory = await moduleArchiveDirectory();
  final file = File('${directory.path}/$name');
  await file.writeAsBytes(bytes);
  return file.path;
}

/// 导出已安装（或随包内置）的模块，生成可直接再次安装的 zip。
Future<String> exportModuleArchive(
  AppRepository repository,
  SourceModule module,
) async {
  final code = await repository.moduleCode(module.id);
  if (code.manifest.isEmpty || code.code.isEmpty) {
    throw AppFailure(tr('模块文件不完整，无法导出'));
  }
  final name =
      '${code.id}-${code.version.isEmpty ? 'unknown' : code.version}.zip';
  return saveModuleArchive(
    buildStoreZip({
      'manifest.json': Uint8List.fromList(code.manifest.codeUnits),
      'main.js': Uint8List.fromList(code.code.codeUnits),
    }),
    name,
  );
}

/// 把在线仓库里的模块直接下载成 zip，不安装、不覆盖本地版本。
Future<String> downloadModuleArchive(
  AppRepository repository,
  ModuleIndexEntry entry,
) async {
  final prepared = await repository.prepareModule(
    indexed: entry.id,
    bundled: entry.bundled,
  );
  final bytes = await repository.modulePackageBytes(prepared.token);
  if (bytes.isEmpty) throw AppFailure(tr('下载到的模块包为空'));
  final name =
      '${entry.id}-${entry.version.isEmpty ? 'unknown' : entry.version}.zip';
  return saveModuleArchive(Uint8List.fromList(bytes), name);
}

/// 生成不压缩的 zip（store 模式）。模块包只有两个小文本文件，
/// 不压缩也能被 Go 侧的 zip 读取器正常安装，省掉一个第三方依赖。
Uint8List buildStoreZip(Map<String, Uint8List> files) {
  final output = BytesBuilder(copy: false);
  final central = BytesBuilder(copy: false);
  var offset = 0;
  for (final entry in files.entries) {
    final name = entry.key;
    final data = entry.value;
    final crc = _crc32(data, 0, data.length);
    final local = _header(
      name,
      data.length,
      crc,
      local: true,
    );
    output
      ..add(local)
      ..add(data);
    central.add(_header(name, data.length, crc, local: false, offset: offset));
    offset += local.length + data.length;
  }
  final directory = central.toBytes();
  final end = Uint8List(22)
    ..buffer.asByteData().setUint32(0, 0x06054b50, Endian.little)
    ..buffer.asByteData().setUint16(8, files.length, Endian.little)
    ..buffer.asByteData().setUint16(10, files.length, Endian.little)
    ..buffer.asByteData().setUint32(
      12,
      directory.length,
      Endian.little,
    )
    ..buffer.asByteData().setUint32(16, offset, Endian.little);
  output
    ..add(directory)
    ..add(end);
  return output.toBytes();
}

Uint8List _header(
  String name,
  int size,
  int crc, {
  required bool local,
  int offset = 0,
}) {
  final nameBytes = _binary(name);
  final bytes = Uint8List(local ? 30 : 46);
  final data = bytes.buffer.asByteData();
  if (local) {
    data.setUint32(0, 0x04034b50, Endian.little);
    data.setUint16(4, 10, Endian.little);
    data.setUint16(6, 0, Endian.little);
    data.setUint16(8, 0, Endian.little);
    data.setUint16(10, 0, Endian.little);
    data.setUint16(12, 0x21, Endian.little);
    data.setUint32(14, crc, Endian.little);
    data.setUint32(18, size, Endian.little);
    data.setUint32(22, size, Endian.little);
    data.setUint16(26, nameBytes.length, Endian.little);
    data.setUint16(28, 0, Endian.little);
  } else {
    data.setUint32(0, 0x02014b50, Endian.little);
    data.setUint16(4, 20, Endian.little);
    data.setUint16(6, 10, Endian.little);
    data.setUint16(8, 0, Endian.little);
    data.setUint16(10, 0, Endian.little);
    data.setUint16(12, 0, Endian.little);
    data.setUint16(14, 0x21, Endian.little);
    data.setUint32(16, crc, Endian.little);
    data.setUint32(20, size, Endian.little);
    data.setUint32(24, size, Endian.little);
    data.setUint16(28, nameBytes.length, Endian.little);
    data.setUint16(30, 0, Endian.little);
    data.setUint16(32, 0, Endian.little);
    data.setUint16(34, 0, Endian.little);
    data.setUint16(36, 0, Endian.little);
    data.setUint32(38, 0, Endian.little);
    data.setUint32(42, offset, Endian.little);
  }
  return Uint8List.fromList([...bytes, ...nameBytes]);
}

List<int> _binary(String value) => value.codeUnits;

int _crc32(Uint8List data, int start, int length) {
  var crc = 0xffffffff;
  for (var index = start; index < start + length; index++) {
    crc ^= data[index];
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xedb88320 : crc >> 1;
    }
  }
  return crc ^ 0xffffffff;
}

/// 供调试用：把模块内容行数算出来，导出时顺带报告规模。
String moduleSizeHint(ModuleCode code) => tr(
  '清单 {0} 字符，脚本 {1} 字符',
  [code.manifest.length, code.code.length],
);

/// 只是一个编译期开关，方便在测试里跳过真实写盘。
@visibleForTesting
bool moduleExportDisabled = false;
