import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;

import '../app_language.dart';
import '../core_bridge.dart' show AppRepository;
import '../local_resources.dart'
    show localResourceRootPaths, refreshLocalResources;
import '../local_store.dart';

/// 完全同步（312，Jordan定版）：手机/电视双向一模一样。
/// 范围：观看记录/收藏（既有合并引擎）、影视配置地址、
/// mihomo订阅+自启+本地配置、Candy/py 与 Candy/js 脚本。
/// 不含：管理员密码、设备信任令牌、显示形态、mihomo内核
/// 文件与端口/密钥（设备相关，各端自己下本机架构内核）。
///
/// 收敛口径：配置/mihomo按更新时刻新者胜（同刻发起端胜）；
/// 脚本逐文件三方合并（上次同步清单为基线：单边删除+
/// 另一边未改=删除传播，删除+另一边改过=保留改过版，
/// 双边都改=新者胜）；记录按剧合并。合并结果回传发起
/// 端再应用，两端最终一致。扫码推送为单向镜像：接收端
/// 脚本/配置/mihomo与发送端一模一样（确认文案明示）。
const fullSyncMaxScripts = 500;
const fullSyncMaxScriptBytes = 16 * 1024 * 1024;
const fullSyncMaxTotalBytes = 32 * 1024 * 1024;
const fullSyncManifestKey = 'fullSync.scriptManifest';
const fullSyncMihomoUpdatedKey = 'fullSync.mihomoUpdatedAt';

class FullSyncScript {
  const FullSyncScript({
    required this.path,
    required this.content,
    required this.modifiedAt,
    required this.sha256,
  });
  final String path; // py/xxx.py 或 js/sub/xxx.js
  final String content; // base64
  final int modifiedAt;
  final String sha256;
  Map<String, Object?> toJson() => {
    'path': path,
    'content': content,
    'modifiedAt': modifiedAt,
    'sha256': sha256,
  };
  static FullSyncScript? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final path = raw['path']?.toString() ?? '';
    final content = raw['content']?.toString() ?? '';
    if (!isValidFullSyncScriptPath(path)) return null;
    List<int> bytes;
    try {
      bytes = base64Decode(content);
    } catch (_) {
      return null;
    }
    if (bytes.length > fullSyncMaxScriptBytes) return null;
    final hash = crypto.sha256.convert(bytes).toString();
    if (raw['sha256']?.toString() != hash) return null;
    return FullSyncScript(
      path: path,
      content: content,
      modifiedAt: clampFullSyncTimestamp(
        (raw['modifiedAt'] as num?)?.toInt() ?? 0,
      ),
      sha256: hash,
    );
  }
}

bool isValidFullSyncScriptPath(String path) {
  if (path.length > 256 || path.contains(r'\') || path.startsWith('/')) {
    return false;
  }
  final parts = path.split('/');
  if (parts.length < 2 || parts.length > 6) return false;
  final dir = parts.first.toLowerCase();
  if (dir != 'py' && dir != 'js') return false;
  if (parts.any(
    (part) =>
        part.isEmpty ||
        part == '.' ||
        part == '..' ||
        part.startsWith('.') ||
        part.codeUnits.any((u) => u < 0x20 || u == 0x7f),
  )) {
    return false;
  }
  final name = parts.last.toLowerCase();
  return dir == 'py' ? name.endsWith('.py') : name.endsWith('.js');
}

class FullSyncPayload {
  const FullSyncPayload({
    this.vodConfig = '',
    this.vodConfigUpdatedAt = 0,
    this.mihomoSubscription = '',
    this.mihomoAutoStart = false,
    this.mihomoLocalConfig = '',
    this.mihomoUpdatedAt = 0,
    this.scripts = const [],
    this.baseManifest = const {},
  });
  final String vodConfig;
  final int vodConfigUpdatedAt;
  final String mihomoSubscription;
  final bool mihomoAutoStart;
  final String mihomoLocalConfig;
  final int mihomoUpdatedAt;
  final List<FullSyncScript> scripts;
  final Map<String, String> baseManifest;

  Map<String, Object?> toJson() => {
    'schema': 1,
    'vodConfig': vodConfig,
    'vodConfigUpdatedAt': vodConfigUpdatedAt,
    'mihomo': {
      'subscriptionUrl': mihomoSubscription,
      'autoStart': mihomoAutoStart,
      'localConfig': mihomoLocalConfig,
      'updatedAt': mihomoUpdatedAt,
    },
    'scripts': [for (final s in scripts) s.toJson()],
    'baseManifest': baseManifest,
  };

  static FullSyncPayload? fromJson(Object? raw) {
    if (raw is! Map || raw['schema'] != 1) return null;
    final mihomo = raw['mihomo'] is Map ? raw['mihomo'] as Map : const {};
    final scripts = <FullSyncScript>[];
    final seenPaths = <String>{};
    var total = 0;
    final rawScripts = raw['scripts'];
    if (rawScripts is List) {
      if (rawScripts.length > fullSyncMaxScripts) return null;
      for (final row in rawScripts) {
        final script = FullSyncScript.fromJson(row);
        if (script == null || !seenPaths.add(script.path.toLowerCase())) {
          return null;
        }
        total += base64Decode(script.content).length;
        if (total > fullSyncMaxTotalBytes) return null;
        scripts.add(script);
      }
    }
    final base = <String, String>{};
    if (raw['baseManifest'] is Map &&
        (raw['baseManifest'] as Map).length <= fullSyncMaxScripts * 2) {
      for (final e in (raw['baseManifest'] as Map).entries) {
        if (e.key is String &&
            e.value is String &&
            isValidFullSyncScriptPath(e.key as String)) {
          base[(e.key as String).toLowerCase()] = e.value as String;
        }
      }
    }
    final local = mihomo['localConfig']?.toString() ?? '';
    if (local.length > 8 * 1024 * 1024) return null;
    final vod = raw['vodConfig']?.toString() ?? '';
    final sub = mihomo['subscriptionUrl']?.toString() ?? '';
    bool badText(String v) =>
        v.length > 4096 || v.codeUnits.any((u) => u < 0x20 || u == 0x7f);
    // 影视配置可能是本地路径只限长/控制字符；订阅必须是
    // http/https，坏订阅不能误报成本机不支持。
    if (badText(vod) ||
        badText(sub) ||
        (sub.isNotEmpty &&
            !sub.startsWith('http://') &&
            !sub.startsWith('https://'))) {
      return null;
    }
    return FullSyncPayload(
      vodConfig: vod,
      vodConfigUpdatedAt: clampFullSyncTimestamp(
        (raw['vodConfigUpdatedAt'] as num?)?.toInt() ?? 0,
      ),
      mihomoSubscription: sub,
      mihomoAutoStart: mihomo['autoStart'] == true,
      mihomoLocalConfig: local,
      mihomoUpdatedAt: clampFullSyncTimestamp(
        (mihomo['updatedAt'] as num?)?.toInt() ?? 0,
      ),
      scripts: scripts,
      baseManifest: base,
    );
  }
}

/// 时间戳钳制：一台设备时钟快很多时，未来时间戳会让
/// 之后真实编辑永远输；超本机7天按本机现在计。
int clampFullSyncTimestamp(int value) {
  final now = DateTime.now().millisecondsSinceEpoch;
  if (value < 0) return 0;
  return value > now + 7 * 24 * 3600 * 1000 ? now : value;
}

/// 空值永不覆盖非空（312自查P0）：新装/读不到的空与
/// 主动清空分不清，传播清空会误清对方接口/订阅且站点
/// 清不干净；清空只在本机做，不同步传播。双非空新者
/// 胜、同刻发起端(remote)胜；一空一非空非空胜。
bool _remoteWins(String local, int localAt, String remote, int remoteAt) {
  if (remote.isEmpty && local.isNotEmpty) return false;
  if (local.isEmpty && remote.isNotEmpty) return true;
  return remoteAt >= localAt;
}

/// 脚本三方合并：返回合并后脚本集（两端应用同一集即一致）。
List<FullSyncScript> mergeFullSyncScripts(
  List<FullSyncScript> local,
  List<FullSyncScript> remote,
  Map<String, String> baseLocal,
  Map<String, String> baseRemote,
) {
  final byLocal = {for (final s in local) s.path.toLowerCase(): s};
  final byRemote = {for (final s in remote) s.path.toLowerCase(): s};
  final base = {
    for (final e in baseRemote.entries) e.key.toLowerCase(): e.value,
    for (final e in baseLocal.entries) e.key.toLowerCase(): e.value,
  };
  final keys = {...byLocal.keys, ...byRemote.keys};
  final out = <FullSyncScript>[];
  for (final key in keys) {
    final a = byLocal[key];
    final b = byRemote[key];
    if (a != null && b != null) {
      if (a.sha256 == b.sha256) {
        out.add(a.modifiedAt >= b.modifiedAt ? a : b);
      } else {
        // 双边都改/无基线冲突：新者胜，同刻发起端(remote)胜。
        out.add(b.modifiedAt >= a.modifiedAt ? b : a);
      }
      continue;
    }
    final only = (a ?? b)!;
    final baseHash = base[key];
    if (baseHash != null && only.sha256 == baseHash) {
      // 上次同步后单边删除、另一边未改：删除传播。
      continue;
    }
    out.add(only);
  }
  out.sort((x, y) => x.path.compareTo(y.path));
  return out;
}

/// 合并两份完全同步载荷（remote=发起端，同刻胜）。
FullSyncPayload mergeFullSync(FullSyncPayload local, FullSyncPayload remote) {
  final vodRemoteWins = _remoteWins(
    local.vodConfig,
    local.vodConfigUpdatedAt,
    remote.vodConfig,
    remote.vodConfigUpdatedAt,
  );
  final localMihomoKey =
      local.mihomoSubscription.isNotEmpty || local.mihomoLocalConfig.isNotEmpty
      ? 'x'
      : '';
  final remoteMihomoKey =
      remote.mihomoSubscription.isNotEmpty ||
          remote.mihomoLocalConfig.isNotEmpty
      ? 'x'
      : '';
  final mihomoRemoteWins = _remoteWins(
    localMihomoKey,
    local.mihomoUpdatedAt,
    remoteMihomoKey,
    remote.mihomoUpdatedAt,
  );
  final scripts = mergeFullSyncScripts(
    local.scripts,
    remote.scripts,
    local.baseManifest,
    remote.baseManifest,
  );
  return FullSyncPayload(
    vodConfig: vodRemoteWins ? remote.vodConfig : local.vodConfig,
    vodConfigUpdatedAt: vodRemoteWins
        ? remote.vodConfigUpdatedAt
        : local.vodConfigUpdatedAt,
    mihomoSubscription: mihomoRemoteWins
        ? remote.mihomoSubscription
        : local.mihomoSubscription,
    mihomoAutoStart: mihomoRemoteWins
        ? remote.mihomoAutoStart
        : local.mihomoAutoStart,
    mihomoLocalConfig: mihomoRemoteWins
        ? remote.mihomoLocalConfig
        : local.mihomoLocalConfig,
    mihomoUpdatedAt: mihomoRemoteWins
        ? remote.mihomoUpdatedAt
        : local.mihomoUpdatedAt,
    scripts: scripts,
    baseManifest: {for (final s in scripts) s.path.toLowerCase(): s.sha256},
  );
}

Map<String, String> readFullSyncManifest(LocalStore store) {
  try {
    final raw = store.preferences.getString(fullSyncManifestKey);
    if (raw == null || raw.isEmpty) return {};
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return {};
    return {
      for (final e in decoded.entries)
        if (e.key is String && e.value is String)
          (e.key as String).toLowerCase(): e.value as String,
    };
  } catch (_) {
    return {};
  }
}

Future<void> stampFullSyncMihomo(LocalStore store) => store.preferences.setInt(
  fullSyncMihomoUpdatedKey,
  DateTime.now().millisecondsSinceEpoch,
);

/// 收集本机完全同步载荷：配置地址、mihomo、py/js脚本。
Future<FullSyncPayload> collectFullSync(
  LocalStore store,
  AppRepository repository,
) async {
  var subscription = '';
  var localConfig = '';
  var autoStart = false;
  try {
    subscription = await repository.mihomoSubscriptionUrl();
    localConfig = await repository.mihomoLocalConfig();
    autoStart = (await repository.mihomoStatus()).autoStart;
  } catch (failure) {
    // 内核不支持的平台（如iOS）订阅为空不挡其余；读失败
    // 不能当空镜像过去清对方订阅，整单中止明示。
    if (!failure.toString().contains('不支持')) {
      throw StateError(tr('mihomo订阅读取失败，完全同步已停止：{0}', [failure]));
    }
  }
  final scripts = <FullSyncScript>[];
  var total = 0;
  final seen = <String>{};
  for (final rootPath in await localResourceRootPaths()) {
    for (final dirName in ['py', 'js']) {
      final dir = Directory(p.join(rootPath, dirName));
      if (!dir.existsSync()) continue;
      List<FileSystemEntity> entities;
      try {
        entities = dir.listSync(recursive: true, followLinks: false);
      } catch (failure) {
        // 读不到不能当没有脚本：镜像会删光对方脚本。
        throw StateError(tr('脚本目录读取失败，完全同步已停止（检查文件访问权限）：{0}', [failure]));
      }
      for (final entity in entities) {
        if (entity is! File) continue;
        final relative = p
            .relative(entity.path, from: rootPath)
            .replaceAll(r'\', '/');
        // 目录大小写变体归一到 py/js，文件名保留。
        final parts = relative.split('/');
        parts[0] = dirName;
        final path = parts.join('/');
        if (!isValidFullSyncScriptPath(path)) continue;
        if (!seen.add(path.toLowerCase())) continue;
        final stat = entity.statSync();
        if (stat.size > fullSyncMaxScriptBytes) {
          throw StateError(tr('脚本 {0} 太大，完全同步已停止，请先整理', [path]));
        }
        total += stat.size;
        if (total > fullSyncMaxTotalBytes ||
            scripts.length >= fullSyncMaxScripts) {
          throw StateError(tr('脚本太多或太大，完全同步已停止，请先整理 Candy/py 与 Candy/js'));
        }
        final bytes = await entity.readAsBytes();
        scripts.add(
          FullSyncScript(
            path: path,
            content: base64Encode(bytes),
            modifiedAt: stat.modified.millisecondsSinceEpoch,
            sha256: crypto.sha256.convert(bytes).toString(),
          ),
        );
      }
    }
  }
  scripts.sort((a, b) => a.path.compareTo(b.path));
  return FullSyncPayload(
    vodConfig: store.vodConfigAddress,
    vodConfigUpdatedAt: store.vodConfigUpdatedAt,
    mihomoSubscription: subscription,
    mihomoAutoStart: autoStart,
    mihomoLocalConfig: localConfig,
    mihomoUpdatedAt: store.preferences.getInt(fullSyncMihomoUpdatedKey) ?? 0,
    scripts: scripts,
    baseManifest: readFullSyncManifest(store),
  );
}

/// 应用完全同步载荷到本机（镜像脚本集：载荷没有的本机
/// 脚本删除）。返回摘要文案。配置地址载入由调用方在
/// 本函数后按 vodConfig 变化决定（需 repository 载站点）。
Future<String> applyFullSync(
  LocalStore store,
  AppRepository repository,
  FullSyncPayload payload,
) async {
  final roots = await localResourceRootPaths();
  final wanted = {for (final s in payload.scripts) s.path.toLowerCase(): s};
  var written = 0;
  var deleted = 0;
  // 删除/覆盖前备份一份到 Candy/.full-sync-backup/<时刻>/
  // （隐藏目录不参与脚本扫描），误删可手动找回；只留
  // 最近一份，旧备份先清。
  final backupRoot = Directory(p.join(roots.first, '.full-sync-backup'));
  Directory? backupDir;
  Future<void> backupFile(File file, String relative) async {
    try {
      if (!await file.exists()) return;
      backupDir ??= Directory(
        p.join(
          backupRoot.path,
          DateTime.now().millisecondsSinceEpoch.toString(),
        ),
      );
      final target = File(p.join(backupDir!.path, relative));
      await target.parent.create(recursive: true);
      await file.copy(target.path);
    } catch (_) {}
  }

  try {
    if (await backupRoot.exists()) {
      final olds = backupRoot.listSync().whereType<Directory>().toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      for (final old in olds) {
        await old.delete(recursive: true);
      }
    }
  } catch (_) {}
  // 先写新/改脚本（原子落盘在 writeLocalResourceFile 外层
  // 补 tmp 语义：直接写主目录，旧目录同名副本一并清，
  // 防遮蔽/复活）。
  for (final script in payload.scripts) {
    final bytes = base64Decode(script.content);
    // 原子写主目录（同步镜像不走添加爬虫的内容拒绝：
    // 对方已在用的脚本原样过来，路径/哈希已校验）。
    final target0 = File(p.join(roots.first, script.path));
    if (await target0.exists()) {
      final existing = await target0.readAsBytes();
      if (crypto.sha256.convert(existing).toString() == script.sha256) {
        continue;
      }
      await backupFile(target0, script.path);
    }
    await target0.parent.create(recursive: true);
    final tmp = File('${target0.path}.tmp-sync');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(target0.path);
    final target = File(p.join(roots.first, script.path));
    try {
      await target.setLastModified(
        DateTime.fromMillisecondsSinceEpoch(script.modifiedAt),
      );
    } catch (_) {}
    written++;
  }
  // 删除载荷没有的本机脚本（全部扫描目录，防旧目录复活）。
  for (final rootPath in roots) {
    for (final dirName in ['py', 'js']) {
      final dir = Directory(p.join(rootPath, dirName));
      if (!dir.existsSync()) continue;
      List<FileSystemEntity> entities;
      try {
        entities = dir.listSync(recursive: true, followLinks: false);
      } catch (_) {
        continue;
      }
      for (final entity in entities) {
        if (entity is! File) continue;
        final relative = p
            .relative(entity.path, from: rootPath)
            .replaceAll(r'\', '/');
        final parts = relative.split('/');
        parts[0] = dirName;
        final path = parts.join('/');
        if (!isValidFullSyncScriptPath(path)) continue;
        if (wanted.containsKey(path.toLowerCase())) {
          // 旧目录同名副本清掉，只留主目录一份。
          if (rootPath != roots.first) {
            await backupFile(entity, path);
            try {
              await entity.delete();
            } catch (_) {}
          }
          continue;
        }
        await backupFile(entity, path);
        try {
          await entity.delete();
          deleted++;
        } catch (_) {}
      }
    }
  }
  // mihomo：订阅+自启+本地配置一并应用；内核不支持时
  // 明示跳过不挡脚本/记录。
  var mihomoNote = '';
  if (payload.mihomoSubscription.isEmpty && payload.mihomoLocalConfig.isEmpty) {
    // 空不传播清空（见merge口径）：保留本机订阅/本地配置。
    mihomoNote = tr('对方无mihomo订阅，已保留本机订阅');
  } else {
    try {
      await repository.mihomoAction(
        'mihomoSaveSettings',
        input: {
          'mihomo': {
            'subscriptionUrl': payload.mihomoSubscription,
            'autoStart': payload.mihomoAutoStart,
          },
        },
      );
      if (payload.mihomoLocalConfig.isNotEmpty) {
        await repository.mihomoAction(
          'mihomoSaveLocalConfig',
          input: {'message': payload.mihomoLocalConfig},
        );
      } else if (payload.mihomoSubscription.isNotEmpty) {
        // 订阅为源：拉取转换使本机配置与对方一致；拉取失败
        // 地址已同步，文案明示稍后在mihomo页点更新订阅。
        try {
          await repository.mihomoAction('mihomoUpdateSubscription');
        } catch (_) {
          mihomoNote = tr('mihomo订阅地址已同步，拉取失败请稍后点更新订阅');
        }
      }
      if (payload.mihomoUpdatedAt > 0) {
        await store.preferences.setInt(
          fullSyncMihomoUpdatedKey,
          payload.mihomoUpdatedAt,
        );
      }
      if (mihomoNote.isEmpty) {
        var running = false;
        try {
          running = (await repository.mihomoStatus()).running;
        } catch (_) {}
        mihomoNote = running
            ? tr('mihomo订阅已同步')
            : tr('mihomo订阅已同步，去设置›高级›代理内核点一键开启后生效');
      }
    } catch (failure) {
      mihomoNote = failure.toString().contains('不支持')
          ? tr('本机不支持mihomo，订阅未应用')
          : tr('mihomo订阅应用失败：{0}', [failure]);
    }
  }
  await store.preferences.setString(
    fullSyncManifestKey,
    jsonEncode({
      for (final s in payload.scripts) s.path.toLowerCase(): s.sha256,
    }),
  );
  await refreshLocalResources();
  final py = payload.scripts.where((s) => s.path.startsWith('py/')).length;
  final js = payload.scripts.length - py;
  return tr('脚本 Python {0} 个、JS {1} 个已一致（写入 {2}、删除 {3}）；{4}', [
    py,
    js,
    written,
    deleted,
    mihomoNote,
  ]);
}
