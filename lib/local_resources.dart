import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path_lib;
import 'package:path_provider/path_provider.dart';

import 'android_spiders.dart';
import 'app_language.dart';
import 'catvod_configs.dart';
import 'core_bridge.dart';
import 'diary_service.dart';
import 'local_loopback.dart';
import 'local_store.dart';
import 'smart_load.dart';
import 'source_modules.dart';
import 'ui/modules/module_install.dart';

export 'local_loopback.dart'
    show
        currentLocalConfigUrl,
        freshLocalResourceUrl,
        isLocalConfigUrl,
        isLocalResourceUrl,
        localConfigUrl,
        localConfigUrlForPort,
        stripLocalResourceToken;

/// 本地资源：影视配置的默认本地接口。
///
/// Candy 目录下分三个文件夹：`modules/` 放压缩模块包、
/// `py/` 放 Python 爬虫、`js/` 放 JS 爬虫（安卓
/// `/storage/emulated/0/Download/Candy/{modules,py,js}`），
/// 这里扫描两目录生成 FongMi 配置，经本机回环服务
/// `http://127.0.0.1:9979/local/config.json` 提供，影视配置页
/// 点「本地资源」即重新扫描生成并载入这个地址（启动时同样），
/// 新放进去的爬虫热加载进来、删掉的随之消失。脚本 api 写
/// 相对路径（`./py/甲.py`，以 config.json 所在目录即 Candy
/// 根目录为基准，口径见 local_config_paths.dart）：落盘的
/// Candy/config.json 与回环服务下发的 config 同一份相对
/// 口径，前者可直接当本地文件导入、整夹搬走仍可用，后者
/// 相对 api 另带回环令牌（解析后不继承 config 的查询串）。
/// 安装走与接口导入相同的 prepareCatvod 链，同目录依赖
/// 文件也在原地可达。
const _androidCandyPath = '/storage/emulated/0/Download/Candy';

class LocalResourceScan {
  const LocalResourceScan({
    required this.rootPath,
    required this.sites,
    this.configs = const [],
    this.readable = true,
    this.scanError = false,
    this.rootPaths = const [],
    this._configUrl,
  });

  /// 主目录（新文件落点）：PC 为系统 Downloads/Candy，
  /// 安卓/TV 为 Download/Candy，显示完整磁盘路径。
  final String rootPath;

  /// 全部扫描目录（主目录在前）：PC 另含旧落点
  /// 文档/Candy，老文件不丢、双目录都扫（305 P1）；
  /// 手机/TV 只有主目录一个。空时按 [rootPath] 单目录。
  final List<String> rootPaths;

  List<String> get effectiveRootPaths =>
      rootPaths.isEmpty ? [rootPath] : rootPaths;
  final List<SmartLoadSite> sites;

  /// Candy 根与 py/js 目录（大小写变体都算）是否确实可读。
  /// 扫描为空有两种：文件真删空了（可读）与没权限/目录
  /// 不可读（扫不到）。前者标记残留本地站失效，后者不清
  /// 站，靠这个字段区分，见 [confirmedEmpty]。
  final bool readable;

  /// 扫描不完整：有子目录读不了/超限截断/候选文件读失败
  /// （见 SmartLoadScan.scanError）。此时 sites 可能漏站，
  /// 禁止删空标记失效、禁止清理未扫到的已装站、禁止用
  /// 不完整列表覆盖落盘 config——单目录不可读不能误卸
  /// 全部本地站。
  final bool scanError;

  /// 目录可读、扫描完整且一个站点都没有：确认删空，
  /// 可以把残留本地站标记失效。
  bool get confirmedEmpty => readable && !scanError && sites.isEmpty;

  /// 热加载扫描到的用户 config（带 sites 的 JSON），
  /// 相对引用以各自所在目录为基准。
  final List<CandyConfigFile> configs;
  final String? _configUrl;

  /// 回环服务实际地址（带令牌）：默认 9979，被占顺延后是实际端口。
  String get configUrl =>
      _configUrl ?? localConfigUrlForPort(LocalResourceServer.port);

  int get pythonCount => sites.where((site) => site.isPython).length;
  int get jsCount => sites.length - pythonCount;
}

/// Candy 扫描目录（主目录在前）：
/// - 安卓/TV：固定公共目录 Download/Candy（与本地资源、
///   备份、模块统一口径，不变）；
/// - PC（Windows/macOS/Linux）：主目录系统
///   Downloads/Candy（完整磁盘路径，新文件落这里），
///   旧落点文档/Candy 一并扫描，老爬虫/模块/config/
///   备份不丢；同名相对路径主目录优先；
/// - iOS：应用文档目录 Candy（无系统下载目录概念）。
/// 下分 modules（压缩模块）/py/js 三文件夹。
Future<List<String>> localResourceRootPaths() async {
  if (Platform.isAndroid) return const [_androidCandyPath];
  final documents = await getApplicationDocumentsDirectory();
  final legacy = '${documents.path}/Candy';
  if (!Platform.isWindows && !Platform.isMacOS && !Platform.isLinux) {
    return [legacy];
  }
  Directory? downloads;
  try {
    downloads = await getDownloadsDirectory();
  } catch (_) {
    downloads = null;
  }
  if (downloads == null) return [legacy];
  final primary = '${downloads.path}/Candy';
  return primary == legacy ? [primary] : [primary, legacy];
}

/// Candy 主目录（新文件落点与界面显示的完整路径）。
Future<String> localResourceRootPath() async =>
    (await localResourceRootPaths()).first;

/// 创建 Candy 三文件夹（modules/py/js），启动/刷新时调用，
/// 安装后首次启动即建好，方便用户直接放文件。
Future<void> ensureCandyDirectories(String rootPath) async {
  bool missing() => [
    'modules',
    'py',
    'js',
  ].any((name) => !Directory('$rootPath/$name').existsSync());
  for (final name in ['modules', 'py', 'js']) {
    try {
      await Directory('$rootPath/$name').create(recursive: true);
    } catch (_) {}
  }
  if (!missing()) return;
  // 安卓没给「全部文件访问」时直接建公共 Download/Candy 子目录
  // 会被系统拒（此前静默吞掉，py/js 文件夹一直没建出来）：
  // 走原生 MediaStore 在 Download/Candy/{modules,py,js} 落占位
  // 文件把目录建出来，不需要全部文件权限。
  if (Platform.isAndroid) {
    try {
      await const MethodChannel(
        'duanju/updater',
      ).invokeMethod<void>('ensureCandyDirectories');
    } catch (_) {}
  }
  if (missing()) {
    DiaryService.add(
      '[Local] Candy 三文件夹创建失败（$rootPath）：'
      '请在系统设置里给糖果开「全部文件访问」',
    );
  }
}

/// 旧版 py/js 在 modules/ 下，迁到 Candy/py、 Candy/js：
/// 逐文件移动、同名不覆盖，迁完删空旧目录。
void migrateLegacyLocalResourceDirs(String rootPath) {
  for (final name in ['py', 'js']) {
    final legacy = Directory('$rootPath/modules/$name');
    if (!legacy.existsSync()) continue;
    try {
      for (final entity in legacy.listSync(recursive: true)) {
        if (entity is! File) continue;
        final relative = entity.path.substring(legacy.path.length + 1);
        final target = File('$rootPath/$name/$relative');
        if (target.existsSync()) continue;
        target.parent.createSync(recursive: true);
        entity.renameSync(target.path);
      }
      if (legacy.listSync(recursive: true).whereType<File>().isEmpty) {
        legacy.deleteSync(recursive: true);
      }
    } catch (_) {}
  }
}

/// 只认 py/ 下的 .py 与 js/ 下的 .js（子目录递归），其余位置的
/// 脚本不算本地资源，避免模块包解压残留被误扫成站点。
/// 目录名大小写不敏感：用户建的 Py/JS 目录同样认，相对
/// 路径保留原大小写（回环服务/落盘 config 按原名找文件）。
List<SmartLoadSite> scanLocalResourceSites(Directory root) =>
    scanLocalResourceSitesDetailed(root).sites;

/// 同 [scanLocalResourceSites]，另带 scanError（扫描是否完整）。
SmartLoadScan scanLocalResourceSitesDetailed(Directory root) {
  final scan = scanSmartLoadDirectoryDetailed(root);
  return SmartLoadScan([
    for (final site in scan.sites)
      if ((site.isPython &&
              site.relativePath.split('/').first.toLowerCase() == 'py') ||
          (!site.isPython &&
              site.relativePath.split('/').first.toLowerCase() == 'js'))
        site,
  ], scanError: scan.scanError);
}

/// Candy 根与 py/js 目录是否确实可读：根目录能列、存在的
/// py/js（大小写变体）是目录且能列，才算可读。根不存在/
/// 列不出来、py/js 是文件或链接，一律不可读——扫描为空
/// 时据此不清站（没给全部文件访问时扫不到文件，不能把
/// 已装本地站误卸）。py/js 目录不存在但根可读，说明目录
/// 被整体删掉，同样是确认删空。深层子目录不可读由扫描
/// 的 scanError 兜底，这里不再整树递归列一遍。
bool localResourceDirectoriesReadable(Directory root) {
  final List<FileSystemEntity> entries;
  try {
    if (!root.existsSync()) return false;
    entries = root.listSync(followLinks: false);
  } catch (_) {
    return false;
  }
  for (final entity in entries) {
    final name = entity.path
        .split(Platform.pathSeparator)
        .where((part) => part.isNotEmpty)
        .last
        .toLowerCase();
    if (name != 'py' && name != 'js') continue;
    if (entity is! Directory) return false;
    try {
      entity.listSync(followLinks: false);
    } catch (_) {
      return false;
    }
  }
  return true;
}

/// 已装站是否来自 Candy 本地资源：configUrl 是回环本地
/// config，或 Candy 目录内的本地 config 文件。远程接口站
/// 与普通模块不算，删空本地文件时不动它们。
bool isLocalResourceModule(
  SourceModule module,
  String rootPath, {
  List<String> rootPaths = const [],
}) {
  if (!module.isCatvod) return false;
  if (isLocalConfigUrl(module.configUrl)) return true;
  final configPath = androidSpiderLocalPath(module.configUrl);
  if (configPath == null) return false;
  final target = path_lib.absolute(configPath);
  // 双目录：任一扫描目录内的本地 config 都算本地资源站。
  for (final candidate in rootPaths.isEmpty ? [rootPath] : rootPaths) {
    if (path_lib.isWithin(path_lib.absolute(candidate), target)) return true;
  }
  return false;
}

/// 确认删空（目录可读、扫描完整且无站点）时把全部已装
/// 本地站标记失效，返回标记个数；不可读、scanError 或
/// 还有站点时什么都不做返回 0。只关站源开关（列表隐藏、
/// 不可用），不卸载、不删模块记录与历史/收藏数据：文件
/// 放回来热加载重装时开关自动重新打开（applyModuleInstall），
/// 误判删空也能自愈。启动热加载与点「本地资源」两入口
/// 共用同一口径。
Future<int> markConfirmedEmptyLocalSitesInvalid(
  AppRepository repository,
  LocalResourceScan scan,
  LocalStore store,
) async {
  if (!scan.confirmedEmpty) return 0;
  var marked = 0;
  for (final module in await repository.modules()) {
    if (!isLocalResourceModule(
      module,
      scan.rootPath,
      rootPaths: scan.effectiveRootPaths,
    )) {
      continue;
    }
    try {
      await store.setSourceEnabled(module.id, false);
      marked++;
    } catch (_) {}
  }
  if (marked > 0) {
    DiaryService.add('[Local] 本地资源已删空，标记失效残留本地站 $marked 个（记录保留）');
  }
  return marked;
}

/// 生成 config 内容：api 相对路径（`./py/甲.py`/`./js/乙.js`，
/// 以 config.json 所在目录为基准）。落盘文件不带令牌；
/// 回环服务下发时传 [token] 给相对 api 带上令牌查询串，
/// 否则相对解析出的脚本地址无令牌、被服务 403 拒绝。
String localResourceConfigJson(
  List<SmartLoadSite> sites, {
  String token = '',
}) => const JsonEncoder.withIndent('  ').convert({
  'sites': [for (final site in sites) site.toConfigSite(token: token)],
});

/// 热加载扫描到的用户 config：Candy 目录里带 sites 的 JSON
/// 配置（如根目录 config.json、子目录 py/config.json、
/// 智能接口.json），相对引用以各自所在目录为基准解析，
/// 点选即按本地文件导入。生成的那份根 config.json 也在内
/// （与「本地资源」同一份相对口径）。
class CandyConfigFile {
  const CandyConfigFile({
    required this.path,
    required this.relativePath,
    required this.siteCount,
    this.kind = 'sites',
    this.name = '',
    this.adultCount = 0,
  });

  final String path;

  /// 相对 Candy 根目录的路径（正斜杠）。
  final String relativePath;
  final int siteCount;

  /// sites（影视配置）/ subscription（idj 插件订阅，
  /// plugins+cms）/ plugin（单个 .idjplugin）/
  /// multiRepo（多仓）/ lives（只有直播）。
  final String kind;

  /// 订阅/插件自带名称（全部源等），无则为空。
  final String name;

  /// 订阅里限制级条数，列表里提前标明。
  final int adultCount;
}

/// 识别一份 Candy 里 JSON 的形态：sites 配置、idj 订阅
/// （plugins/cms，无 sites，此前被过滤静默不识别）、单个
/// 插件包/manifest、多仓、只有直播。识别不了返回 null，
/// 模块 manifest 等无关 JSON 不列。
({String kind, String name, int count, int adultCount})? candyConfigShape(
  Object? decoded,
) {
  if (decoded is List) {
    return decoded.isEmpty
        ? null
        : (kind: 'sites', name: '', count: decoded.length, adultCount: 0);
  }
  if (decoded is! Map) return null;
  int listLength(Object? value) => value is List ? value.length : 0;
  final sites = listLength(
    decoded['sites'] ?? decoded['site'] ?? decoded['data'],
  );
  final plugins = decoded['plugins'] is List
      ? decoded['plugins'] as List
      : const [];
  final cms = listLength(decoded['cms']);
  if (plugins.isNotEmpty || cms > 0) {
    final adult = plugins
        .where((item) => item is Map && item['adult'] == true)
        .length;
    return (
      kind: 'subscription',
      name: decoded['name']?.toString() ?? '',
      count: sites + plugins.length + cms,
      adultCount: adult,
    );
  }
  if (sites > 0) {
    return (kind: 'sites', name: '', count: sites, adultCount: 0);
  }
  final manifest = decoded['manifest'];
  if (manifest is Map && manifest['id'] != null) {
    return (
      kind: 'plugin',
      name: manifest['name']?.toString() ?? '',
      count: 1,
      adultCount: manifest['adult'] == true ? 1 : 0,
    );
  }
  if (decoded['id'] != null &&
      decoded['entry'] != null &&
      decoded['type'] != null) {
    return (
      kind: 'plugin',
      name: decoded['name']?.toString() ?? '',
      count: 1,
      adultCount: decoded['adult'] == true ? 1 : 0,
    );
  }
  final repos = listLength(decoded['urls'] ?? decoded['storeHouse']);
  if (repos > 0) {
    return (kind: 'multiRepo', name: '', count: repos, adultCount: 0);
  }
  final lives = listLength(decoded['lives'] ?? decoded['live']);
  if (lives > 0) {
    return (kind: 'lives', name: '', count: lives, adultCount: 0);
  }
  return null;
}

/// 递归扫描 Candy 目录里的 config JSON（限深 5 层、最多 50
/// 份、单份 4MB，隐藏目录与依赖目录跳过）；认 sites 配置、
/// idj 订阅（plugins/cms）、单个 .idjplugin/插件 manifest、
/// 多仓与直播配置，模块 manifest 等无关 JSON 不列。
/// 目录不可读返回空，不抛错。
List<CandyConfigFile> scanCandyConfigFiles(Directory root) {
  if (!root.existsSync()) return const [];
  // 隐藏/影子目录（__MACOSX 资源分叉、回收站）里的 config
  // 是副本，不列；隐藏 config 文件同理。
  const skipDirectories = {
    'node_modules',
    '__pycache__',
    '.git',
    '__macosx',
    r'$recycle.bin',
    'system volume information',
  };
  final found = <CandyConfigFile>[];
  final stack = <(Directory, String, int)>[(root, '', 0)];
  while (stack.isNotEmpty && found.length < 50) {
    final (current, prefix, depth) = stack.removeLast();
    final List<FileSystemEntity> entities;
    try {
      entities = current.listSync(followLinks: false);
    } catch (_) {
      continue;
    }
    entities.sort((a, b) => a.path.compareTo(b.path));
    for (final entity in entities) {
      final name = entity.path
          .split(Platform.pathSeparator)
          .where((part) => part.isNotEmpty)
          .last;
      final relative = prefix.isEmpty ? name : '$prefix/$name';
      if (entity is Directory) {
        if (name.startsWith('.') ||
            skipDirectories.contains(name.toLowerCase())) {
          continue;
        }
        if (depth < 5) stack.add((entity, relative, depth + 1));
        continue;
      }
      final lowerName = name.toLowerCase();
      if (entity is! File ||
          name.startsWith('.') ||
          !(lowerName.endsWith('.json') || lowerName.endsWith('.idjplugin'))) {
        continue;
      }
      try {
        final length = entity.lengthSync();
        if (length == 0 || length > 4 << 20) continue;
        final shape = candyConfigShape(jsonDecode(entity.readAsStringSync()));
        if (shape == null) continue;
        found.add(
          CandyConfigFile(
            path: entity.absolute.path,
            relativePath: relative,
            siteCount: shape.count,
            kind: shape.kind,
            name: shape.name,
            adultCount: shape.adultCount,
          ),
        );
        if (found.length >= 50) break;
      } catch (_) {
        continue;
      }
    }
  }
  found.sort((a, b) => a.relativePath.compareTo(b.relativePath));
  return found;
}

/// 脚本落盘前校验（推送/拖放/添加共用，305 F1）：大小与
/// 内容嗅探与扫描完全同口径，落盘后必进 scan.sites；
/// 不合格返回中文原因，入口直接报错、不报成功、不作废
/// 推送令牌。此前只验扩展名，>8MiB 或无 Spider/homeContent
/// 入口的脚本推成功却在站源不可见。
String? localScriptRejectReason(String name, List<int> bytes) {
  if (bytes.isEmpty) return tr('脚本文件为空，已拒绝');
  if (bytes.length > smartLoadScriptMaxBytes) {
    return tr('脚本文件超过 16MB，已拒绝');
  }
  if (isReservedSpiderFileName(name)) {
    return tr('{0} 是保留文件名，不会生成站点，已拒绝；请改名后重试', [name]);
  }
  final head = utf8.decode(bytes.take(262144).toList(), allowMalformed: true);
  if (!looksLikeSpiderScript(name, head)) {
    return tr('{0} 不像爬虫脚本（未找到 Spider/homeContent 入口），落盘也不会出现在站源，已拒绝', [name]);
  }
  return null;
}

/// 全部扫描目录里同名脚本副本（主目录在前，305 P2-5）：
/// 双目录同名时主目录遮蔽旧目录，覆盖确认/删除必须查
/// 全部副本，否则删主目录后旧脚本复活成站点。py/js
/// 目录名大小写变体同样认（与扫描口径一致）。
List<File> localScriptCopies(
  List<String> rootPaths, {
  required bool isPython,
  required String name,
}) {
  final dirName = isPython ? 'py' : 'js';
  final copies = <File>[];
  for (final rootPath in rootPaths) {
    final root = Directory(rootPath);
    if (!root.existsSync()) continue;
    try {
      for (final entity in root.listSync(followLinks: false)) {
        if (entity is! Directory) continue;
        final segment = entity.path
            .split(Platform.pathSeparator)
            .where((part) => part.isNotEmpty)
            .last;
        if (segment.toLowerCase() != dirName) continue;
        try {
          for (final child in entity.listSync(followLinks: false)) {
            if (child is! File) continue;
            final childName = child.path
                .split(Platform.pathSeparator)
                .where((part) => part.isNotEmpty)
                .last;
            if (childName.toLowerCase() == name.toLowerCase()) {
              copies.add(child.absolute);
            }
          }
        } catch (_) {}
      }
    } catch (_) {}
  }
  return copies;
}

/// 扫描结果里是否有这份脚本的站点（落盘后校验，305 F1）：
/// 按相对路径 py/js 目录加文件名大小写不敏感比对合并扫描，
/// 双目录任一目录命中都算可见。
bool scanContainsLocalScript(
  LocalResourceScan scan, {
  required bool isPython,
  required String name,
}) {
  final wanted = '${isPython ? 'py' : 'js'}/$name'.toLowerCase();
  return scan.sites.any((site) => site.relativePath.toLowerCase() == wanted);
}

/// APP 内添加爬虫：把选中的文件写进 Candy/py 或 Candy/js，
/// 文件名只取 basename、扩展名必须与目录对应（.py/.js，大小写
/// 不敏感），同名覆盖由调用方先确认。返回落盘文件。
Future<File> writeLocalResourceFile({
  required String rootPath,
  required bool isPython,
  required String fileName,
  required List<int> bytes,
}) async {
  final name = fileName.split(RegExp(r'[/\\]')).last.trim();
  final extension = isPython ? '.py' : '.js';
  if (name.length <= extension.length ||
      !name.toLowerCase().endsWith(extension) ||
      name.startsWith('.')) {
    throw FormatException('不是 ${isPython ? 'Python' : 'JS'} 爬虫文件：$fileName');
  }
  final reject = localScriptRejectReason(name, bytes);
  if (reject != null) throw FormatException(reject);
  final directory = Directory('$rootPath/${isPython ? 'py' : 'js'}');
  await directory.create(recursive: true);
  final file = File('${directory.path}/$name');
  await file.writeAsBytes(bytes, flush: true);
  return file;
}

typedef CandyRootsScan = ({
  List<SmartLoadSite> sites,
  List<CandyConfigFile> configs,
  bool readable,
  bool scanError,
});

/// Candy 根一次全扫（站点+config+可读性），纯文件 IO，
/// 放 isolate 里跑不卡界面；结果都是普通字段可跨 isolate。
CandyRootsScan _scanCandyRoot(String rootPath) {
  final root = Directory(rootPath);
  final scan = scanLocalResourceSitesDetailed(root);
  return (
    sites: scan.sites,
    configs: scanCandyConfigFiles(root),
    readable: localResourceDirectoriesReadable(root),
    scanError: scan.scanError,
  );
}

/// 双目录合并扫描（主目录在前）：站点/config 按相对路径
/// 去重、主目录优先（同名新文件压旧文件，不出两份同 key
/// 站点）；readable 要求每个目录都可读（任一不可读时
/// 扫空不算删空，不误卸旧目录的站），scanError 任一
/// 不完整即不完整。扫码推送落 Candy/py|js 无论落哪个
/// 目录，这里都能找到。
CandyRootsScan scanCandyRoots(List<String> rootPaths) {
  final sites = <SmartLoadSite>[];
  final seenSites = <String>{};
  final configs = <CandyConfigFile>[];
  final seenConfigs = <String>{};
  var readable = true;
  var scanError = false;
  for (final rootPath in rootPaths) {
    final scanned = _scanCandyRoot(rootPath);
    for (final site in scanned.sites) {
      if (seenSites.add(site.relativePath.toLowerCase())) sites.add(site);
    }
    for (final config in scanned.configs) {
      if (seenConfigs.add(config.relativePath.toLowerCase())) {
        configs.add(config);
      }
    }
    readable = readable && scanned.readable;
    scanError = scanError || scanned.scanError;
  }
  return (
    sites: sites,
    configs: configs,
    readable: readable,
    scanError: scanError,
  );
}

Future<CandyRootsScan> _scanCandyRootsInIsolate(List<String> rootPaths) async {
  try {
    return await Isolate.run(() => scanCandyRoots(rootPaths));
  } catch (_) {
    // isolate 起不来（极端环境）退回本 isolate 同步扫，
    // 扫描口径不变，只是可能短暂卡界面。
    return scanCandyRoots(rootPaths);
  }
}

/// 只扫描不生成：影视配置页本地资源列表展示用。
Future<LocalResourceScan> scanLocalResources() async {
  _registerLoopbackEnsure();
  final rootPaths = await localResourceRootPaths();
  final rootPath = rootPaths.first;
  // 进影视配置页就把三文件夹建好，不等点「本地资源」。
  // 只建主目录，旧目录不新建（没有就不扫出东西）。
  await ensureCandyDirectories(rootPath);
  final scanned = await _scanCandyRootsInIsolate(rootPaths);
  return LocalResourceScan(
    configUrl: localConfigUrlForPort(LocalResourceServer.port),
    rootPath: rootPath,
    rootPaths: rootPaths,
    sites: scanned.sites,
    configs: scanned.configs,
    readable: scanned.readable,
    scanError: scanned.scanError,
  );
}

/// 配置文件落 Candy 根目录 `config.json`，与 modules/py/js
/// 同级，不再建 local 文件夹；旧版 `modules/local/` 与
/// `modules/config.json`（自家生成的那份）顺手删掉。
/// 写不了不拦——回环服务动态生成同一份配置。
Future<void> writeLocalResourceConfigFile(
  String rootPath,
  List<SmartLoadSite> sites,
) async {
  try {
    await Directory(rootPath).create(recursive: true);
    await File(
      '$rootPath/config.json',
    ).writeAsString(localResourceConfigJson(sites), flush: true);
  } catch (_) {}
  try {
    final legacyLocal = Directory('$rootPath/modules/local');
    if (await legacyLocal.exists()) {
      await legacyLocal.delete(recursive: true);
    }
  } catch (_) {}
  try {
    final legacyConfig = File('$rootPath/modules/config.json');
    if (await legacyConfig.exists()) {
      final decoded = jsonDecode(await legacyConfig.readAsString());
      if (decoded is Map && decoded['sites'] is List) {
        await legacyConfig.delete();
      }
    }
  } catch (_) {}
}

/// 注册回环服务启动钩子：android_spiders/core_bridge 请求
/// 旧记录里的回环地址前先确保服务在跑、端口定下来，再改写
/// 成当前令牌自愈，不吃旧令牌的 403。启动热加载与进影视
/// 配置页扫描都会走到这里注册。
void _registerLoopbackEnsure() {
  localLoopbackEnsureStarted ??= () async {
    await LocalResourceServer.ensureStartedRoots(
      await localResourceRootPaths(),
    );
  };
}

/// 扫描 py/js 两目录并生成配置：建好 Candy 三文件夹、迁移旧版
/// modules/py|js，配置落 `Candy/config.json`（与 py/js 同级，
/// 不再建 local 文件夹；写不了不拦，服务动态生成同一份），
/// 并确保回环服务在跑。返回扫描结果报数。
Future<LocalResourceScan> refreshLocalResources() async {
  _registerLoopbackEnsure();
  final rootPaths = await localResourceRootPaths();
  final rootPath = rootPaths.first;
  await ensureCandyDirectories(rootPath);
  for (final candidate in rootPaths) {
    migrateLegacyLocalResourceDirs(candidate);
  }
  final scanned = await _scanCandyRootsInIsolate(rootPaths);
  final sites = scanned.sites;
  // 不可读/scanError 时不把落盘 config 覆盖成空/不完整
  // 站点：没权限扫不到不等于删空，旧 config 与已装站都保留。
  // 落盘 config 按目录各写一份（只含本目录站点，相对
  // api 以本目录为基准才解析得到；合并口径走回环服务）。
  if (!scanned.scanError && (sites.isNotEmpty || scanned.readable)) {
    for (final candidate in rootPaths) {
      final own = [
        for (final site in sites)
          if (path_lib.isWithin(
            path_lib.absolute(candidate),
            path_lib.absolute(site.path),
          ))
            site,
      ];
      // 旧目录没有站点时不给它新建 config.json 添乱。
      if (candidate == rootPath || own.isNotEmpty) {
        await writeLocalResourceConfigFile(candidate, own);
      }
    }
  }
  if (scanned.scanError) {
    DiaryService.add('[Local] 本地资源扫描不完整（部分目录不可读或超限），已保留未扫到的已装站');
  }
  final port = await LocalResourceServer.ensureStartedRoots(rootPaths);
  return LocalResourceScan(
    rootPath: rootPath,
    rootPaths: rootPaths,
    sites: sites,
    configs: scanned.configs,
    readable: scanned.readable,
    scanError: scanned.scanError,
    configUrl: localConfigUrlForPort(port),
  );
}

/// 回环配置服务：只绑 127.0.0.1:9979，只读，逐请求校验
/// 随机令牌（config URL 的 ?token=）。
/// `/local/config.json` 每次请求现扫现生成（放新文件不用重启
/// 也能被重新载入读到）；`/local/py/…`、`/local/js/…` 供脚本
/// 与同目录依赖文件，路径穿越一律拒绝。
class LocalResourceServer {
  static HttpServer? _server;
  static Future<int>? _starting;

  /// 扫描目录（主目录在前）：config 现扫合并双目录，
  /// 脚本文件逐目录找、主目录优先。
  static List<String> _rootPaths = const [];

  /// 服务已确认死亡（监听流结束/报错，或探活失败）：下次
  /// ensureStarted 直接重启，不再把死端口发给调用方。此前
  /// _server 非空就永久返回旧端口，服务被系统回收/挂起
  /// 失效后热加载恒连不上、只能杀进程自愈。
  static bool _dead = false;
  static DateTime? _lastProbeOk;
  static HttpServer? _ignoreDoneFor;

  /// 探活节流：ensureStarted 在每次回环地址改写时都会走，
  /// 5 秒内探活成功过就不再探，避免热加载批量下载时
  /// 每个脚本都多一次回环往返。
  static const _probeFreshFor = Duration(seconds: 5);

  /// 实际监听端口（9979 被占顺延后为顺延端口），与
  /// local_loopback 的改写口径共用同一份状态。
  static int get port => localLoopbackPort;
  static set port(int value) => localLoopbackPort = value;

  /// 串行启动：启动热加载与点「本地资源」并发时只绑一次，
  /// 此前两边同时 bind 9979，后到的一边直接报端口占用。
  static Future<int> ensureStarted(String rootPath) =>
      ensureStartedRoots([rootPath]);

  static Future<int> ensureStartedRoots(List<String> rootPaths) {
    _rootPaths = rootPaths;
    return _starting ??= _ensure().whenComplete(() => _starting = null);
  }

  static Future<int> _ensure() async {
    final server = _server;
    if (server != null && !_dead) {
      final lastOk = _lastProbeOk;
      if (lastOk != null &&
          DateTime.now().difference(lastOk) < _probeFreshFor) {
        return port;
      }
      if (await _probeHealth(port)) {
        _lastProbeOk = DateTime.now();
        return port;
      }
      // 探活失败：监听已失效（挂起回收/被关），关掉旧服务
      // 重启，端口可能顺延，调用方拿到的永远是活端口；
      // 已发出的旧地址靠 freshLocalResourceUrl 改写自愈。
      DiaryService.add('[Local] 本地资源服务探活失败，重启自愈');
      _ignoreDoneFor = server;
      _server = null;
      _dead = false;
      _lastProbeOk = null;
      try {
        await server.close(force: true);
      } catch (_) {}
    } else if (server != null && _dead) {
      _ignoreDoneFor = server;
      _server = null;
      _dead = false;
      _lastProbeOk = null;
      try {
        await server.close(force: true);
      } catch (_) {}
    }
    return _start();
  }

  /// 健康探活：带本进程令牌打 /local/health，只回 ok 不扫
  /// 目录。连不上/超时/非 200 都算死。
  static Future<bool> _probeHealth(int candidate) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 800);
    try {
      final request = await client
          .getUrl(
            Uri.parse(
              'http://127.0.0.1:$candidate/local/health'
              '?token=$localLoopbackToken',
            ),
          )
          .timeout(const Duration(milliseconds: 800));
      final response = await request.close().timeout(
        const Duration(milliseconds: 800),
      );
      await response.drain<void>().timeout(const Duration(milliseconds: 800));
      return response.statusCode == HttpStatus.ok;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 测试用：模拟监听被系统回收（关掉底层服务但保留引用、
  /// 不标死亡），验证 ensureStarted 探活重启自愈。
  @visibleForTesting
  static Future<void> debugDefunctServer() async {
    final server = _server;
    if (server == null) return;
    _ignoreDoneFor = server;
    _lastProbeOk = null;
    await server.close(force: true);
  }

  static Future<int> _start() async {
    // 优先 9979；被占时先探是不是自家服务（上个进程/并发残留），
    // 是就复用；是别的软件占的就顺延端口，不再整页报错。
    for (
      var candidate = localLoopbackDefaultPort;
      candidate < localLoopbackDefaultPort + 10;
      candidate++
    ) {
      try {
        final server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          candidate,
        );
        _server = server;
        port = candidate;
        _watch(server);
        _dead = false;
        _lastProbeOk = DateTime.now();
        if (candidate != localLoopbackDefaultPort) {
          DiaryService.add('[Local] 9979 被占用，本地资源服务改用 $candidate');
        }
        return port;
      } on SocketException {
        if (candidate == localLoopbackDefaultPort &&
            await _probeOwnServer(candidate)) {
          port = candidate;
          _lastProbeOk = DateTime.now();
          return port;
        }
      }
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    port = server.port;
    _watch(server);
    _dead = false;
    _lastProbeOk = DateTime.now();
    DiaryService.add('[Local] 本地资源服务改用随机端口 $port');
    return port;
  }

  static void _watch(HttpServer server) {
    server.listen(
      _handle,
      onError: (_) {
        if (identical(_server, server) && !identical(_ignoreDoneFor, server)) {
          _dead = true;
        }
      },
      onDone: () {
        if (identical(_server, server) && !identical(_ignoreDoneFor, server)) {
          _dead = true;
        }
      },
    );
  }

  /// 探 9979 上是不是自家本地资源服务（带本进程令牌打健康端点）。上个进程残留的服务令牌不同、探不通，按被占顺延
  /// 端口另起，不复用无令牌校验口径的旧服务。
  static Future<bool> _probeOwnServer(int candidate) => _probeHealth(candidate);

  static Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }
      // 令牌校验：同机其它应用/网页打回环端口一律拒绝，
      // 配置与脚本文件都不外泄。
      if (request.uri.queryParameters['token'] != localLoopbackToken) {
        response.statusCode = HttpStatus.forbidden;
        await response.close();
        return;
      }
      final segments = request.uri.pathSegments;
      if (segments.length == 2 &&
          segments[0] == 'local' &&
          segments[1] == 'health') {
        // 探活端点：只回 ok 不扫目录，ensureStarted 自愈用。
        response.statusCode = HttpStatus.ok;
        if (request.method == 'GET') response.write('ok');
        await response.close();
        return;
      }
      if (segments.length == 2 &&
          segments[0] == 'local' &&
          segments[1] == 'config.json') {
        // 现扫现生成放 isolate，不在请求处理里同步整树扫描；
        // scanError 时只下发扫到的站点，删站保护在载入侧
        // （scanError 禁止清理未扫到的已装站）。
        final rootPaths = _rootPaths;
        List<SmartLoadSite> sites;
        try {
          sites = await Isolate.run(() => scanCandyRoots(rootPaths).sites);
        } catch (_) {
          sites = scanCandyRoots(rootPaths).sites;
        }
        // 相对 api 带令牌：按 config 地址解析出的
        // /local/py/甲.py 不继承 config 的 ?token=，
        // 不带令牌脚本下载会被下面的令牌校验 403。
        final body = utf8.encode(
          localResourceConfigJson(sites, token: localLoopbackToken),
        );
        response.headers.contentType = ContentType.json;
        response.headers.contentLength = body.length;
        if (request.method == 'GET') response.add(body);
        await response.close();
        return;
      }
      if (segments.length >= 3 &&
          segments[0] == 'local' &&
          // py/js 目录大小写不敏感（Py/JS 同样供文件），路径
          // 按请求原大小写拼，落到磁盘上的实际目录。
          (segments[1].toLowerCase() == 'py' ||
              segments[1].toLowerCase() == 'js') &&
          // 单段里混入分隔符（%2F/%5C 解码）或 .. 一律拒绝，
          // 不让它拼出目录外路径。
          segments.every(
            (segment) =>
                segment.isNotEmpty &&
                segment != '..' &&
                !segment.contains('/') &&
                !segment.contains('\\'),
          )) {
        // 双目录逐个找（主目录优先）：同名相对路径以主
        // 目录为准，与合并扫描去重口径一致；符号链接先
        // resolve 再判定，py/ 里放指向目录外的链接不能
        // 把任意文件读出来。判定用 path 包 isWithin 按
        // 平台分隔符/大小写口径比，旧 startsWith 拼 '/' 在
        // Windows 上恒不匹配、文件请求恒 404。
        String? resolvedFile;
        for (final rootPath in _rootPaths) {
          final file = File(
            path_lib.joinAll([rootPath, ...segments.sublist(1)]),
          );
          try {
            final resolvedDir = await Directory(
              path_lib.join(rootPath, segments[1]),
            ).resolveSymbolicLinks();
            final candidate = await file.resolveSymbolicLinks();
            if (path_lib.isWithin(resolvedDir, candidate) &&
                await File(candidate).exists()) {
              resolvedFile = candidate;
              break;
            }
          } catch (_) {
            continue;
          }
        }
        if (resolvedFile == null) {
          response.statusCode = HttpStatus.notFound;
          await response.close();
          return;
        }
        final resolved = File(resolvedFile);
        final length = await resolved.length();
        response.headers.contentType = ContentType(
          'text',
          'plain',
          charset: 'utf-8',
        );
        response.headers.contentLength = length;
        if (request.method == 'GET') {
          await response.addStream(resolved.openRead());
        }
        await response.close();
        return;
      }
      response.statusCode = HttpStatus.notFound;
      await response.close();
    } catch (_) {
      try {
        response.statusCode = HttpStatus.internalServerError;
        await response.close();
      } catch (_) {}
    }
  }
}

var _syncing = false;

/// 启动热加载：重新扫描生成配置；当前接口正是本地资源时，
/// 把站点同步到最新（新装、更新、删掉消失），与影视配置页
/// 点按刷新载入同口径。当前接口是别的接口时只生成配置不动站点。
Future<void> refreshLocalResourcesOnStartup(
  AppRepository repository,
  LocalStore store,
) async {
  if (_syncing) return;
  _syncing = true;
  try {
    final scan = await refreshLocalResources();
    DiaryService.add(
      '[Local] 本地资源扫描：Python ${scan.pythonCount} 个，'
      'JS ${scan.jsCount} 个',
    );
    if (isLocalConfigUrl(store.vodConfigAddress) &&
        store.vodConfigAddress != localConfigUrl) {
      // 存下的当前接口地址带旧进程令牌/顺延端口，重启后已
      // 失效：归一回无令牌基地址落盘，实际请求时再生成
      // 当前地址，不留过期凭据在偏好里被原样复用吃 403。
      try {
        await store.setVodConfigAddress(localConfigUrl);
      } catch (_) {}
    }
    if (scan.sites.isEmpty) {
      // 文件在外部全删：目录可读且扫描完整确认删空才标记
      // 残留本地站失效（不卸载删数据），不可读/scanError
      // （没权限/部分目录读不了）不清站。不论当前接口是
      // 不是本地资源都标记（残留站与当前接口无关），与点
      // 「本地资源」同口径；仍限管理员且未锁定。
      if (store.profile.admin && !store.locked) {
        await markConfirmedEmptyLocalSitesInvalid(repository, scan, store);
      }
      return;
    }
    if (!isLocalConfigUrl(store.vodConfigAddress) ||
        !store.profile.admin ||
        store.locked) {
      return;
    }
    final sites = await repository.catvodSites(url: scan.configUrl);
    final seenIds = <String>{};
    final supported = [
      for (final site in sites)
        if (site.supported && seenIds.add(androidSpiderSiteId(site.key))) site,
    ];
    if (supported.isEmpty) return;
    final installedBefore = await repository.modules();
    var succeeded = 0;
    var next = 0;
    Future<void> worker() async {
      while (true) {
        final index = next++;
        if (index >= supported.length) return;
        try {
          final module = await repository
              .prepareCatvod(supported[index])
              .timeout(const Duration(seconds: 90));
          await applyModuleInstall(repository, store, module);
          succeeded++;
        } catch (failure) {
          DiaryService.add(
            '[Local] 本地资源站点 ${supported[index].name} 载入失败：$failure',
          );
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < 6 && i < supported.length; i++) worker(),
    ]);
    if (succeeded == 0) return;
    // scanError 时扫描不完整：未扫到的已装站可能只是目录
    // 暂时读不了，禁止当删掉的站清理，扫到的照常热加载。
    if (!scan.scanError) {
      final keepIds = {
        for (final site in supported) androidSpiderSiteId(site.key),
      };
      for (final stale in replacedCatvodSites(
        installed: installedBefore,
        currentSiteIds: keepIds,
      )) {
        try {
          await repository.uninstallModule(stale.id);
        } catch (_) {}
      }
    }
    try {
      await store.setSourceOrder([
        for (final site in supported) androidSpiderSiteId(site.key),
      ]);
    } catch (_) {}
    DiaryService.add('[Local] 本地资源热加载完成：$succeeded 个站点');
  } catch (failure) {
    DiaryService.add('[Local] 本地资源刷新失败：$failure');
  } finally {
    _syncing = false;
  }
}
