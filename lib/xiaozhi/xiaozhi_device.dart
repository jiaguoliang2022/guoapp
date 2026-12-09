import 'dart:convert';
import 'dart:io';

import 'xiaozhi_store.dart';

/// 小智设备身份与 OTA：本地生成 MAC，向官方 OTA 换 6 位激活码，
/// 同时缓存 OTA 下发的 websocket 地址与 token 供会话连接。
class XiaozhiDevice {
  XiaozhiDevice(this.store);

  final XiaozhiStore store;

  static const _boundGrace = Duration(seconds: 45);

  String get deviceId => store.deviceId;
  String get clientId => store.clientId;
  String get code => store.text('code');
  String get message => store.text('message');
  bool get bound => store.flag('bound');

  ({String url, String token})? get endpoint {
    final url = store.text('wsUrl');
    if (url.isEmpty) return null;
    final token = store.text('wsToken');
    return (url: url, token: token.isEmpty ? 'test-token' : token);
  }

  Future<void> markBound() => store.update({
    'bound': true,
    'boundAt': DateTime.now().millisecondsSinceEpoch,
    'code': '',
    'message': '已绑定到小智账号',
  });

  /// 控制台删掉智能体/服务端明确未绑定时清本地标记，保留新激活码可直接重绑。
  Future<void> markUnbound([String code = '']) => store.update({
    'bound': false,
    'boundAt': 0,
    'code': code,
    'message': code.isEmpty ? '原智能体已删除，请重新激活' : '原智能体已删除，请用新验证码重新激活',
  });

  /// 向 OTA 刷新激活码与 endpoint。返回错误文案，成功为空串。
  Future<String> refresh() async {
    final locallyBound = bound;
    final boundAt = store.number('boundAt');
    final justBound =
        boundAt > 0 &&
        DateTime.now().millisecondsSinceEpoch - boundAt <
            _boundGrace.inMilliseconds;
    try {
      final json = await _post();
      final activation = json['activation'];
      final socket = json['websocket'];
      final patch = <String, Object?>{};
      var nextCode = '';
      var nextMessage = '';
      if (activation is Map) {
        nextCode = activation['code']?.toString() ?? '';
        nextMessage = activation['message']?.toString() ?? '';
      }
      if (socket is Map) {
        final url = socket['url']?.toString() ?? '';
        if (url.isNotEmpty) {
          patch['wsUrl'] = url;
          patch['wsToken'] = socket['token']?.toString() ?? '';
        }
      }
      // 有 activation 段就是明确未绑定；刚绑成功保护期内相信本地标记，
      // 避免 OTA 旧 activation 把“已绑定”刷回去。
      final nextBound = activation is Map && !justBound
          ? false
          : locallyBound || justBound;
      patch.addAll({
        'code': nextCode,
        'message': nextMessage,
        'bound': nextBound,
      });
      await store.update(patch);
      return '';
    } catch (error) {
      return error is XiaozhiHttpError ? error.message : '读取设备码失败：$error';
    }
  }

  Future<Map<String, dynamic>> _post() async {
    final body = jsonEncode({
      'version': 2,
      'uuid': clientId,
      'chip_model_name': 'esp32s3',
      'application': {'name': 'xiaozhi', 'version': '1.7.0', 'id': ''},
      'board': {'type': 'bread-compact-wifi', 'name': '糖果', 'mac': deviceId},
      'flash': {'size': 8 * 1024 * 1024, 'speed': 40000000, 'mode': 'dio'},
      'partition_table': const [],
    });
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final request = await client.postUrl(
        Uri.parse('https://api.tenclass.net/xiaozhi/ota/'),
      );
      request.headers
        ..set('Device-Id', deviceId)
        ..set('Client-Id', clientId)
        ..set('User-Agent', 'xiaozhi-esp32/1.7.0')
        ..contentType = ContentType.json;
      request.write(body);
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      final text = await response.transform(utf8.decoder).join();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw XiaozhiHttpError('HTTP ${response.statusCode}');
      }
      final decoded = jsonDecode(text);
      return decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : <String, dynamic>{};
    } finally {
      client.close(force: true);
    }
  }
}

class XiaozhiHttpError implements Exception {
  XiaozhiHttpError(this.message);
  final String message;
  @override
  String toString() => message;
}
