import 'dart:io';

import 'package:path/path.dart' as path_lib;

/// 本地 config.json 相对路径口径（Dart 与 Go 核心 module_catvod.go
/// 同规则，改一处须同步另一处）：
///
/// - 基准是 config.json 所在目录，不要求写绝对路径/完整 URL：
///   `./py/甲.py`、`py/甲.py`、`甲.py`、`py\甲.py`（反斜杠归一）
///   都按基准目录解析；config 在子目录时 `../modules/包.zip`、
///   `../js/乙.js` 同样按基准解析。
/// - 允许范围防路径穿越：config 位于 Candy 目录内（路径含
///   `Candy` 段）时，解析结果必须仍在 Candy 根目录内，
///   `Candy/config.json` 里写 `../` 逃出 Candy 一律拒绝；
///   config 不在 Candy（用户显式导入的本地包）时，允许范围是
///   config 所在目录的上一级（本地包常见 config 在子目录、
///   引用同包上级的 py/modules），`../../` 逃出拒绝。
///   绝对路径/file:// 引用同样须落在允许范围内。
/// - 符号链接按真实路径再校验一遍，链接指向范围外同样拒绝。
/// - 相对路径文件不存在给中文明确提示（原引用 + 解析后路径），
///   不让用户对着英文 ENOENT 猜。

/// 相对引用解析结果。
class LocalConfigRef {
  const LocalConfigRef({
    required this.reference,
    required this.resolvedPath,
    required this.allowedRoot,
    required this.withinAllowedRoot,
    required this.exists,
  });

  /// config 里写的原引用（trim 后）。
  final String reference;

  /// 按 config 所在目录解析出的绝对文件路径（已归一 . / ..）。
  final String resolvedPath;

  /// 允许范围根目录（Candy 根或 config 目录的上一级）。
  final String allowedRoot;
  final bool withinAllowedRoot;
  final bool exists;

  bool get ok => withinAllowedRoot && exists;

  /// 中文明确提示：逃出范围 / 文件不存在；正常时为空。
  String get problem {
    if (!withinAllowedRoot) {
      return '相对路径「$reference」解析到 $resolvedPath，'
          '超出了允许范围 $allowedRoot，已拒绝；'
          '请把文件放进该目录内并改用相对路径引用';
    }
    if (!exists) {
      return '相对路径文件不存在：「$reference」'
          '（已按配置文件所在目录解析为 $resolvedPath），'
          '请检查文件是否已放进对应目录、文件名是否写对';
    }
    return '';
  }
}

bool _isWindowsPath(String value) => RegExp(r'^[A-Za-z]:[\\/]').hasMatch(value);

/// 引用是否为本地相对/绝对路径形态（非 http(s) 等远程地址）。
/// file 方案大小写不敏感（FILE://、File:/ 同样是本地文件，
/// URL 方案本就不分大小写，旧口径只认小写 file:// 会把
/// 这类 api 当远程地址拒绝）。
bool isLocalConfigReference(String reference) {
  final text = reference.trim();
  if (text.isEmpty) return false;
  if (text.toLowerCase().startsWith('file:')) return true;
  if (text.contains('://')) return false;
  if (text.startsWith('//')) return false;
  return true;
}

/// file: 地址转本机路径：方案大小写、file:/ 单斜杠、路径里
/// 未编码的空格/中文都认；解析不了返回 null。
String? localFileUriPath(String address) {
  final text = address.trim();
  if (!text.toLowerCase().startsWith('file:')) return null;
  // 未编码空格会让 Uri.parse 直接抛错，先编码再解析；
  // 已编码的 %20 不动，不双重编码。
  final encoded = text.replaceAll(' ', '%20');
  final uri = Uri.tryParse(encoded);
  if (uri == null) return null;
  try {
    return uri.toFilePath();
  } catch (_) {
    return null;
  }
}

/// config 文件的允许范围根目录：最近的 Candy 祖先目录；
/// 不在 Candy 内时为 config 所在目录的上一级。
String localConfigAllowedRoot(String configPath) {
  final directory = path_lib.dirname(path_lib.absolute(configPath));
  var current = directory;
  while (true) {
    if (path_lib.basename(current) == 'Candy') return current;
    final parent = path_lib.dirname(current);
    if (parent == current) break;
    current = parent;
  }
  return path_lib.dirname(directory);
}

bool _isWithin(String root, String target) {
  if (path_lib.equals(root, target)) return true;
  if (path_lib.isWithin(root, target)) return true;
  // Windows 路径大小写不敏感，path 包按宿主平台口径比；
  // 引用里盘符/目录大小写写错时再按小写兜底比一次。
  if (Platform.isWindows || _isWindowsPath(root)) {
    final lowerRoot = root.replaceAll('\\', '/').toLowerCase();
    final lowerTarget = target.replaceAll('\\', '/').toLowerCase();
    return lowerTarget == lowerRoot || lowerTarget.startsWith('$lowerRoot/');
  }
  return false;
}

String _decodeSegment(String segment) {
  if (!segment.contains('%')) return segment;
  try {
    return Uri.decodeComponent(segment);
  } catch (_) {
    return segment;
  }
}

/// 把 config 里的引用（相对/绝对/file://）解析成本机路径并校验
/// 允许范围与存在性。远程 http(s) 引用不走这里（返回 null）。
LocalConfigRef? resolveLocalConfigReference(
  String configPath,
  String reference,
) {
  final text = reference.trim();
  if (!isLocalConfigReference(text)) return null;
  final configAbsolute = path_lib.absolute(configPath);
  final configDirectory = path_lib.dirname(configAbsolute);
  final allowedRoot = localConfigAllowedRoot(configAbsolute);

  // 查询串/锚点不属于文件路径（./py/甲.py?v=1 仍是那个文件）。
  var refPath = text.split('?').first.split('#').first;
  String resolved;
  if (refPath.toLowerCase().startsWith('file:')) {
    final filePath = localFileUriPath(refPath);
    if (filePath == null) return null;
    resolved = filePath;
  } else {
    // 反斜杠相对路径（py\甲.py、..\modules\包.zip）归一为正斜杠，
    // 与 Go 侧 resolveCatvodRelative 同口径；盘符绝对路径保留。
    if (!_isWindowsPath(refPath)) {
      refPath = refPath.replaceAll('\\', '/');
    }
    refPath = refPath.split('/').map(_decodeSegment).join('/');
    if (path_lib.isAbsolute(refPath) || _isWindowsPath(refPath)) {
      resolved = path_lib.normalize(refPath);
    } else {
      resolved = path_lib.normalize(path_lib.join(configDirectory, refPath));
    }
  }
  resolved = path_lib.normalize(resolved);

  var within = _isWithin(allowedRoot, resolved);
  var exists = File(resolved).existsSync();
  if (within && exists) {
    // 符号链接真实路径再校验：Candy/py 里放指向目录外的链接
    // 不能借相对引用把范围外文件读进来。
    try {
      final realRoot = Directory(allowedRoot).resolveSymbolicLinksSync();
      final realTarget = File(resolved).resolveSymbolicLinksSync();
      within = _isWithin(realRoot, realTarget);
    } catch (_) {
      exists = false;
    }
  }
  return LocalConfigRef(
    reference: text,
    resolvedPath: resolved,
    allowedRoot: allowedRoot,
    withinAllowedRoot: within,
    exists: exists,
  );
}

/// 影视配置输入框的本地路径识别：绝对路径/file:///./ ../ 之外，
/// 裸相对路径（`config.json`、`py/config.json`，以 Candy 目录
/// 为基准）也认本地文件，不再被当粘贴 JSON。文件名带空格/
/// 括号（`我的 配置.json`、`config (1).json`）同样是本地文件，
/// 旧口径见空格就当粘贴 JSON、载入恒报配置无效；粘贴 JSON
/// 以 { 或 [ 开头、多行或带花括号引号，仍不认本地。
bool isLocalConfigInput(String input) {
  final text = input.trim();
  if (text.isEmpty ||
      (text.contains('://') && !text.toLowerCase().startsWith('file:'))) {
    return false;
  }
  if (text.toLowerCase().startsWith('file:') ||
      text.startsWith('/') ||
      text.startsWith('./') ||
      text.startsWith('../') ||
      text.startsWith(r'.\') ||
      text.startsWith(r'..\') ||
      _isWindowsPath(text)) {
    return true;
  }
  if (text.startsWith('{') ||
      text.startsWith('[') ||
      text.contains(RegExp(r'[\r\n{}"]'))) {
    return false;
  }
  final lower = text.replaceAll('\\', '/').toLowerCase();
  return lower.endsWith('.json') || lower.endsWith('.txt');
}

/// 输入框相对路径以 Candy 目录为基准解析成绝对路径（应用进程
/// 工作目录无意义，不能拿它当基准）：`config.json` →
/// `Candy/config.json`，`./py/配置.json` → `Candy/py/配置.json`。
/// 绝对路径/file:// 原样返回；解析后逃出 Candy（如
/// `../config.json`）返回 null，由调用方给中文提示。
String? resolveLocalConfigInput(
  String input,
  String candyRootPath, {
  List<String> rootPaths = const [],
}) {
  final text = input.trim();
  if (text.toLowerCase().startsWith('file:')) {
    // file:// 地址归一成本机路径再交给核心：带未编码空格/
    // 中文的 file 地址核心 url.Parse 直接报错、误判非本地。
    return localFileUriPath(text) ?? text;
  }
  if (text.startsWith('/') || _isWindowsPath(text)) {
    return text;
  }
  final normalized = text.replaceAll('\\', '/');
  final resolved = path_lib.normalize(
    path_lib.join(path_lib.absolute(candyRootPath), normalized),
  );
  if (!_isWithin(path_lib.absolute(candyRootPath), resolved)) return null;
  if (File(resolved).existsSync()) return resolved;
  // PC 双目录：相对路径在主目录不存在时到其余实际扫描
  // 目录找（调用方传 localResourceRootPaths，305 P1-3）。
  // 不再按父目录猜 Documents/Downloads 兄弟目录：mac
  // 沙盒容器与 Win 文件夹重定向下两者不是兄弟，猜错会
  // 找不到旧 config 或载到无关文件。
  for (final candidate in rootPaths) {
    final alternateRoot = path_lib.absolute(candidate);
    if (path_lib.equals(alternateRoot, path_lib.absolute(candyRootPath))) {
      continue;
    }
    final alternate = path_lib.normalize(
      path_lib.join(alternateRoot, normalized),
    );
    if (_isWithin(alternateRoot, alternate) && File(alternate).existsSync()) {
      return alternate;
    }
  }
  return resolved;
}
