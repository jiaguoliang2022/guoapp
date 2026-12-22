import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'source_modules.dart';

/// 智能加载：本地包自动扫描生成站点接口。
///
/// 用户把本地包（文件夹，常见形态 `py/*.py` + `js/*.js`，也可
/// 散放在根目录/子目录）放进热加载目录，或把本地包打成 zip
/// 导入，这里递归扫描其中的 .py/.js 爬虫文件，逐个生成
/// FongMi 站点条目（type 3，api 指向本机文件），并在包根目录
/// 落一份 `智能接口.json`（相对路径 api，以该文件所在目录为
/// 基准，口径见 local_config_paths.dart），之后可直接把这份
/// 接口文件当影视配置载入、刷新。安装走与接口导入相同的
/// prepareCatvod 链：Python 走内置引擎，JS 走 Go 核心，
/// 不新增执行面。jar/html/ui 等非爬虫文件不扫描（jar 已不支持）。
const smartLoadConfigName = '智能接口.json';

/// 不扫描的目录：皮肤/页面/依赖库/基类/缓存，里面的 py/js
/// 不是站点（扫进来只会生成装不上的死条目）。
const _skipDirectories = {
  'ui',
  'html',
  'base',
  'lib',
  'libs',
  'vendor',
  'node_modules',
  '__pycache__',
  // macOS 解压影子目录与 Windows 回收站/系统卷目录：里面的
  // py/js 是资源分叉或已删除文件副本，扫进来是死站/重复站。
  '__macosx',
  r'$recycle.bin',
  'system volume information',
};

/// 不扫描的文件：包标记、基类与智能加载自身。index.js 不按
/// 文件名一刀切：本地包里它也常是正经 JS 爬虫，靠内容嗅探
/// 区分（见 looksLikeSpiderScript），已删除的 CatVod 服务端
/// index.js 形态不生成站点。
const _skipFiles = {'__init__.py', '智能加载.py', 'smart_load.py'};

/// 爬虫单文件上限，扫描/推送/拖放/添加统一口径（305 F1）：
/// 此前推送与拖放收 16MiB、扫描跳过 >8MiB，推成功却在
/// 站源里不可见。扫描只读头部 256KiB 嗅探，放宽到 16MiB
/// 无整文件读入代价，故对齐上限而非收紧入口。
const smartLoadScriptMaxBytes = 16 * 1024 * 1024;

/// 保留文件名（包标记/基类/智能加载自身）：落盘也不会
/// 生成站点，入口校验须与扫描同口径拒绝。
bool isReservedSpiderFileName(String name) =>
    _skipFiles.contains(name.toLowerCase());

class SmartLoadSite {
  const SmartLoadSite({
    required this.key,
    required this.name,
    required this.path,
    required this.relativePath,
    required this.isPython,
  });

  /// 稳定站点 key：相对路径派生，同名不同目录不撞。
  final String key;
  final String name;

  /// 爬虫文件绝对路径。
  final String path;

  /// 相对包根的路径（正斜杠），生成接口里写 `./<relativePath>`。
  final String relativePath;
  final bool isPython;

  /// 生成站点条目：api 为本机 file:// 地址，configUrl 指向
  /// 包根的智能接口.json（本地配置基准，相对 ext/刷新据此解析）。
  CatvodSite toCatvodSite(String rootPath) {
    final raw = <String, dynamic>{
      'key': key,
      'name': name,
      'type': 3,
      'api': Uri.file(path).toString(),
      'ext': '',
      'searchable': 1,
      'quickSearch': 0,
      'filterable': 1,
      'configUrl': Uri.file('$rootPath/$smartLoadConfigName').toString(),
    };
    return CatvodSite(
      raw: raw,
      key: key,
      name: name,
      api: raw['api'] as String,
      type: 3,
      supported: true,
    );
  }

  /// 智能接口.json / Candy/config.json 里的条目：相对 api
  /// （`./py/甲.py`，以 config.json 所在目录为基准），包整体
  /// 搬走仍可载入。回环服务下发的同一份 config 须带令牌
  /// （[token]）：相对 api 按 config 地址解析后查询串不继承，
  /// 不带令牌脚本请求会被回环服务 403 拒绝；落盘的
  /// config.json 不带令牌，保持可移植的干净相对路径。
  Map<String, dynamic> toConfigSite({String token = ''}) => {
    'key': key,
    'name': name,
    'type': 3,
    'api': token.isEmpty
        ? './${_encodeConfigApiPath(relativePath)}'
        : './${_encodeConfigApiPath(relativePath)}?token=$token',
    'ext': '',
    'searchable': 1,
    'quickSearch': 0,
    'filterable': 1,
  };
}

/// config 里相对 api 的路径编码：文件名含 #/? 时不编码会被
/// URL 解析当锚点/查询串吃掉，后面的 ?token= 也跟着丢，
/// 回环服务逐请求校验令牌直接 403 未载入；% 不编码会被
/// 当转义序列解错文件名。只编码 URL 结构字符，中文与
/// 常规字符原样保留，落盘 config 仍可读；解析侧
/// （local_config_paths / Go resolveCatvodLocalRef）逐段
/// 解码后按真实文件名找文件。
String _encodeConfigApiPath(String relativePath) => relativePath
    .split('/')
    .map(
      (segment) => segment
          .replaceAll('%', '%25')
          .replaceAll('#', '%23')
          .replaceAll('?', '%3F')
          .replaceAll(' ', '%20')
          .replaceAll('[', '%5B')
          .replaceAll(']', '%5D'),
    )
    .join('/');

bool _isSpiderFileName(String name) {
  // 隐藏文件与 macOS 资源分叉影子（._甲.py）不生成站点。
  if (name.startsWith('.')) return false;
  final lower = name.toLowerCase();
  return (lower.endsWith('.py') || lower.endsWith('.js')) &&
      !_skipFiles.contains(name.toLowerCase());
}

/// 内容嗅探：依赖模块（crypto_core.py、lib 工具 js）不生成站点。
/// 只读头部，判据取各生态的入口痕迹，宁可漏扫也不留死入口；
/// 漏扫的文件用户仍可改名/移入 py、js 目录后重扫。
bool looksLikeSpiderScript(String name, String head) {
  final lower = name.toLowerCase();
  if (lower.endsWith('.py')) {
    return head.contains('class Spider') ||
        head.contains('homeContent') ||
        head.contains('from base.spider') ||
        head.contains('import spider');
  }
  if (lower == 'index.js') {
    // CatVod 服务端 index.js 是起 HTTP 服务的入口（已删除形态），
    // 不是站点；带服务痕迹直接排除。反之有明确爬虫入口
    // （homeContent/Spider 类/__jsEvalReturn）的 index.js 是
    // 正经 JS 爬虫，照常生成站点。仅 export default 不够格，
    // 工具模块也常这么写。
    const serverMarkers = [
      'catServerFactory',
      'createServer(',
      'server.listen',
      '.listen(',
      'fastify',
    ];
    if (serverMarkers.any(head.contains)) return false;
    return head.contains('homeContent') ||
        head.contains('class Spider') ||
        head.contains('__jsEvalReturn');
  }
  return head.contains('homeContent') ||
      head.contains('class Spider') ||
      head.contains('export default') ||
      head.contains('module.exports');
}

String _relative(String rootPath, String path) {
  var relative = path.startsWith(rootPath)
      ? path.substring(rootPath.length)
      : path;
  relative = relative.replaceAll('\\', '/');
  while (relative.startsWith('/')) {
    relative = relative.substring(1);
  }
  return relative;
}

bool _skippedRelative(String relative) {
  final parts = relative.split('/');
  for (var i = 0; i < parts.length; i++) {
    final part = parts[i];
    // 隐藏目录/隐藏文件（含 ._ 资源分叉影子）一律不扫；
    // 依赖/影子目录只按目录段判，同名文件（lib.py）不误伤。
    // zip 条目的 ./ 前缀段不是隐藏目录，不误杀。
    if (part != '.' && part.startsWith('.')) return true;
    if (i < parts.length - 1 && _skipDirectories.contains(part.toLowerCase())) {
      return true;
    }
  }
  return false;
}

SmartLoadSite _siteFor(String rootPath, String path, Set<String> usedNames) {
  final relative = _relative(rootPath, path);
  final fileName = relative.split('/').last;
  final stem = fileName.substring(0, fileName.lastIndexOf('.'));
  // index.js 爬虫用父目录名当站名（js/某站/index.js → 某站），
  // 不然一排站点全叫 index 分不清。
  final parts0 = relative.split('/');
  var name = stem.toLowerCase() == 'index' && parts0.length > 1
      ? parts0[parts0.length - 2]
      : stem;
  if (usedNames.contains(name)) {
    // 同名不同目录：带上父目录区分；仍撞（py/a/x 与 js/a/x
    // 之类）再加序号，不留一排分不清的同名站。
    final parts = relative.split('/');
    final qualified = parts.length > 1
        ? '${parts[parts.length - 2]}/$stem'
        : stem;
    name = qualified;
    var suffix = 2;
    while (usedNames.contains(name)) {
      name = '$qualified (${suffix++})';
    }
  }
  usedNames.add(name);
  final keyBase = relative
      .substring(0, relative.lastIndexOf('.'))
      .replaceAll('/', '-');
  return SmartLoadSite(
    key: 'smart-$keyBase',
    name: name,
    path: path,
    relativePath: relative,
    isPython: fileName.toLowerCase().endsWith('.py'),
  );
}

String _fnvHash8(String text) {
  var hash = 0x811c9dc5;
  for (final byte in utf8.encode(text)) {
    hash ^= byte;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

/// key 落到已装站 id 的口径，与 androidSpiderSiteId
/// （lib/android_spiders.dart）/ Go catvodModuleID 同规则，
/// 改一处须同步三处。这里只用来判撞车：key 本身不同、
/// id 却相同（py/A.py 与 py/a.py 大小写、py/a.b.py 与
/// py/a-b.py 标点归一）同样会静默丢站，必须一并消解。
String _siteIdForKey(String siteKey) {
  if (siteKey.isEmpty) return 'catvod-site';
  final buffer = StringBuffer('catvod-');
  var lossy = false;
  for (final rune in siteKey.toLowerCase().runes) {
    final keep =
        (rune >= 0x61 && rune <= 0x7a) ||
        (rune >= 0x30 && rune <= 0x39) ||
        rune == 0x5f ||
        rune == 0x2d;
    if (rune > 0x7f) lossy = true;
    buffer.write(keep ? String.fromCharCode(rune) : '-');
  }
  final id = buffer.toString().replaceAll(RegExp(r'^-+|-+$'), '');
  if (id.length > 32) lossy = true;
  if (!lossy && id != 'catvod') return id;
  var base = id == 'catvod' ? 'catvod-site' : id;
  if (base.length > 23) {
    base = base.substring(0, 23).replaceAll(RegExp(r'-+$'), '');
  }
  return '$base-${_fnvHash8(siteKey)}';
}

/// key 撞车消解：相对路径派生 key 本身会撞（py/a-b.py 与
/// py/a/b.py 同为 smart-py-a-b），大小写/标点差异又会在
/// id 层撞。按相对路径定序，首个保留原 key（已装站 id
/// 不变、历史不丢），其余追加相对路径哈希后缀改名，
/// 不静默丢站；后缀仍撞（真有同名文件）再加序号。
List<SmartLoadSite> _uniquifySiteKeys(List<SmartLoadSite> sites) {
  final ordered = [...sites]
    ..sort((a, b) => a.relativePath.compareTo(b.relativePath));
  final usedIds = <String>{};
  final result = <SmartLoadSite>[];
  for (final site in ordered) {
    var key = site.key;
    if (!usedIds.add(_siteIdForKey(key))) {
      key = '${site.key}-${_fnvHash8(site.relativePath)}';
      var suffix = 2;
      while (!usedIds.add(_siteIdForKey(key))) {
        key = '${site.key}-${_fnvHash8(site.relativePath)}-${suffix++}';
      }
    }
    result.add(
      key == site.key
          ? site
          : SmartLoadSite(
              key: key,
              name: site.name,
              path: site.path,
              relativePath: site.relativePath,
              isPython: site.isPython,
            ),
    );
  }
  return result;
}

/// 一次目录扫描的结果：站点 + 是否扫全。
///
/// [scanError] 为真表示有目录读不了/超限截断/候选文件读
/// 失败，站点列表不完整——调用方据此禁止删空卸载与清理
/// 未扫到的已装站（单目录不可读误卸全部本地站的根源：
/// 旧实现整根递归一处抛错全表归零，又被当成删空）。
class SmartLoadScan {
  const SmartLoadScan(this.sites, {this.scanError = false});

  final List<SmartLoadSite> sites;
  final bool scanError;
}

/// 扫描限深/限量：Candy 里塞了整包模块/依赖时不无限递归
/// 卡住界面；超限截断按 scanError 处理（不完整就不删站）。
const smartLoadMaxDepth = 10;
const smartLoadMaxEntries = 50000;
const smartLoadMaxCandidates = 5000;

/// 递归扫描包根目录，返回可生成的站点（py 在前、按相对路径排序）。
/// 目录不存在/不可读返回空，不抛错（热加载页签无权限时同理）。
List<SmartLoadSite> scanSmartLoadDirectory(Directory root) =>
    scanSmartLoadDirectoryDetailed(root).sites;

/// 同 [scanSmartLoadDirectory]，另报 [SmartLoadScan.scanError]：
/// 逐目录迭代，单目录读不了只跳过该目录并标记，不连累
/// 其余目录已扫到的站点；隐藏/依赖目录先剪枝不进入，
/// 里面的不可读不算扫描失败。
SmartLoadScan scanSmartLoadDirectoryDetailed(Directory root) {
  if (!root.existsSync()) {
    return const SmartLoadScan([], scanError: true);
  }
  final rootPath = root.absolute.path;
  final candidates = <String>[];
  var scanError = false;
  var entries = 0;
  final stack = <(Directory, int)>[(root, 0)];
  while (stack.isNotEmpty) {
    final (current, depth) = stack.removeLast();
    final List<FileSystemEntity> listed;
    try {
      listed = current.listSync(followLinks: false);
    } catch (_) {
      // 单目录失败跳过并标记，其余目录照常扫。
      scanError = true;
      continue;
    }
    for (final entity in listed) {
      if (++entries > smartLoadMaxEntries) {
        scanError = true;
        stack.clear();
        break;
      }
      final name = entity.path
          .split(Platform.pathSeparator)
          .where((part) => part.isNotEmpty)
          .last;
      if (entity is Directory) {
        if (name.startsWith('.') ||
            _skipDirectories.contains(name.toLowerCase())) {
          continue;
        }
        if (depth >= smartLoadMaxDepth) {
          scanError = true;
          continue;
        }
        stack.add((entity, depth + 1));
        continue;
      }
      if (entity is! File) continue;
      final relative = _relative(rootPath, entity.absolute.path);
      if (!_isSpiderFileName(relative.split('/').last)) continue;
      if (_skippedRelative(relative)) continue;
      if (candidates.length >= smartLoadMaxCandidates) {
        scanError = true;
        continue;
      }
      candidates.add(entity.absolute.path);
    }
  }
  candidates.sort();
  final usedNames = <String>{};
  final sites = <SmartLoadSite>[];
  for (final path in candidates) {
    String head;
    try {
      final file = File(path);
      final length = file.lengthSync();
      if (length == 0 || length > smartLoadScriptMaxBytes) continue;
      final handle = file.openSync();
      try {
        head = utf8.decode(
          handle.readSync(length < 262144 ? length : 262144),
          allowMalformed: true,
        );
      } finally {
        handle.closeSync();
      }
    } catch (_) {
      // 候选文件读不了：站点可能漏扫，标记不完整，
      // 上层不清未扫到的已装站。
      scanError = true;
      continue;
    }
    if (!looksLikeSpiderScript(path.split('/').last, head)) continue;
    sites.add(_siteFor(rootPath, path, usedNames));
  }
  final unique = _uniquifySiteKeys(sites);
  unique.sort((a, b) {
    if (a.isPython != b.isPython) return a.isPython ? -1 : 1;
    return a.relativePath.compareTo(b.relativePath);
  });
  return SmartLoadScan(unique, scanError: scanError);
}

/// 生成智能接口.json 内容（FongMi 配置形态，相对 api）。
String smartLoadConfigJson(List<SmartLoadSite> sites) =>
    const JsonEncoder.withIndent('  ').convert({
      'sites': [for (final site in sites) site.toConfigSite()],
    });

/// 把智能接口.json 落到包根；写不了（只读目录/无权限）返回
/// false，站点安装本身不受影响（api 已是绝对 file://）。
Future<bool> writeSmartLoadConfig(
  Directory root,
  List<SmartLoadSite> sites,
) async {
  if (sites.isEmpty) return false;
  try {
    await File(
      '${root.absolute.path}/$smartLoadConfigName',
    ).writeAsString(smartLoadConfigJson(sites), flush: true);
    return true;
  } catch (_) {
    return false;
  }
}

/// 本地包 zip 判定与解包：zip 里没有模块 manifest、但有
/// py/js 爬虫文件时，把爬虫文件（连同同目录依赖文件）解到
/// [destination] 后按目录扫描。返回站点列表；不是本地包
/// （普通模块包/无爬虫）返回空。路径穿越条目由读 zip 层丢弃，
/// 这里再挡一层 `..`/绝对路径。
Future<List<SmartLoadSite>> extractSmartLoadZip(
  Map<String, Uint8List> files,
  Directory destination,
) async {
  final hasManifest = files.keys.any(
    (name) => name.split('/').last == 'manifest.json',
  );
  if (hasManifest) return const [];
  // zip 条目反斜杠分隔（Windows 打包常见 py\甲.py）先归一为
  // 正斜杠，否则解出名为 `py\甲.py` 的怪文件、相对 api 对不上。
  String normalizedKey(String key) => key.replaceAll('\\', '/');
  final spiderEntries = [
    for (final entry in files.entries)
      if (_isSpiderFileName(normalizedKey(entry.key).split('/').last) &&
          !_skippedRelative(normalizedKey(entry.key)) &&
          looksLikeSpiderScript(
            normalizedKey(entry.key).split('/').last,
            utf8.decode(
              entry.value.take(262144).toList(),
              allowMalformed: true,
            ),
          ))
        entry.key,
  ];
  if (spiderEntries.isEmpty) return const [];
  // 原子替换：先解到同级临时目录并扫描确认，全部成功才与旧
  // 解包换位。解包中途失败（磁盘满/条目冲突）旧站点原样保留，
  // 不留半包；换位中途崩溃，下次进来先把 .smart-old 恢复。
  final destinationPath = destination.absolute.path;
  final staging = Directory('$destinationPath.smart-tmp');
  final retired = Directory('$destinationPath.smart-old');
  await destination.parent.create(recursive: true);
  if (!await destination.exists() && await retired.exists()) {
    await retired.rename(destinationPath);
  }
  if (await staging.exists()) await staging.delete(recursive: true);
  try {
    // 解全部文件而非只解爬虫：依赖模块、ext 配置文件与爬虫
    // 同目录，loadModule/相对 ext 靠它们。总量上限由读 zip 层把关。
    await staging.create(recursive: true);
    for (final entry in files.entries) {
      final relative = entry.key.replaceAll('\\', '/');
      if (relative.isEmpty ||
          relative.startsWith('/') ||
          RegExp(r'^[A-Za-z]:/').hasMatch(relative) ||
          relative.split('/').contains('..')) {
        continue;
      }
      final target = File('${staging.absolute.path}/$relative');
      await target.parent.create(recursive: true);
      await target.writeAsBytes(entry.value, flush: true);
    }
    if (scanSmartLoadDirectory(staging).isEmpty) {
      await staging.delete(recursive: true);
      return const [];
    }
  } catch (_) {
    // 失败只清临时目录，旧解包不动。
    await staging.delete(recursive: true).catchError((Object _) => staging);
    rethrow;
  }
  // 换位：旧解包先退到 .smart-old，新包就位后才删旧的；
  // 新包 rename 失败就把旧的搬回来，不留空目录。
  if (await retired.exists()) await retired.delete(recursive: true);
  final hadDestination =
      await FileSystemEntity.type(destinationPath) !=
      FileSystemEntityType.notFound;
  if (hadDestination) {
    // destination 正常是目录；万一是残留文件/链接也一并退位。
    if (await FileSystemEntity.isDirectory(destinationPath)) {
      await destination.rename(retired.path);
    } else {
      await File(destinationPath).rename(retired.path);
    }
  }
  try {
    await staging.rename(destinationPath);
  } catch (_) {
    if (hadDestination && !await destination.exists()) {
      await retired.rename(destinationPath);
    }
    rethrow;
  }
  if (hadDestination) {
    await retired.delete(recursive: true).catchError((Object _) => retired);
  }
  return scanSmartLoadDirectory(destination);
}
