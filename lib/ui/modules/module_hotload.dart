import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../../local_resources.dart';
import 'module_export.dart';

/// 热加载模块：递归扫描整个 Candy 目录，把用户自己放进去的
/// .zip 模块包列出来直接安装。老用户把包放在 Candy 根目录、
/// modules、py/js 或任意子目录哪一层都能找到；新下载/导出/
/// 整包落盘仍统一进 Candy/modules。只认 .zip 扩展名，无关
/// 文件不扫；是不是真模块包在安装/恢复时按包内容校验。
///
/// 安卓优先按文件路径读取（低版本系统或用户已开启「所有文件访问」）；
/// 没开权限时退回 MediaStore，只能看到本应用自己写进去的那部分包。
/// PC 双目录都扫：Downloads/Candy 与旧落点文档/Candy。
const _channel = MethodChannel('duanju/updater');

class ModuleArchiveFile {
  const ModuleArchiveFile({
    required this.name,
    required this.location,
    this.relativePath = '',
    this.size = 0,
    this.modified,
  });
  final String name;
  final String location;

  /// 相对 Candy 根目录（安卓 `Download/Candy`）的路径，正斜杠
  /// 分隔，如 `modules/包.zip`、`包.zip`（根层老包）、
  /// `py/包.zip`。同一文件被路径扫描与 MediaStore 各看到一次
  /// 时靠它去重；同名包放在不同层级靠它区分，不能只按
  /// 文件名+大小去重误杀。路径与 MediaStore 两路口径一致。
  final String relativePath;
  final int size;
  final DateTime? modified;

  /// 是否直接放在 Candy 根目录（老包常见放法）。
  bool get inCandyRoot =>
      relativePath.isNotEmpty && !relativePath.contains('/');

  /// 所在子目录（相对 Candy 根目录，如 `modules`、`py`），
  /// Candy 根层的包为空（列表里单独标注）。同名包靠它区分层级。
  String get directoryLabel {
    final slash = relativePath.lastIndexOf('/');
    return slash < 0 ? '' : relativePath.substring(0, slash);
  }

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

/// 热加载扫描整个 Candy 目录递归找 .zip（安卓
/// `/storage/emulated/0/Download/Candy`；PC 的 Downloads/Candy
/// 与旧落点文档/Candy 双目录），老包放哪层都能找到。
/// 新下载/导出/整包落盘统一进主目录 Candy/modules，
/// 界面显示完整磁盘路径。
/// 自定义路径、应用外部兜底目录都不扫描。[installedPath] 是
/// 已安装模块的应用内部目录，只供对比对话框说明，不是扫描
/// 目录、不在热加载页签显示。
class ModuleDirectories {
  const ModuleDirectories({
    required this.archivePath,
    required this.installedPath,
    this.scanPaths = const [],
  });

  /// 模块包统一落盘目录 Candy/modules（界面显示的主目录
  /// 完整磁盘路径；扫描范围是整个 Candy 目录，不止这里）。
  final String archivePath;

  /// 全部扫描的 Candy 目录（完整路径，主目录在前）：
  /// PC 含旧落点文档/Candy，界面明示双目录都扫。
  final List<String> scanPaths;

  /// 已安装模块的应用内部目录（不是 zip，热加载不扫描这里）。
  final String installedPath;
}

/// 安卓唯一的模块包落盘目录，与原生 saveArchive 一致；
/// listModuleArchives 扫描其上一层起的整个 Candy 目录。
const androidModuleArchivePath = '/storage/emulated/0/Download/Candy/modules';

Future<ModuleDirectories> moduleDirectories() async {
  final support = await getApplicationSupportDirectory();
  final roots = await localResourceRootPaths();
  return ModuleDirectories(
    archivePath: Platform.isAndroid
        ? androidModuleArchivePath
        : (await moduleArchiveDirectory()).path,
    installedPath: '${support.path}/modules',
    scanPaths: roots,
  );
}

/// 合并扫到的模块包：同一文件被两个入口看到（公共目录路径 +
/// MediaStore）只留一份，靠相对 Candy 根目录的路径去重；
/// 同名同大小但在不同层级（根层/modules/py/js/子目录）是
/// 不同文件，都保留。按修改时间倒序。
List<ModuleArchiveFile> mergeModuleArchives(
  Iterable<ModuleArchiveFile> files, {
  // 双目录扫描时同名相对路径在两个目录是两个真实文件，
  // 按完整路径去重都保留（列表显示完整路径区分）；安卓
  // 路径+MediaStore 两路看到同一文件才按相对路径去重。
  bool dedupeByLocation = false,
}) {
  final seen = <String>{};
  final merged = <ModuleArchiveFile>[];
  for (final file in files) {
    if (file.name.isEmpty || file.location.isEmpty) continue;
    // macOS 拷贝/解压留下的 AppleDouble 影子文件（._包.zip、
    // __MACOSX/._包.zip）不是模块包，列出来点安装恒失败。
    if (file.name.startsWith('._') ||
        file.relativePath.split('/').contains('__MACOSX')) {
      continue;
    }
    final key = dedupeByLocation || file.relativePath.isEmpty
        ? 'loc:${file.location}'
        : 'rel:${file.relativePath}';
    if (!seen.add(key)) continue;
    merged.add(file);
  }
  merged.sort((a, b) {
    final left = a.modified, right = b.modified;
    if (left != null && right != null && left != right) {
      return right.compareTo(left);
    }
    if (left == null && right != null) return 1;
    if (left != null && right == null) return -1;
    return a.relativePath.compareTo(b.relativePath);
  });
  return merged;
}

/// 热加载扫描的子目录层级上限：Candy 根目录下最多 5 层子目录
/// 里的包（`modules/a/b/c/d/包.zip` 是 5 层，与旧口径 modules
/// 下 4 层等深，不回归；连文件夹拷入的整包更浅）。与安卓原生
/// walkTopDown maxDepth(6)（根算第 0 层、包文件第 6 层）及
/// MediaStore 相对路径层数口径一致。限深同时防符号链接环把
/// 扫描拖进无限递归。
const moduleArchiveMaxSubdirectoryDepth = 5;

/// 扫描文件数上限：扫描目录被塞进海量 zip 时不把列表撑爆。
const _moduleArchiveMaxFiles = 5000;

/// 递归扫描整个 Candy 目录（含 modules/py/js 等全部子目录）
/// 里的 .zip 模块包，相对路径以 Candy 根目录为基准。只认
/// .zip 扩展名，无关文件不扫；py/js 里的 zip 若是模块包也算，
/// 内容真伪在安装/恢复时校验。隐藏目录跳过，不跟随目录符号
/// 链接（防环），单个子目录不可读只跳过它，不让整个扫描
/// 失败；指向 zip 文件的符号链接照常列出。
List<ModuleArchiveFile> scanCandyArchives(Directory candyDirectory) {
  if (!candyDirectory.existsSync()) return const [];
  final found = <ModuleArchiveFile>[];
  // 栈里是（目录，相对 Candy 根目录的路径，子目录深度）。
  final stack = <(Directory, String, int)>[(candyDirectory, '', 0)];
  while (stack.isNotEmpty && found.length < _moduleArchiveMaxFiles) {
    final (current, prefix, depth) = stack.removeLast();
    final List<FileSystemEntity> entities;
    try {
      entities = current.listSync(followLinks: false);
    } catch (_) {
      continue;
    }
    for (final entity in entities) {
      final name = entity.path
          .split(Platform.pathSeparator)
          .where((part) => part.isNotEmpty)
          .last;
      final relative = prefix.isEmpty ? name : '$prefix/$name';
      if (entity is Directory) {
        if (name.startsWith('.') || name == '__MACOSX') continue;
        if (depth < moduleArchiveMaxSubdirectoryDepth) {
          stack.add((entity, relative, depth + 1));
        }
        continue;
      }
      final lowerName = name.toLowerCase();
      if (!(lowerName.endsWith('.zip') || lowerName.endsWith('.idjplugin')) ||
          name.startsWith('._')) {
        continue;
      }
      final isFile =
          entity is File ||
          (entity is Link &&
              FileSystemEntity.typeSync(entity.path) ==
                  FileSystemEntityType.file);
      if (!isFile) continue;
      final archive = _archiveFile(entity, name, relative);
      if (archive != null) found.add(archive);
      if (found.length >= _moduleArchiveMaxFiles) break;
    }
  }
  return found;
}

ModuleArchiveFile? _archiveFile(
  FileSystemEntity entity,
  String name,
  String relative,
) {
  try {
    final file = File(entity.path);
    return ModuleArchiveFile(
      name: name,
      location: entity.path,
      relativePath: relative,
      size: file.lengthSync(),
      modified: file.lastModifiedSync(),
    );
  } catch (_) {
    // 扫描途中被删/不可读的包跳过，不拖垮整个列表。
    return null;
  }
}

/// 桌面端完整扫描：以 modules 的上一层 Candy 根目录为基准
/// 递归全扫，合并去重（相对 Candy 路径）。落盘目录仍是
/// modules，这里只是扫描口径放宽到整个 Candy。
List<ModuleArchiveFile> scanModuleArchives(Directory modulesDirectory) {
  return mergeModuleArchives(scanCandyArchives(modulesDirectory.parent));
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
    // 递归扫整个 /storage/emulated/0/Download/Candy（原生通道
    // 口径，相对路径以 Candy 为基准）；落盘仍统一 modules。
    final rows = await _channel.invokeListMethod<dynamic>('listModuleArchives');
    return mergeModuleArchives([
      for (final row in rows ?? const <dynamic>[])
        if (row is Map)
          ModuleArchiveFile(
            name: row['name'] as String? ?? '',
            location: row['location'] as String? ?? '',
            relativePath: row['relative'] as String? ?? '',
            size: (row['size'] as num?)?.toInt() ?? 0,
            modified: switch ((row['modified'] as num?)?.toInt()) {
              final value? when value > 0 =>
                DateTime.fromMillisecondsSinceEpoch(value),
              _ => null,
            },
          ),
    ]);
  }
  // PC 双目录：Downloads/Candy + 旧落点文档/Candy 都扫，
  // 老模块包不因改落点消失；同名包两份都列（完整路径区分）。
  final roots = await localResourceRootPaths();
  return mergeModuleArchives([
    for (final root in roots) ...scanCandyArchives(Directory(root)),
  ], dedupeByLocation: true);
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

/// 删除一个模块包文件（扫描目录里的 zip 本身，
/// 不影响已安装的模块）。MediaStore 条目走原生通道删除。
Future<void> deleteModuleArchive(ModuleArchiveFile file) async {
  if (Platform.isAndroid) {
    final done = await _channel.invokeMethod<bool>('deleteModuleArchive', {
      'location': file.location,
    });
    if (done == true) return;
    throw const FormatException('模块包删除失败');
  }
  await File(file.location).delete();
}
