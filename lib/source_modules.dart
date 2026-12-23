import 'app_language.dart';
import 'models.dart';

/// 已知需登录才能用的模块（实测声明 account 能力且不登录播不了）。
/// Jordan 决定需登录的不要了：默认过滤隐藏，模块中心可开关显示。
/// 新模块应在 manifest / 在线索引里声明 requiresLogin: true，
/// 不必再往这个清单里加。
const knownLoginModuleIds = {'sorani'};

bool isLoginModuleId(String id) => knownLoginModuleIds.contains(id);

String get loginModuleOfflineHint => tr('该站源需登录，已下线，请切换其他站源');

/// 宽松字段解析：上游/旧版数据里同一字段写法不统一
/// （数字写成字符串、布尔写成 0/1、单值不套数组），
/// 严格 `as` 强转会让整个模块/索引条目解析抛错。
/// 与 Go 核心 module_compat.go 同口径。
String flexModuleString(Object? value) => switch (value) {
  final String text => text.trim(),
  final num number => number.toString(),
  final bool flag => flag.toString(),
  _ => '',
};

int flexModuleInt(Object? value, int fallback) => switch (value) {
  final int number => number,
  final num number => number.toInt(),
  final bool flag => flag ? 1 : 0,
  final String text =>
    int.tryParse(text.trim()) ??
        double.tryParse(text.trim())?.toInt() ??
        switch (text.trim().toLowerCase()) {
          'true' || 'yes' || 'on' => 1,
          'false' || 'no' || 'off' => 0,
          _ => fallback,
        },
  _ => fallback,
};

bool flexModuleBool(Object? value, {bool fallback = false}) => switch (value) {
  final bool flag => flag,
  final num number => number != 0,
  final String text => switch (text.trim().toLowerCase()) {
    'true' || 'yes' || 'on' || '1' => true,
    'false' || 'no' || 'off' || '0' || '' => false,
    _ => fallback,
  },
  _ => fallback,
};

List<String> flexModuleStringList(Object? value) => switch (value) {
  final List items => [
    for (final item in items)
      if (flexModuleString(item).isNotEmpty) flexModuleString(item),
  ],
  final String text => [
    for (final part in text.split(RegExp(r'[,;，\n]')))
      if (part.trim().isNotEmpty) part.trim(),
  ],
  _ => const [],
};

class DynamicHostPolicy {
  const DynamicHostPolicy({
    required this.mode,
    this.sources = const [],
    this.max = 4,
    this.httpsOnly = true,
    this.includeSubdomains = false,
    this.active = const [],
  });
  factory DynamicHostPolicy.fromJson(Map<String, dynamic> json) =>
      DynamicHostPolicy(
        mode: flexModuleString(json['mode'] ?? json['type']).toLowerCase(),
        sources: flexModuleStringList(json['sources'] ?? json['source']),
        max: flexModuleInt(json['max'] ?? json['limit'], 4),
        httpsOnly: flexModuleBool(
          json['httpsOnly'] ?? json['https_only'],
          fallback: true,
        ),
        includeSubdomains: flexModuleBool(
          json['includeSubdomains'] ?? json['include_subdomains'],
        ),
        active: flexModuleStringList(json['active']),
      );
  final String mode;
  final List<String> sources;
  final int max;
  final bool httpsOnly;
  final bool includeSubdomains;
  final List<String> active;

  bool get isScript => mode == 'script';
  bool get isDiscovered => mode == 'discovered';
}

class SourceModule {
  const SourceModule({
    required this.id,
    required this.name,
    this.version = '',
    this.description = '',
    this.api = 1,
    this.hosts = const [],
    this.dynamicHosts,
    this.capabilities = const [],
    this.adult = false,
    this.requiresLogin = false,
    this.installed = false,
    this.bundled = false,
    this.bundledOriginal = true,
    this.previous = '',
    this.token = '',
    this.error = '',
    this.runtime = '',
    this.configUrl = '',
    this.siteType = 0,
  });
  factory SourceModule.fromJson(Map<String, dynamic> json) => SourceModule(
    id: flexModuleString(json['id'] ?? json['moduleId'] ?? json['key']),
    name: flexModuleString(json['name'] ?? json['title']),
    version: flexModuleString(json['version'] ?? json['ver']),
    description: flexModuleString(json['description'] ?? json['desc']),
    api: flexModuleInt(json['api'] ?? json['apiVersion'], 1),
    hosts: flexModuleStringList(json['hosts'] ?? json['host']),
    dynamicHosts: json['dynamicHosts'] is Map
        ? DynamicHostPolicy.fromJson(
            Map<String, dynamic>.from(json['dynamicHosts'] as Map),
          )
        : null,
    capabilities: flexModuleStringList(
      json['capabilities'] ?? json['capability'],
    ),
    adult: flexModuleBool(json['adult'] ?? json['isAdult'] ?? json['nsfw']),
    requiresLogin: flexModuleBool(
      json['requiresLogin'] ?? json['requires_login'] ?? json['loginRequired'],
    ),
    installed: flexModuleBool(json['installed']),
    bundled: flexModuleBool(json['bundled']),
    bundledOriginal: flexModuleBool(json['bundledOriginal'], fallback: true),
    previous: flexModuleString(json['previous']),
    token: flexModuleString(json['token']),
    error: flexModuleString(json['error']),
    runtime: flexModuleString(json['runtime']),
    configUrl: flexModuleString(
      json['configUrl'] ?? json['configURL'] ?? json['config_url'],
    ),
    siteType: flexModuleInt(json['siteType'], 0),
  );
  final String id;
  final String name;
  final String version;
  final String description;
  final int api;
  final List<String> hosts;
  final DynamicHostPolicy? dynamicHosts;
  final List<String> capabilities;
  final bool adult;

  /// manifest 声明需登录（requiresLogin）或能力含 requiresLogin。
  final bool requiresLogin;
  final bool installed;

  /// 这个标识在安装包里自带（内置站源）。
  final bool bundled;

  /// 内置原版（不可删除）；同名替换版为 false，卸载恢复原版。
  final bool bundledOriginal;
  final String previous;
  final String token;
  final String error;

  /// 模块运行时：空/js 为糖果模块，catvod-js 为 FongMi JS 爬虫，
  /// catvod-python 为 Python 爬虫（安卓/PC 内置引擎）。
  final String runtime;

  /// 爬虫站点所属的订阅配置地址（导入时记录），普通模块为空。
  final String configUrl;

  /// 影视配置站点 type：type4 在线接口为 4。它与 JS 爬虫
  /// 共用 catvod-js 运行时，靠这个字段分类，普通模块为 0。
  final int siteType;

  /// 需登录模块：声明或已知清单命中。account 能力只是支持登录
  /// （如红果设备注册），不算需登录。
  bool get loginRequired =>
      requiresLogin ||
      capabilities.contains('requiresLogin') ||
      isLoginModuleId(id);

  bool get isCatvod => runtime == 'catvod-js' || runtime == 'catvod-python';
  bool get isAndroidSpider => runtime == 'catvod-python';

  /// type1/type4 在线接口：不是模块也不是 JS 爬虫，单独分类。
  bool get isOnlineType4 =>
      runtime == 'catvod-js' && (siteType == 1 || siteType == 4);
}

/// 接口站点（影视配置载入的 Python/JS/type4 站）统一成站源：
/// 全部站源弹窗与影视配置站点同一份列表，不再只有模块站源。
/// 已装才发布；同 id 时原生/安卓爬虫的完整站源优先（见 core_bridge）。
SourceSite? catvodModuleSourceSite(SourceModule module) {
  if (!module.isCatvod || !module.installed || module.id.isEmpty) return null;
  return SourceSite(
    module.id,
    module.name,
    module.description,
    group: 'catvod',
    groupLabel: tr('接口站点'),
    pagedSearch: module.capabilities.contains('search'),
    quickSearch: module.capabilities.contains('quickSearch'),
    recommends: true,
    adult: module.adult,
    vipPrompt: false,
  );
}

/// 首页选站源的分类标签：模块/Python/JS 与 Candy 目录
/// modules、py、js 三文件夹对应；type4 是在线接口，不是
/// 模块也不是 JS 爬虫，单独归「在线」，不挤进 JS。
String sourceFolderGroup(SourceModule module) {
  if (module.isOnlineType4) return tr('在线');
  return switch (module.runtime) {
    'catvod-python' => 'Python',
    'catvod-js' => 'JS',
    _ => tr('模块'),
  };
}

/// 分类标签固定顺序：站源弹窗常显这四签，不设「全部」
/// （站源多时全量列表加载慢且难找），某一类暂时为空也
/// 显示，不因只剩模块站源就整排消失。
List<String> get sourceFolderGroups => [tr('模块'), 'Python', 'JS', tr('在线')];

/// 统一站源列表补漏：已装接口站（本地 py/js、远程接口站）
/// 若还没进站源表（表过期/发布漏掉），从模块列表补出来，
/// 与影视配置站点同一份，不再弹窗里只有模块站源。
/// [existingIds] 已在表里的不重复；[enabled] 为启用判定。
List<SourceSite> missingCatvodSources(
  List<SourceModule> modules, {
  required Set<String> existingIds,
  required bool Function(String id) enabled,
}) => [
  for (final module in modules)
    if (!existingIds.contains(module.id) && enabled(module.id))
      ?catvodModuleSourceSite(module),
];

/// 站源类型标注，与影视配置站点列表同口径。
String sourceModuleTypeLabel(SourceModule module) {
  if (module.isOnlineType4) return tr('在线接口');
  return switch (module.runtime) {
    'catvod-python' => tr('Python 爬虫'),
    'catvod-js' => tr('JS 爬虫'),
    _ => module.bundled ? tr('内置站源') : tr('模块站源'),
  };
}

String describeDynamicHostPolicy(SourceModule module) {
  final policy = module.dynamicHosts;
  if (policy == null) return '';
  final protocol = policy.httpsOnly ? 'HTTPS' : 'HTTP / HTTPS';
  final summary = policy.isScript
      ? (policy.includeSubdomains
            ? tr('模块可自行注册任意 {0} 公网域名及子域名（最多 {1} 个），请仅安装信任来源的模块', [
                protocol,
                policy.max,
              ])
            : tr('模块可自行注册任意 {0} 公网域名（最多 {1} 个），请仅安装信任来源的模块', [
                protocol,
                policy.max,
              ]))
      : (policy.includeSubdomains
            ? tr('由 {0} 动态发现的 {1} 公网域名及子域名（最多 {2} 个）', [
                policy.sources.join(tr('、')),
                protocol,
                policy.max,
              ])
            : tr('由 {0} 动态发现的 {1} 公网域名（最多 {2} 个）', [
                policy.sources.join(tr('、')),
                protocol,
                policy.max,
              ]));
  if (!module.capabilities.contains('account')) return summary;
  return '$summary\n${tr('注意：该模块支持账号登录，账号凭证可能发往动态域名')}';
}

bool isDynamicHostWarning(SourceModule module) {
  final policy = module.dynamicHosts;
  if (policy == null) return false;
  return policy.isScript ||
      !policy.httpsOnly ||
      module.capabilities.contains('account');
}

class ModuleIndexEntry {
  const ModuleIndexEntry({
    required this.id,
    required this.name,
    required this.version,
    this.description = '',
    this.repo = '',
    this.adult = false,
    this.requiresLogin = false,
    this.bundled = false,
    this.manifestHash = '',
    this.codeHash = '',
  });
  factory ModuleIndexEntry.fromJson(Map<String, dynamic> json) {
    final hashes = json['sha256'] ?? json['hashes'] ?? json['checksums'];
    String hashOf(List<String> keys) {
      if (hashes is! Map) return '';
      for (final key in keys) {
        final value = flexModuleString(hashes[key]);
        if (value.isNotEmpty) return value.toLowerCase();
      }
      return '';
    }

    return ModuleIndexEntry(
      id: flexModuleString(json['id'] ?? json['moduleId'] ?? json['key']),
      name: flexModuleString(json['name'] ?? json['title']),
      version: flexModuleString(json['version'] ?? json['ver']),
      description: flexModuleString(json['description'] ?? json['desc']),
      repo: flexModuleString(json['repo'] ?? json['repository']),
      adult: flexModuleBool(json['adult'] ?? json['isAdult'] ?? json['nsfw']),
      requiresLogin: flexModuleBool(
        json['requiresLogin'] ??
            json['requires_login'] ??
            json['loginRequired'],
      ),
      bundled: flexModuleBool(json['bundled']),
      manifestHash: hashOf(const ['manifest.json', 'manifest']),
      codeHash: hashOf(const ['main.js', 'main', 'code', 'entry']),
    );
  }
  final String id;
  final String name;
  final String version;
  final String description;
  final String repo;
  final bool adult;

  /// 在线索引声明需登录（requiresLogin: true）。
  final bool requiresLogin;
  final bool bundled;
  final String manifestHash;
  final String codeHash;

  bool get loginRequired => requiresLogin || isLoginModuleId(id);
}

class ModuleCode {
  const ModuleCode({
    required this.id,
    required this.name,
    required this.version,
    required this.manifest,
    required this.code,
  });
  factory ModuleCode.fromJson(Map<String, dynamic> json) => ModuleCode(
    id: flexModuleString(json['id']),
    name: flexModuleString(json['name'] ?? json['title']),
    version: flexModuleString(json['version'] ?? json['ver']),
    manifest: json['manifest'] is String ? json['manifest'] as String : '',
    code: json['code'] is String ? json['code'] as String : '',
  );
  final String id;
  final String name;
  final String version;
  final String manifest;
  final String code;
}

class ModuleStore {
  const ModuleStore(
    this.entries, {
    this.warning = '',
    this.indexSignature = '',
  });
  final List<ModuleIndexEntry> entries;
  final String warning;

  /// 在线索引签名状态：verified（已验签）/ unsigned（未签名，warning
  /// 已带用户可见提示）/ 空（未取到在线索引）。
  final String indexSignature;
}

/// 在线仓库刷新保留口径：同一仓库刷新拿到空索引时保留旧列表，
/// 不先清后拉把整表刷没；切仓库（地址不同）不保留旧仓列表。
ModuleStore keepModuleIndexOnRefresh(
  ModuleStore? current,
  String? loadedUrl,
  String url,
  ModuleStore fresh,
) {
  if (fresh.entries.isEmpty &&
      current != null &&
      current.entries.isNotEmpty &&
      loadedUrl == url) {
    return current;
  }
  return fresh;
}

bool isNewerModuleVersion(String latest, String installed) {
  // 版本写法宽松：v 前缀、少段（1.2）、-beta/+build 后缀
  // 都可比，与 Go 核心 parseModuleVersionParts 同口径。
  List<int>? parse(String version) {
    var text = version.trim();
    if (text.startsWith('v') || text.startsWith('V')) {
      text = text.substring(1);
    }
    final suffix = text.indexOf(RegExp(r'[-+]'));
    if (suffix >= 0) text = text.substring(0, suffix);
    if (text.isEmpty) return null;
    final parts = text.split('.').map(int.tryParse).toList();
    if (parts.length > 4 || parts.contains(null)) return null;
    return parts.cast<int>();
  }

  final next = parse(latest);
  final current = parse(installed);
  if (next == null) return false;
  if (current == null) return latest != installed;
  final length = next.length > current.length ? next.length : current.length;
  for (var index = 0; index < length; index++) {
    final a = index < next.length ? next[index] : 0;
    final b = index < current.length ? current[index] : 0;
    if (a != b) return a > b;
  }
  return false;
}

Map<String, String> get moduleCapabilityNames => {
  'search': tr('搜索'),
  'account': tr('账号登录'),
  'suggestions': tr('搜索联想'),
  'recommendations': tr('推荐'),
  'danmaku': tr('弹幕'),
  'reviews': tr('剧评'),
  'devices': tr('设备注册'),
  'rankings': tr('榜单'),
  'seasons': tr('分季'),
  'cover': tr('封面'),
  'metadata': tr('补充信息'),
  'catalogState': tr('目录状态'),
};

/// FongMi/TVBox 配置里的一个站点；supported 为 false 时 reason 说明原因。
class CatvodSite {
  const CatvodSite({
    required this.raw,
    required this.key,
    required this.name,
    required this.api,
    required this.supported,
    this.type = 0,
    this.reason = '',
    this.adult = false,
    this.idj = false,
    this.idjType = '',
    this.version = '',
    this.subscription = false,
  });

  factory CatvodSite.fromJson(Map<String, dynamic> json) => CatvodSite(
    raw: json,
    key: flexModuleString(json['key'] ?? json['siteKey'] ?? json['id']),
    name: flexModuleString(json['name'] ?? json['title']),
    api: flexModuleString(json['api'] ?? json['url']),
    type: flexModuleInt(json['type'], 0),
    supported: flexModuleBool(json['supported']),
    reason: flexModuleString(json['reason']),
    adult: flexModuleBool(json['adult'] ?? json['isAdult'] ?? json['nsfw']),
    idj: flexModuleBool(json['idj']),
    idjType: flexModuleString(json['idjType']),
    version: flexModuleString(json['version'] ?? json['ver']),
    subscription: flexModuleBool(json['subscription']),
  );

  /// 原始站点 JSON，安装时原样回传核心。
  final Map<String, dynamic> raw;
  final String key;
  final String name;
  final String api;

  /// TVBox 站点类型：3 为爬虫（JS/Python），4 为 JSON 接口站。
  final int type;
  final bool supported;
  final String reason;

  /// 限制级（订阅插件 adult 标记）：选择安装时默认不预选，
  /// 装好后按限制级口径标注/模糊封面。
  final bool adult;

  /// idj1 插件站点（订阅 plugins 合成）。
  final bool idj;
  final String idjType;
  final String version;

  /// 来自订阅（plugins/cms）：载入时弹选择对话框可选装，
  /// 不一次性全装。
  final bool subscription;

  /// Python 爬虫（.py，安卓/PC 内置引擎可装，iOS 不支持；
  /// /py/ 下缺点号的 ...py 同样认，与 Go/Dart 分类对齐）。
  bool get isPython {
    // 显式 type 优先：type1/type4/type0 即使 api 以 .py 结尾
    // 也不是 Python 爬虫（type 缺省时 raw 无 type 键）。
    if (raw.containsKey('type') && type != 3) return false;
    // 与 Go catvodSiteKind / Dart androidSpiderKindOf 同口径：
    // 反斜杠归一、查询串与锚点不算路径、/py/ 下 .txt 与
    // 缺点号的 ...py 同样是 Python 爬虫。
    final path = api
        .split('?')
        .first
        .split('#')
        .first
        .toLowerCase()
        .replaceAll('\\', '/');
    return path.endsWith('.py') ||
        ((path.contains('/py/') || path.startsWith('py/')) &&
            (path.endsWith('.txt') || path.endsWith('py')));
  }
}

String? missingSourceHint(Map<String, int> counts, String unit) {
  final total = counts.values.fold(0, (sum, count) => sum + count);
  return total == 0
      ? null
      : tr('有 {0} {1}来自未安装的站源，在 模块 › 影视配置 载入接口后恢复显示', [total, unit]);
}
