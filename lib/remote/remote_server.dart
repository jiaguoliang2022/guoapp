import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../app_language.dart';
import '../lan_util.dart'
    show isPrivateIpv4, lanTokenMatches, localLanAddresses;
import '../local_store.dart';
import '../sync/full_sync.dart' show FullSyncPayload;
import '../sync/migration.dart' show migrationBeaconPort;
import '../sync/record_merge.dart';
import 'lan_merge.dart';
import 'remote_protocol.dart';

/// 扫码推送接收器（305）：局域网 HTTP 服务，TV 模式自动
/// 开启、PC/手机在扫码推送页手动开启（设置开关落盘）。
/// 310 智能互联共用本服务：开启期间 UDP 广播本机（换机
/// 发现端口、独立标记），同 Wi-Fi 设备在数据中心点选即
/// 双向合并（/lan-merge，首次确认后记住免确认）。
///
/// 手机扫屏幕二维码（一次性令牌、5 分钟过期、成功作废
/// 可刷新）后可推：影视配置地址（/config）、播放记录/
/// 收藏/设置备份（/sync）、py/js 脚本文件（/script）。
/// 旧手机遥控的配对码、持久令牌、广播发现、推剧播放与
/// 解除配对已删除：旧端点一律 404，旧配对偏好键启动时
/// 清除，旧令牌作废、需重新扫码。303 各入口扫码输入
/// （/input 会话）共用本服务，令牌与推送令牌隔离互不
/// 能冒用。仅私网/回环来源、管理员未锁定才接收。

/// 一次性扫码输入会话（303）：TV 弹窗打开时创建、关闭即
/// 失效；令牌默认 5 分钟过期，成功提交即作废，失败在
/// 过期前可改了重试。地址内容只交回调处理，不记录。
class ScanInputSession {
  ScanInputSession._({
    required this.title,
    required this.hint,
    required this.placeholder,
    required this.onSubmit,
    required this.validate,
    required this.invalidMessage,
  });

  final String title;
  final String hint;
  final String placeholder;

  /// 收到手机提交后执行（载入/填入），返回给手机与 TV
  /// 显示的结果；抛错即失败，消息显示给两边可重试。
  final Future<String> Function(String text) onSubmit;
  final bool Function(String text)? validate;
  final String invalidMessage;

  String _token = '';
  DateTime _expiresAt = DateTime.fromMillisecondsSinceEpoch(0);
  var _done = false;
  var _submitting = false;
  String _status = '';
  String? _result;

  DateTime get expiresAt => _expiresAt;
  bool get done => _done;
  bool get submitting => _submitting;
  String get status => _status;

  /// 成功结果（非空即已成功，弹窗据此自动关闭）。
  String? get result => _result;
  bool get expired => DateTime.now().isAfter(_expiresAt);
}

class RemoteReceiver extends ChangeNotifier {
  RemoteReceiver._();

  static final RemoteReceiver instance = RemoteReceiver._();

  /// 偏好键：null=自动（电视开、其它关），true/false=手动指定。
  static const enabledKey = 'remoteReceiverEnabled';
  static const fixedPort = 48768;

  /// 旧配对偏好键（305 已删功能）：启动接线时清除，旧
  /// 持久令牌/记住的电视一律作废。无数据表迁移：配对
  /// 状态只存偏好键，历史/收藏等用户数据不受影响。
  static const legacyPairingKeys = [
    'remotePairToken',
    'remoteDeviceId',
    'remoteRememberedToken',
    'remoteRememberedId',
    'remoteRememberedHost',
    'remoteRememberedPort',
    'remoteRememberedName',
  ];

  HttpServer? _server;
  LocalStore? _store;
  Future<String> Function(String url)? _onConfigUrl;
  Future<String> Function({
    String? vodConfig,
    String? backup,
    RecordImportMode mode,
    FullSyncPayload? fullSync,
  })?
  _onSync;
  Future<String> Function({
    required String name,
    required List<int> bytes,
    required bool overwrite,
  })?
  _onScript;
  // 智能互联：执行双向合并（app 层合并对方备份后现导出
  // 回传）与首次确认弹窗。确认回调缺席（无界面）即拒绝，
  // 不静默放行陌生设备。
  Future<LanMergeOutcome> Function({
    required String backup,
    required String vodConfig,
    FullSyncPayload? fullSync,
  })?
  _onLanMerge;
  Future<bool> Function({required String deviceName, required String host})?
  _onLanMergeConfirm;
  // 智能互联广播（换机发现端口）：服务开启期间每 2 秒
  // 广播本机 id/名/端口/可接收状态，停服即停广播。
  RawDatagramSocket? _beaconSocket;
  Timer? _beaconTimer;
  // 首次确认被拒冷却：1 分钟内陌生设备不再弹窗（全局，
  // 防轮换设备 id 反复刷确认框骚扰电视；已记住设备免
  // 确认不受影响）。
  DateTime? _lanMergeRejectedUntil;
  // 扫码推送一次性令牌：二维码只给本次推送用，任一推送
  // 成功即轮换，拍下旧码不能反复改接收端。
  String _configToken = '';
  DateTime _configTokenExpiresAt = DateTime.fromMillisecondsSinceEpoch(0);
  // /config、/sync、/script、/input 共用忙锁：同一时刻只
  // 跑一个载入/同步/落盘，占位必须在读请求体前同步完成。
  var _configBusy = false;
  // 代次：关接收/锁定即递增。在途请求读完请求体、真正
  // 执行前复查代次，变了就中止，不拿旧授权继续载入。
  var _generation = 0;
  var _wasLocked = false;
  var _legacyCleaned = false;
  String _configStatus = '';
  List<String> _addresses = const [];
  var _starting = false;
  // 最近一次 sync 的期望状态：启动途中被关掉时，启动完成
  // 必须自关，否则已关闭/已锁定的接收器仍在局域网监听。
  var _desired = false;

  /// 配置入口临时开启（305 P2-8）：只在本页会话内接收，
  /// 不写 remoteReceiverEnabled 偏好，离页恢复原开关
  /// 状态；此前自动开启落盘 true，手机点一次配置入口
  /// 就被永久变成接收端。手动拨开关即清临时态、以落盘
  /// 偏好为准。
  var _sessionEnabled = false;
  bool get sessionEnabled => _sessionEnabled;

  bool get running => _server != null;
  int? get port => _server?.port;
  List<String> get endpoints => [
    for (final host in _addresses)
      if (port != null) '$host:$port',
  ];

  /// 扫码推送地址（二维码内容）：系统相机扫开填配置页，
  /// 糖果内扫码解析同一地址直达推送页。
  List<String> get configUrls => [
    for (final host in _addresses)
      if (port != null && _configToken.isNotEmpty)
        'http://$host:$port/config?t=$_configToken',
  ];

  DateTime get configTokenExpiresAt => _configTokenExpiresAt;
  bool get configTokenExpired =>
      _configToken.isEmpty || DateTime.now().isAfter(_configTokenExpiresAt);

  /// 二维码过期刷新：旧码失效、新码重新计时。
  void refreshConfigToken() {
    if (!running) return;
    _configToken = _newToken(Random.secure());
    _configTokenExpiresAt = DateTime.now().add(scanInputTtl);
    notifyListeners();
  }

  /// 测试用：把推送令牌拨到已过期，验证过期拒绝与刷新。
  @visibleForTesting
  void debugExpireConfigToken() {
    _configTokenExpiresAt = DateTime.now().subtract(const Duration(seconds: 1));
    notifyListeners();
  }

  /// 最近一次扫码推送结果（接收端页面显示，不用猜）。
  String get configStatus => _configStatus;
  bool get configBusy => _configBusy;

  static const scanInputTtl = Duration(minutes: 5);
  final _scanSessions = <String, ScanInputSession>{};

  /// 开扫码输入会话：服务没开/无局域网地址返回 null，
  /// 调用方提示改用遥控键盘，不摆假二维码。
  ScanInputSession? beginScanInput({
    required String title,
    required String hint,
    required String placeholder,
    required Future<String> Function(String text) onSubmit,
    bool Function(String text)? validate,
    String invalidMessage = '',
  }) {
    if (!running || _addresses.isEmpty) return null;
    final session = ScanInputSession._(
      title: title,
      hint: hint,
      placeholder: placeholder,
      onSubmit: onSubmit,
      validate: validate,
      invalidMessage: invalidMessage,
    );
    _armScanSession(session);
    return session;
  }

  void _armScanSession(ScanInputSession session) {
    if (session._token.isNotEmpty) _scanSessions.remove(session._token);
    session._token = _newToken(Random.secure());
    session._expiresAt = DateTime.now().add(scanInputTtl);
    session._status = '';
    _scanSessions[session._token] = session;
    notifyListeners();
  }

  /// 过期/拍错码时刷新：旧令牌立即失效，新码重新计时。
  void refreshScanInput(ScanInputSession session) {
    if (session._done) return;
    _armScanSession(session);
  }

  /// 弹窗关闭即失效：旧二维码再扫只会得到已失效提示。
  void endScanInput(ScanInputSession session) {
    _scanSessions.remove(session._token);
    session._done = true;
    notifyListeners();
  }

  var _scanCancelRequested = false;

  /// 扫码载入取消请求（弹窗「停止载入」）：长任务回调
  /// 以此为 shouldCancel 检查点，取消不换接口。
  bool get scanCancelRequested => _scanCancelRequested;
  void requestScanCancel() {
    _scanCancelRequested = true;
    notifyListeners();
  }

  List<String> scanInputUrls(ScanInputSession session) => [
    for (final host in _addresses)
      if (port != null && session._token.isNotEmpty && !session._done)
        'http://$host:$port/input?t=${session._token}',
  ];

  /// 是否应该开启：手动设置优先，否则电视模式自动开。
  static bool shouldRun(LocalStore store, {required bool television}) =>
      store.preferences.getBool(enabledKey) ?? television;

  /// app 层接线入口：状态变化时调用，内部幂等。
  Future<void> sync({
    required LocalStore? store,
    required bool television,
    Future<String> Function(String url)? onConfigUrl,
    Future<String> Function({
      String? vodConfig,
      String? backup,
      RecordImportMode mode,
      FullSyncPayload? fullSync,
    })?
    onSync,
    Future<String> Function({
      required String name,
      required List<int> bytes,
      required bool overwrite,
    })?
    onScript,
    Future<LanMergeOutcome> Function({
      required String backup,
      required String vodConfig,
      FullSyncPayload? fullSync,
    })?
    onLanMerge,
    Future<bool> Function({required String deviceName, required String host})?
    onLanMergeConfirm,
  }) async {
    _store = store;
    // 锁定瞬间作废在途任务的授权代次：已读完/正读请求体
    // 的推送在执行前复查到代次变化即中止。只在转入锁定
    // 时递增，build 反复 sync 不误杀正常在途任务。
    final locked = store?.locked ?? false;
    if (locked && !_wasLocked) _generation++;
    _wasLocked = locked;
    // 旧配对偏好一次性清除：旧令牌作废，不留可复活的记忆。
    if (store != null && !_legacyCleaned) {
      _legacyCleaned = true;
      for (final key in legacyPairingKeys) {
        if (store.preferences.containsKey(key)) {
          await store.preferences.remove(key);
        }
      }
    }
    // 页面手动开关不带回调：保留 app 层已接的，防开关一拨
    // 扫码推送就被清空。
    _onConfigUrl = onConfigUrl ?? _onConfigUrl;
    _onSync = onSync ?? _onSync;
    _onScript = onScript ?? _onScript;
    _onLanMerge = onLanMerge ?? _onLanMerge;
    _onLanMergeConfirm = onLanMergeConfirm ?? _onLanMergeConfirm;
    final want =
        store != null &&
        (_sessionEnabled || shouldRun(store, television: television));
    _desired = want;
    if (want && !running) {
      await _start();
    } else if (!want && running) {
      await stop();
    }
  }

  /// 扫码推送页手动开关：落盘偏好并立即启停，清临时态。
  Future<void> setEnabled(
    LocalStore store, {
    required bool enabled,
    required bool television,
  }) async {
    _sessionEnabled = false;
    await store.preferences.setBool(enabledKey, enabled);
    await sync(store: store, television: television);
  }

  /// 配置入口临时开启：不落盘，离页 [endSession] 恢复。
  Future<void> enableForSession(
    LocalStore store, {
    required bool television,
  }) async {
    _sessionEnabled = true;
    await sync(store: store, television: television);
  }

  /// 离开配置入口页：临时态结束，按落盘偏好恢复启停
  /// （手动开着的仍开、原本关的关掉）。
  Future<void> endSession(LocalStore store, {required bool television}) async {
    if (!_sessionEnabled) return;
    _sessionEnabled = false;
    await sync(store: store, television: television);
  }

  Future<void> _start() async {
    if (_starting || running) return;
    _starting = true;
    try {
      _addresses = await localLanAddresses();
      HttpServer server;
      try {
        server = await HttpServer.bind(InternetAddress.anyIPv4, fixedPort);
      } catch (_) {
        server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      }
      if (!_desired) {
        await server.close(force: true);
        return;
      }
      _server = server;
      _configToken = _newToken(Random.secure());
      _configTokenExpiresAt = DateTime.now().add(scanInputTtl);
      _configStatus = '';
      server.listen(_handle, onError: (_, _) {});
      unawaited(_beacon());
      notifyListeners();
    } catch (_) {
      // 端口/网络不可用时静默失败，页面会显示未开启。
      // 已绑定的 socket 必须关掉，不能只丢引用留裸监听。
      _stopBeacon();
      final server = _server;
      _server = null;
      _configToken = '';
      await server?.close(force: true);
    } finally {
      _starting = false;
    }
  }

  /// 智能互联广播：与换机迁移同端口不同标记，两边发现
  /// 互不误认。ready 随管理员锁定状态走，对方列表里能
  /// 明示「需解锁」而不是点下去才失败。
  Future<void> _beacon() async {
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0,
        reuseAddress: true,
      );
      if (!running) {
        socket.close();
        return;
      }
      _beaconSocket = socket;
      socket.broadcastEnabled = true;
      void send() {
        final store = _store;
        if (!running || store == null) return;
        final packet = utf8.encode(
          jsonEncode({
            'app': lanMergeAppTag,
            'v': 1,
            'id': LanMergeTrust(store.preferences).deviceId,
            'name': lanMergeDeviceName(),
            'port': port,
            'ready': _canReceive,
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
      _beaconTimer?.cancel();
      _beaconTimer = Timer.periodic(const Duration(seconds: 2), (_) => send());
    } catch (_) {
      // 广播不可用时智能互联发现不到本机，扫码推送不受影响。
    }
  }

  void _stopBeacon() {
    _beaconTimer?.cancel();
    _beaconTimer = null;
    _beaconSocket?.close();
    _beaconSocket = null;
  }

  Future<void> stop() async {
    _desired = false;
    _generation++;
    _stopBeacon();
    final server = _server;
    _server = null;
    // 停用即作废推送令牌，旧二维码不可复用。
    _configToken = '';
    _configStatus = '';
    for (final session in _scanSessions.values) {
      session._done = true;
    }
    _scanSessions.clear();
    await server?.close(force: true);
    notifyListeners();
  }

  static String _newToken(Random random) => List.generate(
    24,
    (_) => 'abcdefghijklmnopqrstuvwxyz0123456789'[random.nextInt(36)],
  ).join();

  Future<void> _handle(HttpRequest request) async {
    try {
      final remote = request.connectionInfo?.remoteAddress.address ?? '';
      if (!isPrivateIpv4(remote) && remote != '127.0.0.1') {
        await _respond(request, HttpStatus.forbidden, {'error': 'lan only'});
        return;
      }
      switch ((request.method, request.uri.path)) {
        case ('GET', '/config'):
          if (!_configAuthorized(request)) {
            request.response
              ..statusCode = HttpStatus.gone
              ..headers.contentType = ContentType.html
              ..write(scanExpiredPageHtml);
            await request.response.close();
            return;
          }
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.html
            ..write(configPushPageHtml);
          await request.response.close();
        case ('POST', '/config'):
          await _pushConfig(request);
        case ('GET', '/push'):
          // 糖果内扫码后先验令牌再进推送页：只校验不作废，
          // 过期/已用过的码当场明示，不让用户填完才失败。
          if (!_configAuthorized(request)) {
            await _respond(request, HttpStatus.gone, {
              'message': tr('二维码已失效，请重新扫接收设备上的二维码'),
            });
            return;
          }
          // 验令牌同时验接收资格（305 P1-2）：非管理员/
          // 锁定当场明示，不让发送端填完推送才失败；
          // 令牌不作废，解锁后可重连。
          if (!_canReceive) {
            await _respond(request, HttpStatus.forbidden, {
              'message': tr('接收设备当前不能接收（需管理员未锁定），请在接收设备切到管理员并解锁后重新连接'),
            });
            return;
          }
          await _respond(request, HttpStatus.ok, {'ok': true});
        case ('POST', '/sync'):
          await _syncFromPhone(request);
        case ('POST', '/lan-merge'):
          await _lanMerge(request, remote);
        case ('POST', '/script'):
          await _pushScript(request);
        case ('GET', '/input'):
          final session = _scanSessionFor(request);
          if (session == null) {
            request.response
              ..statusCode = HttpStatus.gone
              ..headers.contentType = ContentType.html
              ..write(scanExpiredPageHtml);
            await request.response.close();
            return;
          }
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.html
            ..write(
              scanInputPageHtml(
                title: session.title,
                hint: session.hint,
                placeholder: session.placeholder,
              ),
            );
          await request.response.close();
        case ('POST', '/input'):
          await _pushScanInput(request);
        default:
          // 旧遥控端点（/pair、/verify、/state、/cmd）已删，
          // 与未知路径同为 404，旧版手机配对必然失败明示。
          await _respond(request, HttpStatus.notFound, {'error': 'not found'});
      }
    } catch (_) {
      try {
        await _respond(request, HttpStatus.internalServerError, {
          'error': 'failed',
        });
      } catch (_) {}
    }
  }

  bool _configAuthorized(HttpRequest request) =>
      !configTokenExpired &&
      lanTokenMatches(
        request.uri.queryParameters['t'] ??
            request.headers.value('x-config-token') ??
            '',
        _configToken,
      );

  /// 原子占忙锁：检查与占位之间无 await，单 isolate 内
  /// 不会被并发请求插队。必须在读请求体前调用，否则两个
  /// 请求都能在读体期间通过「不忙」检查后同时执行。
  bool _claimBusy() {
    if (_configBusy) return false;
    _configBusy = true;
    return true;
  }

  void _releaseBusy() {
    _configBusy = false;
    notifyListeners();
  }

  /// 在途任务是否已被关接收/锁定作废。
  bool _staleGeneration(int generation) =>
      generation != _generation || !running;

  bool get _canReceive {
    final store = _store;
    return store != null && !store.locked && store.profile.admin;
  }

  /// 推送成功即轮换令牌防旧码重放；执行期间被关接收/锁定
  /// 时令牌已清空，不再覆盖成新令牌让旧二维码复活。
  void _rotatePushToken(int generation) {
    if (_staleGeneration(generation)) return;
    _configToken = _newToken(Random.secure());
    _configTokenExpiresAt = DateTime.now().add(scanInputTtl);
  }

  Future<void> _respondExpired(HttpRequest request) => _respond(
    request,
    HttpStatus.unauthorized,
    {'message': tr('二维码已失效，请重新扫接收设备上的二维码')},
  );

  /// 手机扫码页推送影视接口：校验地址后交 app 层载入，
  /// 结果回手机页并显示在接收端页面；成功轮换令牌。
  Future<void> _pushConfig(HttpRequest request) async {
    if (!_configAuthorized(request)) {
      await _respondExpired(request);
      return;
    }
    if (!_claimBusy()) {
      await _respond(request, HttpStatus.conflict, {
        'message': tr('接收设备正在处理上一个请求，请稍等'),
      });
      return;
    }
    final generation = _generation;
    try {
      final body = await _readJson(request);
      final url = body?['url'];
      if (url is! String || !isValidConfigPushUrl(url)) {
        await _respond(request, HttpStatus.badRequest, {
          'message': tr('接口地址不对，填 http 或 https 开头的 json 接口地址'),
        });
        return;
      }
      final load = _onConfigUrl;
      // 执行前复查：读体期间关接收/锁定/令牌被刷新，旧
      // 授权一律中止不载入。
      if (_staleGeneration(generation) || !_configAuthorized(request)) {
        await _respond(request, HttpStatus.conflict, {
          'message': tr('接收设备状态已变化，本次推送已取消，请重新扫码'),
        });
        return;
      }
      if (!_canReceive || load == null) {
        await _respond(request, HttpStatus.forbidden, {
          'message': tr('接收设备当前不能载入接口（需管理员未锁定）'),
        });
        return;
      }
      _configStatus = tr('手机已推送接口，接收设备载入中…');
      notifyListeners();
      final message = await load(url.trim());
      _rotatePushToken(generation);
      _configStatus = message;
      notifyListeners();
      await _respond(request, HttpStatus.ok, {'message': message});
    } catch (failure) {
      _configStatus = tr('推送载入失败：{0}', [failure]);
      notifyListeners();
      await _respond(request, HttpStatus.badRequest, {
        'message': _configStatus,
      });
    } finally {
      _releaseBusy();
    }
  }

  ScanInputSession? _scanSessionFor(HttpRequest request) {
    final token =
        request.uri.queryParameters['t'] ??
        request.headers.value('x-config-token') ??
        '';
    for (final entry in _scanSessions.entries) {
      if (lanTokenMatches(token, entry.key)) {
        final session = entry.value;
        return session._done || session.expired ? null : session;
      }
    }
    return null;
  }

  /// 手机扫码提交长地址（303）：校验后交弹窗回调载入/填入，
  /// 成功令牌即作废，失败保留会话过期前可重试；结果
  /// 同时回手机页与 TV 弹窗状态。
  Future<void> _pushScanInput(HttpRequest request) async {
    final session = _scanSessionFor(request);
    if (session == null) {
      await _respond(request, HttpStatus.gone, {
        'message': tr('二维码已过期，请在电视上刷新后重新扫码'),
      });
      return;
    }
    if (!_claimBusy()) {
      await _respond(request, HttpStatus.conflict, {
        'message': tr('电视正在处理上一个请求，请稍等'),
      });
      return;
    }
    final generation = _generation;
    _scanCancelRequested = false;
    session._submitting = true;
    session._status = tr('手机已发送，电视处理中…');
    notifyListeners();
    try {
      final body = await _readJson(request);
      final rawText = body?['text'];
      // 手机粘贴缺协议自动补（与 TV 手输同口径）：局域网
      // 地址补 http，其余补 https，不让用户改了再发。
      final text = rawText is String ? normalizeScanInputUrl(rawText) : rawText;
      if (text is! String ||
          text.trim().isEmpty ||
          text.length > 4096 ||
          (session.validate != null && !session.validate!(text.trim()))) {
        session._status = session.invalidMessage.isEmpty
            ? tr('地址不对，请检查后重试')
            : session.invalidMessage;
        notifyListeners();
        await _respond(request, HttpStatus.badRequest, {
          'message': session._status,
        });
        return;
      }
      if (_staleGeneration(generation) || _scanSessionFor(request) != session) {
        await _respond(request, HttpStatus.conflict, {
          'message': tr('电视状态已变化，本次发送已取消，请重新扫码'),
        });
        return;
      }
      if (!_canReceive) {
        session._status = tr('电视当前不能接收（需管理员未锁定）');
        notifyListeners();
        await _respond(request, HttpStatus.forbidden, {
          'message': session._status,
        });
        return;
      }
      final message = await session.onSubmit(text.trim());
      // 成功即作废令牌：拍下旧码不能再改电视。
      _scanSessions.remove(session._token);
      session._done = true;
      session._result = message;
      session._status = message;
      notifyListeners();
      await _respond(request, HttpStatus.ok, {'message': message});
    } catch (failure) {
      session._status = tr('处理失败：{0}，可改了重试', [failure]);
      notifyListeners();
      await _respond(request, HttpStatus.badRequest, {
        'message': session._status,
      });
    } finally {
      session._submitting = false;
      _releaseBusy();
    }
  }

  /// 手机扫码一键同步：接口配置 and/or 记录收藏设置备份。
  /// 一次性令牌授权（不再有配对持久令牌），成功即作废。
  Future<void> _syncFromPhone(HttpRequest request) async {
    if (!_configAuthorized(request)) {
      await _respondExpired(request);
      return;
    }
    if (!_claimBusy()) {
      await _respond(request, HttpStatus.conflict, {
        'message': tr('接收设备正在处理上一个请求，请稍等'),
      });
      return;
    }
    final generation = _generation;
    try {
      // 备份上限 8MiB，嵌进 JSON 转义后还会变大：上限给足，
      // 否则大记录用户一键同步必失败。
      final body = await _readJson(request, maxBytes: 64 * 1024 * 1024);
      final vod = body?['vodConfig'];
      final backup = body?['backup'];
      // 旧版发送端不带 mode：按默认合并处理，不整包覆盖
      // 接收端记录（合并不会丢本机数据）。
      final mode = switch (body?['mode']) {
        null || 'merge' => RecordImportMode.merge,
        'overwrite' => RecordImportMode.overwrite,
        _ => null,
      };
      if ((vod != null && (vod is! String || !isValidConfigPushUrl(vod))) ||
          (backup != null && backup is! String) ||
          mode == null ||
          (body?['fullSync'] != null &&
              FullSyncPayload.fromJson(body?['fullSync']) == null) ||
          (vod == null && backup == null && body?['fullSync'] == null)) {
        await _respond(request, HttpStatus.badRequest, {
          'message': tr('同步内容不对'),
        });
        return;
      }
      final sync = _onSync;
      if (_staleGeneration(generation) || !_configAuthorized(request)) {
        await _respond(request, HttpStatus.conflict, {
          'message': tr('接收设备状态已变化，本次同步已取消，请重新扫码'),
        });
        return;
      }
      if (!_canReceive || sync == null) {
        await _respond(request, HttpStatus.forbidden, {
          'message': tr('接收设备当前不能同步（需管理员未锁定）'),
        });
        return;
      }
      _configStatus = tr('手机同步中…');
      notifyListeners();
      final message = await sync(
        vodConfig: vod as String?,
        backup: backup as String?,
        mode: mode,
        fullSync: FullSyncPayload.fromJson(body?['fullSync']),
      );
      _rotatePushToken(generation);
      _configStatus = message;
      notifyListeners();
      await _respond(request, HttpStatus.ok, {'message': message});
    } catch (failure) {
      _configStatus = tr('同步失败：{0}', [failure]);
      notifyListeners();
      await _respond(request, HttpStatus.badRequest, {
        'message': _configStatus,
      });
    } finally {
      _releaseBusy();
    }
  }

  /// 智能互联双向合并（310 路 G）：对方带备份过来，本机
  /// 合并后回传合并结果，对方再合并即两端收敛。无同步
  /// 码：已记住设备出示令牌免确认，陌生设备首次弹窗
  /// 确认、确认后互发记住令牌；拒绝进 1 分钟冷却防刷框。
  /// 只合管理员记录（合并引擎口径），本机用户/设置保留。
  Future<void> _lanMerge(HttpRequest request, String remote) async {
    if (!_claimBusy()) {
      await _respond(request, HttpStatus.conflict, {
        'message': tr('对方正在处理上一个请求，请稍等再点'),
      });
      return;
    }
    final generation = _generation;
    try {
      // 备份上限 8MiB，嵌进 JSON 转义后还会变大：上限给足。
      final body = await _readJson(request, maxBytes: 64 * 1024 * 1024);
      final peerId = body?['deviceId'];
      final backup = body?['backup'];
      final vodConfig = body?['vodConfig'];
      final token = body?['token'];
      final returnToken = body?['returnToken'];
      final rawName = body?['deviceName']?.toString().trim() ?? '';
      final peerName = rawName.isEmpty
          ? tr('糖果设备')
          : rawName.substring(0, rawName.length > 64 ? 64 : rawName.length);
      if (peerId is! String ||
          !isValidLanMergeDeviceId(peerId) ||
          backup is! String ||
          backup.isEmpty ||
          (vodConfig != null && vodConfig is! String) ||
          (vodConfig is String &&
              vodConfig.isNotEmpty &&
              !isValidConfigPushUrl(vodConfig)) ||
          (token != null && token is! String) ||
          (returnToken != null &&
              (returnToken is! String || returnToken.length < 32))) {
        await _respond(request, HttpStatus.badRequest, {
          'message': tr('智能互联数据不对，本机记录未改动'),
        });
        return;
      }
      final store = _store;
      final merge = _onLanMerge;
      if (store == null || merge == null) {
        await _respond(request, HttpStatus.serviceUnavailable, {
          'message': tr('对方还没准备好智能互联，请在对方打开糖果数据中心再试'),
        });
        return;
      }
      final trust = LanMergeTrust(store.preferences);
      if (peerId == trust.deviceId) {
        await _respond(request, HttpStatus.badRequest, {
          'message': tr('不能和自己合并'),
        });
        return;
      }
      if (!_canReceive) {
        await _respond(request, HttpStatus.forbidden, {
          'message': tr('对方当前不能合并（需管理员未锁定），请在对方切到管理员并解锁后重试'),
        });
        return;
      }
      var remembered = trust.isTrusted(peerId, token as String?);
      // 312完全同步权限放大(删脚本/换订阅/换接口): 旧信任
      // 关系首次完全同步重新确认一次, 之后免确认。
      final fullSyncRaw = body?['fullSync'];
      if (fullSyncRaw != null &&
          FullSyncPayload.fromJson(fullSyncRaw) == null) {
        await _respond(request, HttpStatus.badRequest, {
          'message': tr('完全同步数据不对，本机未改动，请升级对方后重试'),
        });
        return;
      }
      final needFullSyncConfirm =
          fullSyncRaw != null &&
          store.preferences.getBool('fullSync.trustConfirmedV1') != true;
      if (needFullSyncConfirm) remembered = false;
      String? issuedToken;
      if (!remembered) {
        final rejectedUntil = _lanMergeRejectedUntil;
        if (rejectedUntil != null && rejectedUntil.isAfter(DateTime.now())) {
          await _respond(request, HttpStatus.tooManyRequests, {
            'message': tr('对方刚刚拒绝了合并，稍等一分钟再试'),
          });
          return;
        }
        final confirm = _onLanMergeConfirm;
        final accepted =
            confirm != null &&
            await confirm(deviceName: peerName, host: remote);
        if (!accepted) {
          _lanMergeRejectedUntil = DateTime.now().add(
            const Duration(minutes: 1),
          );
          _configStatus = tr('已拒绝 {0} 的智能互联合并', [peerName]);
          notifyListeners();
          await _respond(request, HttpStatus.forbidden, {
            'code': 'rejected',
            'message': tr('对方未确认本次合并，本机记录未改动'),
          });
          return;
        }
        _lanMergeRejectedUntil = null;
      }
      // 确认等待期间关接收/锁定：旧授权中止不合并。
      if (_staleGeneration(generation) || !_canReceive) {
        await _respond(request, HttpStatus.conflict, {
          'message': tr('对方状态已变化，本次合并已取消，请重新点设备合并'),
        });
        return;
      }
      _configStatus = tr('正在与 {0} 双向合并…', [peerName]);
      notifyListeners();
      final outcome = await merge(
        backup: backup,
        vodConfig: (vodConfig as String?) ?? '',
        fullSync: FullSyncPayload.fromJson(body?['fullSync']),
      );
      // 合并成功才发/记令牌：失败不记住，下次仍走确认。
      if (!remembered) {
        issuedToken = await trust.issueToken(peerId, peerName);
      }
      if (returnToken is String) {
        // 对方点选即同意我以后免确认回推：记下它发的令牌，
        // 电视回推手机、手机推电视两个方向都通。
        await trust.rememberPeerToken(peerId, peerName, returnToken);
      }
      if (fullSyncRaw != null) {
        await store.preferences.setBool('fullSync.trustConfirmedV1', true);
      }
      _configStatus = outcome.message;
      notifyListeners();
      await _respond(request, HttpStatus.ok, {
        'ok': true,
        'backup': outcome.backup,
        'vodConfig': outcome.vodConfig,
        'fullSync': ?outcome.fullSync?.toJson(),
        'deviceId': trust.deviceId,
        'deviceName': lanMergeDeviceName(),
        'message': outcome.message,
        'token': ?issuedToken,
      });
    } catch (failure) {
      _configStatus = tr('智能互联合并失败：{0}', [failure]);
      notifyListeners();
      await _respond(request, HttpStatus.badRequest, {
        'message': _configStatus,
      });
    } finally {
      _releaseBusy();
    }
  }

  /// 手机扫码推脚本文件：文件名/扩展名/大小严格校验后交
  /// app 层落 Candy/py|js 并刷新本地资源。同名未确认先回
  /// 409 exists 让手机明示确认，令牌保留可重发；成功作废。
  Future<void> _pushScript(HttpRequest request) async {
    if (!_configAuthorized(request)) {
      await _respondExpired(request);
      return;
    }
    if (!_claimBusy()) {
      await _respond(request, HttpStatus.conflict, {
        'message': tr('接收设备正在处理上一个请求，请稍等'),
      });
      return;
    }
    final generation = _generation;
    try {
      // base64 膨胀约 4/3：16MiB 脚本约 21.4MiB，上限给足。
      final body = await _readJson(request, maxBytes: 24 * 1024 * 1024);
      final name = body?['name'];
      final content = body?['content'];
      final overwrite = body?['overwrite'];
      if (name is! String ||
          scriptPushIsPython(name) == null ||
          content is! String ||
          (overwrite != null && overwrite is! bool)) {
        await _respond(request, HttpStatus.badRequest, {
          'message': tr('脚本文件不对，只收 .py 或 .js 文件'),
        });
        return;
      }
      final List<int> bytes;
      try {
        bytes = base64Decode(content);
      } catch (_) {
        await _respond(request, HttpStatus.badRequest, {
          'message': tr('脚本文件内容损坏，请重新选择文件推送'),
        });
        return;
      }
      if (bytes.isEmpty || bytes.length > scriptPushMaxBytes) {
        await _respond(request, HttpStatus.badRequest, {
          'message': tr('脚本文件为空或超过 16MB，已拒绝'),
        });
        return;
      }
      final push = _onScript;
      if (_staleGeneration(generation) || !_configAuthorized(request)) {
        await _respond(request, HttpStatus.conflict, {
          'message': tr('接收设备状态已变化，本次推送已取消，请重新扫码'),
        });
        return;
      }
      if (!_canReceive || push == null) {
        await _respond(request, HttpStatus.forbidden, {
          'message': tr('接收设备当前不能接收脚本（需管理员未锁定）'),
        });
        return;
      }
      _configStatus = tr('手机已推送脚本 {0}，接收设备保存中…', [name]);
      notifyListeners();
      final message = await push(
        name: name,
        bytes: bytes,
        overwrite: overwrite == true,
      );
      _rotatePushToken(generation);
      _configStatus = message;
      notifyListeners();
      await _respond(request, HttpStatus.ok, {'message': message});
    } on ScriptAlreadyExists catch (exists) {
      _configStatus = tr('已有同名脚本 {0}，等手机确认是否覆盖', [exists.name]);
      notifyListeners();
      await _respond(request, HttpStatus.conflict, {
        'code': 'exists',
        'name': exists.name,
        'message': tr('接收设备已有同名脚本 {0}', [exists.name]),
      });
    } catch (failure) {
      _configStatus = tr('脚本推送失败：{0}', [failure]);
      notifyListeners();
      await _respond(request, HttpStatus.badRequest, {
        'message': _configStatus,
      });
    } finally {
      _releaseBusy();
    }
  }

  Future<Map<String, dynamic>?> _readJson(
    HttpRequest request, {
    int maxBytes = 64 * 1024,
  }) async {
    final bytes = <int>[];
    await for (final chunk in request.timeout(const Duration(seconds: 60))) {
      bytes.addAll(chunk);
      if (bytes.length > maxBytes) return null;
    }
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _respond(
    HttpRequest request,
    int status,
    Map<String, dynamic> body,
  ) async {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await request.response.close();
  }
}
