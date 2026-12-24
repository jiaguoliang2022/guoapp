import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app_language.dart';
import '../lan_util.dart' show isPrivateIpv4, lanTokenMatches;
import '../sync/full_sync.dart' show FullSyncPayload;
import '../sync/migration.dart' show migrationBeaconPort;

/// 智能互联（310 路 G）：同 Wi-Fi 自动发现、点设备一次
/// 双向合并，无同步码/配对码。
///
/// 发现复用换机迁移的 UDP 广播端口（不同 app 标记互不
/// 干扰）；合并走接收端 RemoteReceiver 的 /lan-merge：
/// 发起端带本机备份过去，接收端合并后把合并结果回传，
/// 发起端再合并回传结果——一次点按两端记录收敛（合并
/// 引擎幂等，见 record_merge.dart）。
///
/// 安全口径：只接受私网/回环来源、接收端管理员未锁定；
/// 首次接收端弹窗确认，确认后双方互发记住令牌（接收端
/// 只存令牌哈希），之后免确认；任一端「忘记已记住的
/// 设备」即吊销。令牌只在局域网明文传输，与扫码推送/
/// 换机迁移同口径，不出局域网。
const lanMergeAppTag = 'candy-lan-merge';

/// 发现到的同 Wi-Fi 糖果设备。
class LanMergeDevice {
  const LanMergeDevice({
    required this.id,
    required this.name,
    required this.host,
    required this.port,
    this.ready = true,
  });

  /// 对方设备稳定 id（广播里带，记住设备按它认人，
  /// IP 变化不影响已记住状态）。
  final String id;
  final String name;
  final String host;
  final int port;

  /// 对方当前管理员未锁定、可接收合并。
  final bool ready;

  String get address => '$host:$port';

  @override
  bool operator ==(Object other) =>
      other is LanMergeDevice && other.id == id && other.address == address;

  @override
  int get hashCode => Object.hash(id, address);
}

/// 一次双向合并回传：接收端合并后的备份与接口地址，
/// 以及首次确认后新发的记住令牌（已记住时为 null）。
class LanMergeReply {
  const LanMergeReply({
    required this.backup,
    required this.vodConfig,
    required this.deviceId,
    required this.deviceName,
    required this.message,
    this.token,
    this.fullSync,
  });

  final String backup;
  final String vodConfig;
  final String deviceId;
  final String deviceName;
  final String message;
  final String? token;
  final FullSyncPayload? fullSync;
}

/// 接收端执行合并的结果（app 层回调返回）：合并后现
/// 导出的备份回传发起端，发起端再合并一次即双向收敛。
class LanMergeOutcome {
  const LanMergeOutcome({
    required this.backup,
    required this.vodConfig,
    required this.message,
    this.fullSync,
  });

  final String backup;
  final String vodConfig;
  final String message;
  final FullSyncPayload? fullSync;
}

String _randomHex(int length) {
  final random = Random.secure();
  return List.generate(
    length,
    (_) => '0123456789abcdef'[random.nextInt(16)],
  ).join();
}

/// 本机设备名：主机名优先，取不到按平台给傻瓜名。
String lanMergeDeviceName() {
  final host = Platform.localHostname.trim();
  if (host.isNotEmpty) {
    return host.length > 64 ? host.substring(0, 64) : host;
  }
  return switch (Platform.operatingSystem) {
    'android' => tr('安卓设备'),
    'ios' => 'iPhone/iPad',
    'windows' => 'Windows',
    'macos' => 'Mac',
    'linux' => 'Linux',
    _ => tr('糖果设备'),
  };
}

/// 设备身份与记住令牌的本机存储（偏好键，不进备份：
/// 换机恢复备份不会把旧设备的信任关系带到新设备上）。
class LanMergeTrust {
  LanMergeTrust(this._preferences);

  final SharedPreferences _preferences;

  static const deviceIdKey = 'lanMerge.deviceId';

  /// 我发给对方的令牌哈希：peerId -> {name, hash, at}。
  static const issuedKey = 'lanMerge.issuedTokens';

  /// 对方发给我的令牌原文：peerId -> {name, token, at}。
  /// 原文只在本机偏好里，与扫码令牌同口径不出局域网。
  static const peerTokensKey = 'lanMerge.peerTokens';

  /// 本机稳定 id：首次生成落盘，之后不变。
  String get deviceId {
    var id = _preferences.getString(deviceIdKey) ?? '';
    if (!isValidLanMergeDeviceId(id)) {
      id = _randomHex(32);
      unawaited(_preferences.setString(deviceIdKey, id));
    }
    return id;
  }

  Map<String, Map<String, Object?>> _read(String key) {
    try {
      final raw = _preferences.getString(key);
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return {
        for (final entry in decoded.entries)
          if (entry.key is String && entry.value is Map)
            entry.key as String: Map<String, Object?>.from(entry.value as Map),
      };
    } catch (_) {
      // 信任表损坏按没记住处理：下次合并重新确认，不误放行。
      return {};
    }
  }

  Future<void> _write(String key, Map<String, Map<String, Object?>> table) =>
      _preferences.setString(key, jsonEncode(table));

  static String _hash(String token) =>
      sha256.convert(utf8.encode(token)).toString();

  /// 对方出示的令牌是否是我发给它的（已记住免确认）。
  bool isTrusted(String peerId, String? token) {
    if (token == null || token.isEmpty) return false;
    final hash = _read(issuedKey)[peerId]?['hash'];
    return hash is String && lanTokenMatches(_hash(token), hash);
  }

  /// 是否已记住这台设备（任一方向有令牌即算，界面标记用）。
  bool knows(String peerId) =>
      _read(issuedKey).containsKey(peerId) ||
      _read(peerTokensKey).containsKey(peerId);

  bool get hasRemembered =>
      _read(issuedKey).isNotEmpty || _read(peerTokensKey).isNotEmpty;

  /// 首次确认后发令牌给对方：本机只存哈希，原文回对方。
  Future<String> issueToken(String peerId, String peerName) async {
    final token = _randomHex(48);
    await recordIssuedToken(peerId, peerName, token);
    return token;
  }

  /// 登记我发出的令牌哈希。发起端先生成令牌随请求带给
  /// 对方、合并成功后才登记：对方拒绝时它见过令牌原文
  /// 也进不来（本机没登记哈希）。
  Future<void> recordIssuedToken(
    String peerId,
    String peerName,
    String token,
  ) async {
    final table = _read(issuedKey);
    table[peerId] = {
      'name': peerName,
      'hash': _hash(token),
      'at': DateTime.now().millisecondsSinceEpoch,
    };
    await _write(issuedKey, table);
  }

  /// 记下对方发给我的令牌，下次我发起时出示免确认。
  Future<void> rememberPeerToken(
    String peerId,
    String peerName,
    String token,
  ) async {
    final table = _read(peerTokensKey);
    table[peerId] = {
      'name': peerName,
      'token': token,
      'at': DateTime.now().millisecondsSinceEpoch,
    };
    await _write(peerTokensKey, table);
  }

  /// 我发起合并时出示给对方的令牌（没记住过为 null）。
  String? tokenFor(String peerId) {
    final token = _read(peerTokensKey)[peerId]?['token'];
    return token is String && token.isNotEmpty ? token : null;
  }

  /// 忘记全部已记住设备：双向令牌一并吊销，下次合并
  /// 重新走首次确认。
  Future<void> forgetAll() async {
    await _preferences.remove(issuedKey);
    await _preferences.remove(peerTokensKey);
  }
}

/// 设备 id 格式：本机生成 32 位十六进制；接收端校验
/// 放宽到 16–64 位字母数字，防广播/请求塞怪 id。
bool isValidLanMergeDeviceId(String id) =>
    RegExp(r'^[A-Za-z0-9]{16,64}$').hasMatch(id);

/// 生成一枚待发令牌（发起端随请求带给对方，成功后
/// 再登记哈希，见 [LanMergeTrust.recordIssuedToken]）。
String newLanMergeToken() => _randomHex(48);

/// 解析一条智能互联广播：标记不对、本机自己、非私网
/// 来源、id/端口不合法一律返回 null（换机迁移广播同
/// 端口不同标记，不会被误认成智能互联设备）。
LanMergeDevice? parseLanMergeBeacon(
  List<int> data, {
  required String host,
  required String excludeId,
}) {
  if (data.length > 2048) return null;
  if (!isPrivateIpv4(host) && host != '127.0.0.1') return null;
  try {
    final decoded = jsonDecode(utf8.decode(data));
    if (decoded is! Map || decoded['app'] != lanMergeAppTag) return null;
    final id = decoded['id']?.toString() ?? '';
    final port = (decoded['port'] as num?)?.toInt();
    if (!isValidLanMergeDeviceId(id) || id == excludeId) return null;
    if (port == null || port <= 0 || port > 65535) return null;
    final rawName = decoded['name']?.toString().trim() ?? '';
    return LanMergeDevice(
      id: id,
      name: rawName.isEmpty
          ? tr('糖果设备')
          : rawName.substring(0, rawName.length > 64 ? 64 : rawName.length),
      host: host,
      port: port,
      ready: decoded['ready'] != false,
    );
  } catch (_) {
    return null;
  }
}

/// 智能互联发现与合并客户端。
class LanMergeClient {
  LanMergeClient(this.device);

  final LanMergeDevice device;
  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 4);

  /// 监听换机广播端口一个时间窗，收集同 Wi-Fi 糖果设备
  /// （排除本机 id）。广播被路由器隔离时返回空，界面
  /// 明示检查同一 Wi-Fi，不摆假设备。
  static Future<List<LanMergeDevice>> discover({
    required String excludeId,
    Duration timeout = const Duration(milliseconds: 3500),
    Future<void>? cancel,
  }) async {
    final found = <String, LanMergeDevice>{};
    RawDatagramSocket? socket;
    StreamSubscription<RawSocketEvent>? subscription;
    try {
      socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        migrationBeaconPort,
        reuseAddress: true,
        reusePort: true,
      );
      subscription = socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket?.receive();
        if (datagram == null) return;
        final device = parseLanMergeBeacon(
          datagram.data,
          host: datagram.address.address,
          excludeId: excludeId,
        );
        if (device != null) found[device.id] = device;
      });
      // 可取消等待：页面关闭立即收尾，不留悬挂定时器。
      final done = Completer<void>();
      final timer = Timer(timeout, () {
        if (!done.isCompleted) done.complete();
      });
      unawaited(
        cancel?.then((_) {
          timer.cancel();
          if (!done.isCompleted) done.complete();
        }),
      );
      await done.future;
      timer.cancel();
    } catch (_) {
      // 广播不可用：返回已收集到的（可能为空）。
    } finally {
      await subscription?.cancel();
      socket?.close();
    }
    return found.values.toList()..sort((a, b) => a.name.compareTo(b.name));
  }

  /// 一次双向合并：带本机备份过去，对方合并后回传合并
  /// 结果。首次对方弹窗确认，等待时间给足（2 分钟）；
  /// 对方拒绝/锁定/忙碌都抛中文明示，不静默失败。
  Future<LanMergeReply> merge({
    required String deviceId,
    required String deviceName,
    required String backup,
    required String vodConfig,
    FullSyncPayload? fullSync,
    String? token,
    required String returnToken,
  }) async {
    final request = await _http.postUrl(
      Uri.parse('http://${device.address}/lan-merge'),
    );
    // 不跟随重定向：防冒充设备把带备份的请求转去第三方。
    request.followRedirects = false;
    request.headers.contentType = ContentType.json;
    request.write(
      jsonEncode({
        'deviceId': deviceId,
        'deviceName': deviceName,
        'backup': backup,
        'vodConfig': vodConfig,
        'fullSync': ?fullSync?.toJson(),
        'token': ?token,
        'returnToken': returnToken,
      }),
    );
    final response = await request.close().timeout(
      const Duration(seconds: 150),
    );
    // 回传备份上限与备份校验同口径（8MiB）加 JSON 转义余量。
    final bytes = <int>[];
    await for (final chunk in response.timeout(const Duration(seconds: 60))) {
      bytes.addAll(chunk);
      if (bytes.length > 64 * 1024 * 1024) {
        throw StateError(tr('对方回传的数据过大，已拒绝'));
      }
    }
    Map<String, Object?> body = const {};
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map) body = Map<String, Object?>.from(decoded);
    } catch (_) {}
    if (response.statusCode != HttpStatus.ok) {
      final message = body['message']?.toString() ?? '';
      throw StateError(
        message.isNotEmpty
            ? message
            : tr('智能互联失败（{0}），请确认对方糖果开着且在同一 Wi-Fi', [response.statusCode]),
      );
    }
    final replyBackup = body['backup'];
    final replyId = body['deviceId']?.toString() ?? '';
    if (replyBackup is! String ||
        replyBackup.isEmpty ||
        !isValidLanMergeDeviceId(replyId)) {
      throw StateError(tr('对方回传的数据无法解析，本机记录未改动'));
    }
    return LanMergeReply(
      backup: replyBackup,
      vodConfig: body['vodConfig']?.toString() ?? '',
      deviceId: replyId,
      deviceName: body['deviceName']?.toString() ?? device.name,
      message: body['message']?.toString() ?? tr('双向合并完成'),
      token: body['token']?.toString(),
      fullSync: FullSyncPayload.fromJson(body['fullSync']),
    );
  }

  void close() => _http.close(force: true);
}
