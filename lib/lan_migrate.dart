import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'app_language.dart';
import 'lan_module_server.dart' show isPrivateIpv4, localLanAddresses;

/// 换机迁移 / 局域网对传。
///
/// 旧设备起一个只认 6 位配对码的临时 HTTP 服务，并每 1.2 秒 UDP 广播
/// 自己的名字与端口；新设备同一 Wi-Fi 下输入配对码即可发现并拉取，
/// 也可手动填 IP:端口兜底。借鉴唐三果 LanMigrate 的思路，协议全新写。
///
/// 数据范围：复用备份导出（用户、追剧、观看记录、收藏、播放/下载设置、
/// 站源开关与顺序、已安装模块清单），但传输前强制脱敏，明确排除：
/// - 管理员/用户 PIN 的 salt 与 pinHash（新设备需重新设置密码）；
/// - forceLogin 强制登录标记（避免新设备无密码却被锁）；
/// 备份本身不含 WebDAV 密码、站源账号令牌与已下载视频文件。
const lanMigrateBeaconPort = 48765;
const lanMigrateTtl = Duration(minutes: 5);
const lanMigrateMaxAttempts = 5;
const _maxPayloadBytes = 8 * 1024 * 1024;

/// 把备份 JSON 脱敏成可局域网传输的迁移包。
String sanitizeMigratePayload(String backupContent) {
  final decoded = jsonDecode(backupContent);
  if (decoded is! Map) throw FormatException(tr('备份格式无效'));
  final data = Map<String, dynamic>.from(decoded);
  final profiles = data['profiles'];
  if (profiles is List) {
    data['profiles'] = [
      for (final row in profiles)
        if (row is Map)
          (Map<String, dynamic>.from(row)
            ..remove('salt')
            ..remove('pinHash')),
    ];
  }
  data['forceLogin'] = false;
  return jsonEncode(data);
}

class LanMigratePeer {
  const LanMigratePeer({
    required this.name,
    required this.host,
    required this.port,
  });
  final String name;
  final String host;
  final int port;
  String get address => '$host:$port';
}

enum LanMigrateServerState { waiting, delivered, expired, locked }

class LanMigrateServer {
  LanMigrateServer._(
    this._server,
    this.code,
    this.addresses,
    this._payload,
    this._deadline,
  ) {
    _server.listen(_handle, onError: (_, _) {});
    _expiryTimer = Timer(lanMigrateTtl, () {
      if (_state == LanMigrateServerState.waiting) {
        _setState(LanMigrateServerState.expired);
      }
      unawaited(close());
    });
    unawaited(_beacon());
  }

  final HttpServer _server;
  final String code;
  final List<String> addresses;
  final String _payload;
  final DateTime _deadline;
  final _states = StreamController<LanMigrateServerState>.broadcast();
  Timer? _expiryTimer;
  RawDatagramSocket? _beaconSocket;
  var _state = LanMigrateServerState.waiting;
  var _attempts = 0;
  var _closed = false;

  int get port => _server.port;
  LanMigrateServerState get state => _state;
  Stream<LanMigrateServerState> get states => _states.stream;
  Duration get remaining {
    final left = _deadline.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  List<String> get endpoints => [for (final host in addresses) '$host:$port'];

  static Future<LanMigrateServer> start({
    required String payload,
    String? deviceName,
    Future<List<String>> Function()? resolveAddresses,
    InternetAddress? bindAddress,
  }) async {
    if (utf8.encode(payload).length > _maxPayloadBytes) {
      throw StateError(tr('记录过多，无法迁移'));
    }
    final addresses = await (resolveAddresses ?? localLanAddresses)();
    final server = await HttpServer.bind(
      bindAddress ?? InternetAddress.anyIPv4,
      0,
    );
    final random = Random.secure();
    final code = List.generate(6, (_) => random.nextInt(10)).join();
    return LanMigrateServer._(
      server,
      code,
      addresses,
      payload,
      DateTime.now().add(lanMigrateTtl),
    ).._deviceName = deviceName ?? _defaultDeviceName();
  }

  String _deviceName = '';

  static String _defaultDeviceName() {
    final host = Platform.localHostname.trim();
    return host.isEmpty ? tr('糖果设备') : host;
  }

  void _setState(LanMigrateServerState state) {
    _state = state;
    if (!_states.isClosed) _states.add(state);
  }

  Future<void> _beacon() async {
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0,
        reuseAddress: true,
      );
      _beaconSocket = socket;
      socket.broadcastEnabled = true;
      final packet = utf8.encode(
        jsonEncode({
          'app': 'candy-migrate',
          'v': 1,
          'name': _deviceName,
          'port': port,
        }),
      );
      while (!_closed && _state == LanMigrateServerState.waiting) {
        try {
          socket.send(
            packet,
            InternetAddress('255.255.255.255'),
            lanMigrateBeaconPort,
          );
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 1200));
      }
    } catch (_) {
      // 广播不可用时仍可手动填 IP:端口。
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _expiryTimer?.cancel();
    _beaconSocket?.close();
    await _server.close(force: true);
    await _states.close();
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      final remote = request.connectionInfo?.remoteAddress.address ?? '';
      if (!isPrivateIpv4(remote) && remote != '127.0.0.1') {
        await _respond(request, HttpStatus.forbidden, tr('仅限局域网内使用'));
        return;
      }
      if (request.method != 'POST' || request.uri.path != '/pull') {
        await _respond(request, HttpStatus.notFound, tr('页面不存在'));
        return;
      }
      if (_state == LanMigrateServerState.delivered) {
        await _respond(request, HttpStatus.gone, tr('配对码已使用'));
        return;
      }
      if (_state != LanMigrateServerState.waiting ||
          DateTime.now().isAfter(_deadline)) {
        _setState(LanMigrateServerState.expired);
        await _respond(request, HttpStatus.gone, tr('配对码已过期，请在旧设备重新生成'));
        unawaited(close());
        return;
      }
      final bytes = await _readLimited(request, 1024);
      String? submitted;
      try {
        final decoded = jsonDecode(utf8.decode(bytes ?? const []));
        if (decoded is Map && decoded['code'] is String) {
          submitted = decoded['code'] as String;
        }
      } catch (_) {}
      if (submitted == null || !_codeMatches(submitted)) {
        _attempts++;
        if (_attempts >= lanMigrateMaxAttempts) {
          _setState(LanMigrateServerState.locked);
          await _respond(
            request,
            HttpStatus.tooManyRequests,
            tr('配对码错误次数过多，已停止发送，请重新生成'),
          );
          unawaited(close());
          return;
        }
        await _respond(request, HttpStatus.forbidden, tr('配对码不正确'));
        return;
      }
      // 配对码一次性：先标记已交付再发数据，杜绝重复拉取。
      _setState(LanMigrateServerState.delivered);
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
        ..write(_payload);
      await request.response.close();
      unawaited(close());
    } catch (_) {
      try {
        await _respond(request, HttpStatus.internalServerError, tr('处理失败，请重试'));
      } catch (_) {}
    }
  }

  bool _codeMatches(String submitted) {
    if (submitted.length != code.length) return false;
    var difference = 0;
    for (var i = 0; i < code.length; i++) {
      difference |= submitted.codeUnitAt(i) ^ code.codeUnitAt(i);
    }
    return difference == 0;
  }

  Future<List<int>?> _readLimited(HttpRequest request, int limit) async {
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in request) {
      if (buffer.length + chunk.length > limit) return null;
      buffer.add(chunk);
    }
    return buffer.takeBytes();
  }

  Future<void> _respond(HttpRequest request, int status, String body) async {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.text
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..write(body);
    await request.response.close();
  }
}

/// 监听旧设备的 UDP 广播，收集同一局域网内正在发送的设备。
Future<List<LanMigratePeer>> discoverLanMigratePeers({
  Duration timeout = const Duration(milliseconds: 3500),
}) async {
  final found = <String, LanMigratePeer>{};
  RawDatagramSocket? socket;
  try {
    socket = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      lanMigrateBeaconPort,
      reuseAddress: true,
      reusePort: true,
    );
  } catch (_) {
    return const [];
  }
  final done = Completer<void>();
  final timer = Timer(timeout, () {
    if (!done.isCompleted) done.complete();
  });
  final subscription = socket.listen((event) {
    if (event != RawSocketEvent.read) return;
    final datagram = socket!.receive();
    if (datagram == null || datagram.data.length > 2048) return;
    try {
      final decoded = jsonDecode(utf8.decode(datagram.data));
      if (decoded is! Map || decoded['app'] != 'candy-migrate') return;
      final port = decoded['port'];
      if (port is! int || port <= 0 || port > 65535) return;
      final host = datagram.address.address;
      if (!isPrivateIpv4(host) && host != '127.0.0.1') return;
      final name = decoded['name'] is String
          ? (decoded['name'] as String).trim()
          : '';
      found['$host:$port'] = LanMigratePeer(
        name: name.isEmpty ? host : name,
        host: host,
        port: port,
      );
    } catch (_) {}
  }, onError: (_) {});
  await done.future;
  timer.cancel();
  await subscription.cancel();
  socket.close();
  return found.values.toList();
}

/// 向旧设备提交配对码并拉取迁移包。失败抛带可读文案的 StateError。
Future<String> pullLanMigratePayload({
  required String host,
  required int port,
  required String code,
}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    final request = await client
        .post(host, port, '/pull')
        .timeout(const Duration(seconds: 8));
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode({'code': code}));
    final response = await request.close().timeout(const Duration(seconds: 15));
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (buffer.length + chunk.length > _maxPayloadBytes) {
        throw StateError(tr('迁移数据过大'));
      }
      buffer.add(chunk);
    }
    final body = utf8.decode(buffer.takeBytes());
    if (response.statusCode == HttpStatus.ok) return body;
    throw StateError(body.trim().isEmpty ? tr('接收失败，请确认配对码与网络') : body.trim());
  } on StateError {
    rethrow;
  } catch (_) {
    throw StateError(tr('连接旧设备失败，请确认两台设备在同一 Wi-Fi'));
  } finally {
    client.close(force: true);
  }
}

/// 解析手动填写的 IP:端口（端口可省略时返回 null 端口）。
({String host, int? port})? parseLanMigrateAddress(String input) {
  final text = input.trim();
  if (text.isEmpty) return null;
  final parts = text.split(':');
  if (parts.length > 2) return null;
  final host = parts.first.trim();
  if (!isPrivateIpv4(host)) return null;
  if (parts.length == 1) return (host: host, port: null);
  final port = int.tryParse(parts[1].trim());
  if (port == null || port <= 0 || port > 65535) return null;
  return (host: host, port: port);
}
