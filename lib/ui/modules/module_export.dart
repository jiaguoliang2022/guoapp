import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../app_language.dart';
import '../../app_updater.dart';
import '../../core_bridge.dart';
import '../../local_resources.dart';
import '../../source_modules.dart';

/// 模块包落盘目录（新包统一落这里，方便用文件管理器拷走、
/// 比对或再安装）：安卓 `/storage/emulated/0/Download/Candy/modules`
/// （与热加载扫描目录一致，见 module_hotload.dart 的
/// androidModuleArchivePath）；PC 为系统 Downloads/Candy/modules
/// （完整磁盘路径），旧落点文档/Candy/modules 热加载一并
/// 扫描、老包不丢（305 双目录）。
Future<Directory> moduleArchiveDirectory() async {
  if (Platform.isAndroid) {
    final directory = Directory('/storage/emulated/0/Download/Candy/modules');
    await directory.create(recursive: true);
    return directory;
  }
  final directory = Directory('${await localResourceRootPath()}/modules');
  await directory.create(recursive: true);
  return directory;
}

/// 保存模块 zip：安卓写入 `/storage/emulated/0/Download/Candy/modules`，
/// 这是公共下载目录，文件管理器和电视文件管理器都能直接看到并删除；
/// PC 写入系统 Downloads/Candy/modules。
Future<String> saveModuleArchive(Uint8List bytes, String name) async {
  if (AppUpdater.supported) {
    try {
      final path = await AppUpdater.saveArchive(bytes, name);
      if (path.isNotEmpty) return path;
    } catch (_) {
      // MediaStore 写不进去时改直写同一个目录（开了「所有文件访问」
      // 就能写）；不再退回别的目录，包不能落在热加载扫不到的地方。
    }
  }
  final directory = await moduleArchiveDirectory();
  final file = File('${directory.path}/$name');
  await file.writeAsBytes(bytes);
  return file.path;
}

/// 把在线仓库里的模块直接下载成 zip，不安装、不覆盖本地版本。
Future<String> downloadModuleArchive(
  AppRepository repository,
  ModuleIndexEntry entry, {
  String indexUrl = '',
}) async {
  final prepared = await repository.prepareModule(
    url: indexUrl,
    indexed: entry.id,
    bundled: entry.bundled,
  );
  final bytes = await repository.modulePackageBytes(prepared.token);
  if (bytes.isEmpty) throw AppFailure(tr('下载到的模块包为空'));
  // 文件名用已校验的模块 id/版本，不用索引原始字段拼路径。
  final name =
      '${prepared.id}-${prepared.version.isEmpty ? 'unknown' : prepared.version}.zip';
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
    final local = _header(name, data.length, crc, local: true);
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
    ..buffer.asByteData().setUint32(12, directory.length, Endian.little)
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

List<int> _binary(String value) => utf8.encode(value);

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
