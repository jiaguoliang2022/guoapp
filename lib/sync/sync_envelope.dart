import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../app_language.dart';

/// 同步信封：备份载荷（[LocalStore.exportBackup] 的 JSON 原文）外包
/// 一层时间戳 + 设备标识。WebDAV 云端文件与换机迁移共用同一格式。
///
/// 载荷本身只含用户/追剧/记录/收藏/听歌记录/设置/站源开关/已装模块清单，未加密（含历史与搜索记录），
/// 不含视频文件、影视配置地址、py/js 脚本、mihomo 订阅与任何
/// 密码明文（用户密码在载荷里只有加盐哈希）。
class SyncEnvelope {
  SyncEnvelope({
    required this.updatedAt,
    required this.deviceId,
    required this.deviceName,
    required this.payload,
    String? payloadHash,
  }) : payloadHash = payloadHash ?? syncPayloadHash(payload);

  /// 本次同步内容生成时刻（毫秒，UTC 纪元）。上传时保证严格大于
  /// 已知云端时间戳，时钟偏差不会让新内容看起来比旧云端还旧。
  final int updatedAt;
  final String deviceId;
  final String deviceName;

  /// 备份 JSON 原文。
  final String payload;

  /// 载荷内容指纹（SHA-256）：两台设备同一毫秒写云端时
  /// 时间戳相同、指纹不同，裁决靠它判冲突，不靠时间戳猜。
  final String payloadHash;

  String get fingerprint => payloadHash;

  static const kind = 'candy-sync';
  static const maxBytes = 9 * 1024 * 1024;

  String encode() => jsonEncode({
    'kind': kind,
    'schema': 1,
    'updatedAt': updatedAt,
    'deviceId': deviceId,
    'deviceName': deviceName,
    'payload': payload,
    'payloadHash': payloadHash,
  });

  static SyncEnvelope decode(String content) {
    if (utf8.encode(content).length > maxBytes) {
      throw FormatException(tr('同步数据过大'));
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(content);
    } on FormatException {
      throw FormatException(tr('同步数据无法解析'));
    }
    if (decoded is! Map ||
        decoded['kind'] != kind ||
        decoded['schema'] != 1 ||
        decoded['updatedAt'] is! int ||
        (decoded['updatedAt'] as int) <= 0 ||
        decoded['deviceId'] is! String ||
        (decoded['deviceId'] as String).isEmpty ||
        decoded['payload'] is! String ||
        (decoded['payload'] as String).isEmpty) {
      throw FormatException(tr('不支持的同步数据格式'));
    }
    // 云端时间戳远超本机（>7 天）多半是对方时钟错乱或数据被篡改：
    // 直接拒绝，避免它永远压过本机新数据。
    final updatedAt = decoded['updatedAt'] as int;
    if (updatedAt >
        DateTime.now().millisecondsSinceEpoch +
            const Duration(days: 7).inMilliseconds) {
      throw FormatException(tr('同步数据时间异常，已拒绝'));
    }
    final name = decoded['deviceName'];
    final payload = decoded['payload'] as String;
    // 旧版信封没有指纹：现场算。带了指纹但对不上 = 文件损坏/
    // 被篡改，按损坏处理（界面有覆盖上传自救入口）。
    final declaredHash = decoded['payloadHash'];
    if (declaredHash != null &&
        (declaredHash is! String || declaredHash != syncPayloadHash(payload))) {
      throw FormatException(tr('同步数据无法解析'));
    }
    return SyncEnvelope(
      updatedAt: updatedAt,
      deviceId: decoded['deviceId'] as String,
      deviceName: name is String && name.isNotEmpty
          ? (name.length > 64 ? name.substring(0, 64) : name)
          : tr('其他设备'),
      payload: payload,
      payloadHash: declaredHash as String?,
    );
  }
}

/// 载荷指纹：判断本机自上次同步后是否改过。
String syncPayloadHash(String payload) =>
    sha256.convert(utf8.encode(payload)).toString();

enum SyncDecision {
  /// 本机较新（或云端不存在/比基准旧）：上传，旧云端绝不覆盖本机。
  upload,

  /// 云端较新且本机自基准后未改：下载合并（恢复）。
  download,

  /// 两边一致，无需动作。
  upToDate,

  /// 两边都自基准后改过：冲突，保留本机、等用户选。
  conflict,
}

/// 同步裁决（纯函数，可测）。
///
/// [baseUpdatedAt] 是上次成功同步时云端信封的时间戳（0=从未同步）；
/// [localChanged] 是本机载荷指纹与上次同步指纹是否不同（本机为空
/// 记录时按未改处理，新设备首次连接直接拉云端）。
/// [baseHash] 是上次同步时云端信封的内容指纹（空=旧版没记，
/// 退化为只看时间戳）；[localHash] 是本机当前载荷指纹。
SyncDecision decideSync({
  required int baseUpdatedAt,
  required bool localChanged,
  required SyncEnvelope? remote,
  String baseHash = '',
  String localHash = '',
}) {
  if (remote == null) return SyncDecision.upload;
  // 两边内容已经一致（并发写了同一份/刚恢复完）：不用再传。
  if (localHash.isNotEmpty && localHash == remote.fingerprint) {
    return SyncDecision.upToDate;
  }
  if (remote.updatedAt < baseUpdatedAt) {
    // 云端比基准还旧（被旧副本回滚/误删重传）：以本机为准回传，
    // 本地较新不被旧云端覆盖。
    return SyncDecision.upload;
  }
  if (remote.updatedAt == baseUpdatedAt) {
    // 同一时间戳但指纹与基准不同：另一台设备在同一毫秒
    // 写过云端（或云端被同时间戳副本替换）。本机也改过
    // 就是冲突，不能靠时间戳相等当没事直接覆盖。
    if (baseHash.isNotEmpty && remote.fingerprint != baseHash) {
      return localChanged ? SyncDecision.conflict : SyncDecision.download;
    }
    return localChanged ? SyncDecision.upload : SyncDecision.upToDate;
  }
  // 云端比基准新：本机没改过才自动拉取，两边都改过即冲突。
  return localChanged ? SyncDecision.conflict : SyncDecision.download;
}

/// 备份载荷是否"空记录"：只有一个无密码默认用户且各库皆空。
/// 新装设备首次连接云同步时按未改处理，直接拉云端而不是报冲突。
bool backupPayloadIsEmpty(String payload) {
  try {
    final data = jsonDecode(payload);
    if (data is! Map) return false;
    final profiles = data['profiles'];
    if (profiles is! List || profiles.length != 1) return false;
    final profile = profiles.single;
    if (profile is! Map || profile['admin'] != true) return false;
    if ((profile['pinHash'] as String? ?? '').isNotEmpty) return false;
    final libraries = data['libraries'];
    if (libraries is! Map) return false;
    for (final library in libraries.values) {
      if (library is! Map) return false;
      for (final key in const ['history', 'favorites', 'recentSearches']) {
        final rows = library[key];
        if (rows is List && rows.isNotEmpty) return false;
      }
      final states = library['followStates'];
      if (states is Map && states.isNotEmpty) return false;
      // 只剩删除墓碑也算改过：按空记录拉云端会把已删的带回来。
      final tombstones = library['tombstones'];
      if (tombstones is List && tombstones.isNotEmpty) return false;
      final music = library['music'];
      if (music is Map &&
          const ['scripts', 'playlists', 'favorites'].any(
            (key) => music[key] is List && (music[key] as List).isNotEmpty,
          )) {
        return false;
      }
    }
    final switches = data['sourceSwitches'];
    if (switches is Map && switches.isNotEmpty) return false;
    return true;
  } catch (_) {
    return false;
  }
}
