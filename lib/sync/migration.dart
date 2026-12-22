import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../app_language.dart';
import '../lan_util.dart'
    show isPrivateIpv4, lanTokenMatches, localLanAddresses;
import 'sync_envelope.dart';

/// 换机迁移：同 Wi-Fi 下旧设备显示 6 位配对码，新设备发现后
/// 输入配对码拉取备份载荷（与 WebDAV 同步同一信封格式）。
///
/// 安全口径与扫码推送一致：只接受局域网/回环来源，配对码
/// 10 分钟过期、成功一次即作废并停服，猜错 5 次按来源锁定
/// 1 分钟。载荷不含视频文件、配置地址、py/js、mihomo 订阅
/// 与 WebDAV 密码。
const migrationBeaconPort = 48767;
const migrationAppTag = 'candy-migrate';

class MigrationDevice {
  const MigrationDevice({
    required this.name,
    required this.host,
    required this.port,
  });

  final String name;
  final String host;
  final int port;

  String get address => '$host:$port';

  @override
  bool operator ==(Object other) =>
      other is MigrationDevice && other.host == host && other.port == port;

  @override
  int get hashCode => Object.hash(host, port);
}

/// 接收端确认前看到的迁移摘要（不含记录内容本身）。
class MigrationSummary {
  const MigrationSummary({
    required this.deviceName,
    required this.updatedAt,
    required this.profiles,
    required this.modules,
  });
  final String deviceName;
  final int updatedAt;
  final int profiles;
  final int modules;
}

/// 发送端（旧设备）：开启后显示配对码，等待新设备拉取。
/// 两阶段确认：配对码只换摘要，新设备在确认对话框点
/// 「接收并恢复」后才发载荷；接收端取消则不标记完成、
/// 生成新配对码等待重试，发送端不会假完成。
class MigrationSender extends ChangeNotifier {
  MigrationSender({required this.payloadProvider, required this.deviceName});

  /// 每次配对成功时现导出，保证拿到的是最新记录。
  final Future<String> Function() payloadProvider;
  final String deviceName;

  HttpServer? _server;
  RawDatagramSocket? _beaconSocket;
  Timer? _beaconTimer;
  Timer? _expiryTimer;
  String _pin = '';
  List<String> _addresses = const [];
  DateTime? _expiresAt;
  bool _sent = false;
  bool _awaitingConfirmation = false;
  bool _receiverCancelled = false;
  String? _pendingPayload;
  String _pendingToken = '';
  Timer? _pendingTimer;
  bool _disposed = false;
  final _failures = <String, int>{};
  final _lockedUntil = <String, DateTime>{};

  static const validity = Duration(minutes: 10);
  static const maxFailures = 5;

  bool get running => _server != null;
  String get pin => _pin;
  int? get port => _server?.port;
  bool get sent => _sent;

  /// 新设备已输对配对码、正在确认是否接收（载荷尚未发送）。
  bool get awaitingConfirmation => _awaitingConfirmation;

  /// 上一次接收被新设备取消（已生成新配对码等待重试）。
  bool get receiverCancelled => _receiverCancelled;
  DateTime? get expiresAt => _expiresAt;
  List<String> get endpoints => [
    for (final host in _addresses)
      if (port != null) '$host:$port',
  ];

  Future<void> start() async {
    if (running) return;
    _addresses = await localLanAddresses();
    final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    _server = server;
    final random = Random.secure();
    _pin = List.generate(6, (_) => random.nextInt(10)).join();
    _sent = false;
    _awaitingConfirmation = false;
    _receiverCancelled = false;
    _pendingPayload = null;
    _pendingToken = '';
    _failures.clear();
    _lockedUntil.clear();
    _expiresAt = DateTime.now().add(validity);
    _expiryTimer?.cancel();
    _expiryTimer = Timer(validity, () => unawaited(stop()));
    server.listen(_handle, onError: (_, _) {});
    unawaited(_beacon());
    notifyListeners();
  }

  Future<void> stop() async {
    _pendingTimer?.cancel();
    _pendingTimer = null;
    _pendingPayload = null;
    _pendingToken = '';
    _awaitingConfirmation = false;
    _expiryTimer?.cancel();
    _expiryTimer = null;
    _beaconTimer?.cancel();
    _beaconTimer = null;
    _beaconSocket?.close();
    _beaconSocket = null;
    final server = _server;
    _server = null;
    _pin = '';
    _expiresAt = null;
    await server?.close(force: true);
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(stop());
    super.dispose();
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
      void send() {
        if (!running) return;
        final packet = utf8.encode(
          jsonEncode({
            'app': migrationAppTag,
            'v': 1,
            'name': deviceName,
            'port': port,
          }),
        );
        try {
          socket.send(
            packet,
            InternetAddress('255.255.255.255'),
            migrationBeaconPort,
          );
        } catch (_) {}
      }

      send();
      _beaconTimer = Timer.periodic(const Duration(seconds: 2), (_) => send());
    } catch (_) {
      // 广播不可用时新设备仍可手动填 IP:端口。
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final remote = request.connectionInfo?.remoteAddress.address ?? '';
    void reply(int code, Map<String, Object?> body) {
      request.response
        ..statusCode = code
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      unawaited(request.response.close());
    }

    if (!isPrivateIpv4(remote) && remote != '127.0.0.1') {
      reply(HttpStatus.forbidden, {'error': 'lan only'});
      return;
    }
    if (request.method == 'GET' && request.uri.path == '/ping') {
      reply(HttpStatus.ok, {'app': migrationAppTag, 'name': deviceName});
      return;
    }
    if (request.method != 'POST' ||
        !const {
          '/migrate',
          '/migrate/confirm',
          '/migrate/cancel',
        }.contains(request.uri.path)) {
      reply(HttpStatus.notFound, {'error': 'not found'});
      return;
    }
    final now = DateTime.now();
    final bytes = <int>[];
    await for (final chunk in request.timeout(const Duration(seconds: 8))) {
      bytes.addAll(chunk);
      if (bytes.length > 4096) {
        reply(HttpStatus.requestEntityTooLarge, {'error': 'too large'});
        return;
      }
    }
    Map<String, Object?> body = const {};
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map) body = Map<String, Object?>.from(decoded);
    } catch (_) {}

    // 第二阶段：接收端确认后才发载荷；取消则清待发、换新码。
    if (request.uri.path != '/migrate') {
      final token = body['token'];
      if (_pendingPayload == null ||
          token is! String ||
          !lanTokenMatches(token, _pendingToken)) {
        reply(HttpStatus.gone, {'error': 'expired'});
        return;
      }
      final payload = _pendingPayload!;
      _pendingTimer?.cancel();
      _pendingTimer = null;
      _pendingPayload = null;
      _pendingToken = '';
      _awaitingConfirmation = false;
      if (request.uri.path == '/migrate/cancel') {
        _receiverCancelled = true;
        _newPin();
        reply(HttpStatus.ok, {'cancelled': true});
        notifyListeners();
        return;
      }
      final envelope = SyncEnvelope(
        updatedAt: DateTime.now().millisecondsSinceEpoch,
        deviceId: 'migration',
        deviceName: deviceName,
        payload: payload,
      );
      reply(HttpStatus.ok, {'envelope': envelope.encode()});
      _sent = true;
      _receiverCancelled = false;
      notifyListeners();
      // 给响应留出刷出时间再停服（一次性）。
      unawaited(Future<void>.delayed(const Duration(milliseconds: 300), stop));
      return;
    }

    if (_expiresAt == null || now.isAfter(_expiresAt!) || _pin.isEmpty) {
      reply(HttpStatus.gone, {'error': 'expired'});
      unawaited(stop());
      return;
    }
    if ((_lockedUntil[remote]?.isAfter(now)) ?? false) {
      reply(HttpStatus.tooManyRequests, {'error': 'locked'});
      return;
    }
    final submitted = body['pin'] is String ? body['pin'] as String : '';
    if (!lanTokenMatches(submitted, _pin)) {
      final failures = (_failures[remote] ?? 0) + 1;
      _failures[remote] = failures;
      if (failures >= maxFailures) {
        _lockedUntil[remote] = now.add(const Duration(minutes: 1));
        _failures[remote] = 0;
      }
      reply(HttpStatus.unauthorized, {'error': 'bad pin'});
      return;
    }
    // 配对成功：先作废配对码防重放，现导出载荷只发摘要，
    // 等接收端确认（/migrate/confirm）才发载荷本身。
    final usedPin = _pin;
    _pin = '';
    try {
      final payload = await payloadProvider();
      var profiles = 0;
      var modules = 0;
      try {
        final data = jsonDecode(payload);
        if (data is Map) {
          if (data['profiles'] is List) {
            profiles = (data['profiles'] as List).length;
          }
          if (data['modules'] is List) {
            modules = (data['modules'] as List).length;
          }
        }
      } catch (_) {}
      final random = Random.secure();
      _pendingToken = List.generate(
        32,
        (_) => '0123456789abcdef'[random.nextInt(16)],
      ).join();
      _pendingPayload = payload;
      _awaitingConfirmation = true;
      _receiverCancelled = false;
      _pendingTimer?.cancel();
      _pendingTimer = Timer(const Duration(minutes: 2), () {
        // 接收端迟迟不确认：待发作废、换新配对码等待重试。
        _pendingPayload = null;
        _pendingToken = '';
        _awaitingConfirmation = false;
        if (running) _newPin();
        if (!_disposed) notifyListeners();
      });
      reply(HttpStatus.ok, {
        'token': _pendingToken,
        'summary': {
          'deviceName': deviceName,
          'updatedAt': DateTime.now().millisecondsSinceEpoch,
          'profiles': profiles,
          'modules': modules,
        },
      });
      notifyListeners();
    } catch (error) {
      // 导出失败（如模块清单读不到）：恢复配对码可重试，
      // 错误原文回给接收端明确显示，不静默空清单发送。
      _pin = usedPin;
      reply(HttpStatus.internalServerError, {'error': '$error'});
    }
  }

  void _newPin() {
    final random = Random.secure();
    _pin = List.generate(6, (_) => random.nextInt(10)).join();
    _expiresAt = DateTime.now().add(validity);
    _expiryTimer?.cancel();
    _expiryTimer = Timer(validity, () => unawaited(stop()));
  }
}

/// 接收端（新设备）：发现同 Wi-Fi 的发送端，输配对码拉取。
class MigrationReceiver {
  MigrationReceiver(this.device);

  final MigrationDevice device;
  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 4);

  static Future<List<MigrationDevice>> discover({
    Duration timeout = const Duration(milliseconds: 3500),
  }) async {
    final found = <String, MigrationDevice>{};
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
        if (datagram == null || datagram.data.length > 2048) return;
        final host = datagram.address.address;
        if (!isPrivateIpv4(host) && host != '127.0.0.1') return;
        try {
          final decoded = jsonDecode(utf8.decode(datagram.data));
          if (decoded is! Map || decoded['app'] != migrationAppTag) return;
          final port = (decoded['port'] as num?)?.toInt();
          if (port == null || port <= 0 || port > 65535) return;
          final rawName = decoded['name']?.toString().trim() ?? '';
          final device = MigrationDevice(
            name: rawName.isEmpty
                ? tr('糖果设备')
                : rawName.substring(
                    0,
                    rawName.length > 64 ? 64 : rawName.length,
                  ),
            host: host,
            port: port,
          );
          found[device.address] = device;
        } catch (_) {}
      });
      await Future<void>.delayed(timeout);
    } catch (_) {
      // 广播被路由器隔离时靠手动填 IP:端口。
    } finally {
      await subscription?.cancel();
      socket?.close();
    }
    return found.values.toList()..sort((a, b) => a.name.compareTo(b.name));
  }

  /// 手动地址解析：`192.168.1.8:48768`，只许局域网/回环，
  /// 避免把配对码 POST 到公网地址。
  static MigrationDevice? parseAddress(String input) {
    final parts = input.trim().split(':');
    if (parts.length != 2) return null;
    final port = int.tryParse(parts[1]);
    if (port == null || port <= 0 || port > 65535) return null;
    if (!isPrivateIpv4(parts[0]) && parts[0] != '127.0.0.1') return null;
    return MigrationDevice(name: tr('手动设备'), host: parts[0], port: port);
  }

  Future<Map<String, Object?>> _post(
    String path,
    Map<String, Object?> body,
  ) async {
    final request = await _http.postUrl(
      Uri.parse('http://${device.address}$path'),
    );
    // 不跟随重定向：防冒充设备把带配对码的请求转去第三方。
    request.followRedirects = false;
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode(body));
    final response = await request.close().timeout(const Duration(seconds: 30));
    final bytes = <int>[];
    await for (final chunk in response.timeout(const Duration(seconds: 30))) {
      bytes.addAll(chunk);
      if (bytes.length > SyncEnvelope.maxBytes + 4096) {
        throw StateError(tr('迁移数据过大，已拒绝'));
      }
    }
    Map<String, Object?> decoded = const {};
    try {
      final value = jsonDecode(utf8.decode(bytes));
      if (value is Map) decoded = Map<String, Object?>.from(value);
    } catch (_) {}
    if (response.statusCode == HttpStatus.unauthorized) {
      throw StateError(tr('配对码不对，请核对旧设备上的 6 位配对码'));
    }
    if (response.statusCode == HttpStatus.tooManyRequests) {
      throw StateError(tr('配对失败太多次，稍等一分钟再试'));
    }
    if (response.statusCode == HttpStatus.gone) {
      throw StateError(tr('配对码已过期，请在旧设备重新开启迁移'));
    }
    if (response.statusCode != HttpStatus.ok) {
      final detail = decoded['error'];
      throw StateError(
        detail is String && detail.isNotEmpty
            ? tr('迁移失败：{0}', [detail])
            : tr('迁移失败（{0}）', [response.statusCode]),
      );
    }
    return decoded;
  }

  /// 两阶段拉取：先用配对码换摘要，[confirm] 返回 true
  /// （或未提供）后才请求载荷；取消时通知发送端换新配对码，
  /// 发送端不会误报迁移完成，并抛中文取消提示。
  Future<SyncEnvelope> fetch(
    String pin, {
    Future<bool> Function(MigrationSummary summary)? confirm,
  }) async {
    final first = await _post('/migrate', {'pin': pin.trim()});
    // 旧版发送端直接回载荷：兼容接收。
    if (first['envelope'] is String) {
      return SyncEnvelope.decode(first['envelope'] as String);
    }
    final token = first['token'];
    final rawSummary = first['summary'];
    if (token is! String || rawSummary is! Map) {
      throw StateError(tr('迁移数据无法解析'));
    }
    final summary = MigrationSummary(
      deviceName: rawSummary['deviceName'] as String? ?? device.name,
      updatedAt: (rawSummary['updatedAt'] as num?)?.toInt() ?? 0,
      profiles: (rawSummary['profiles'] as num?)?.toInt() ?? 0,
      modules: (rawSummary['modules'] as num?)?.toInt() ?? 0,
    );
    if (confirm != null && !await confirm(summary)) {
      try {
        await _post('/migrate/cancel', {'token': token});
      } catch (_) {
        // 通知不到发送端时它会在 2 分钟后自动换新配对码。
      }
      throw StateError(tr('已取消接收，本机记录未改动；旧设备已生成新配对码，可重新接收'));
    }
    final second = await _post('/migrate/confirm', {'token': token});
    if (second['envelope'] is! String) {
      throw StateError(tr('迁移数据无法解析'));
    }
    return SyncEnvelope.decode(second['envelope'] as String);
  }

  void close() => _http.close(force: true);
}
