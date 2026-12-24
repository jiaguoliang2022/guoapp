import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../app_language.dart';
import '../sync/full_sync.dart' show FullSyncPayload;
import '../sync/record_merge.dart';
import 'remote_protocol.dart';

/// 同名脚本冲突：接收端已有同名文件且本次未确认覆盖。
/// 界面明示确认后带 overwrite=true 重发，令牌未作废。
class ScriptExistsOnReceiver implements Exception {
  const ScriptExistsOnReceiver(this.name);
  final String name;
  @override
  String toString() => name;
}

/// 手机扫码推送客户端（305）：扫到接收端二维码后用一次
/// 性令牌推送配置/记录设置/脚本。无配对、无持久令牌、
/// 无广播发现：每次推送重新扫码，成功后令牌即作废。
class ScanPushClient {
  ScanPushClient(this.target);

  final ScanPushTarget target;
  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 4);

  Uri _uri(String path) =>
      Uri.parse('http://${target.address}$path?t=${target.token}');

  /// 扫码后先验令牌（不作废）：过期/已用过/连不上当场
  /// 报错，不让用户填完推送内容才发现码已失效。
  Future<void> verify() async {
    final request = await _http.getUrl(_uri('/push'));
    request.followRedirects = false;
    final response = await request.close().timeout(const Duration(seconds: 8));
    await _decode(response);
  }

  /// 推送影视配置地址，接收端载入后回结果文案。
  Future<String> pushConfig(String url) async {
    final body = await _post('/config', {
      'url': url,
    }, timeout: const Duration(seconds: 180));
    return body['message']?.toString() ?? tr('推送成功');
  }

  /// 一键同步：接口配置 and/or 记录备份。默认合并
  /// （接收端只合管理员记录），整包覆盖显式传。
  Future<String> syncToReceiver({
    String? vodConfig,
    String? backup,
    RecordImportMode mode = RecordImportMode.merge,
    FullSyncPayload? fullSync,
  }) async {
    final body = await _post('/sync', {
      'vodConfig': ?vodConfig,
      'backup': ?backup,
      'mode': mode.name,
      'fullSync': ?fullSync?.toJson(),
    }, timeout: const Duration(seconds: 180));
    final message = body['message']?.toString() ?? tr('同步完成');
    // 旧版接收端忽略完全同步载荷只合记录: 不许报一模一样。
    if (fullSync != null && !message.contains('脚本')) {
      return tr('{0}；对方版本旧，订阅/脚本未同步，请升级对方到312', [message]);
    }
    return message;
  }

  /// 推送 py/js 脚本文件到接收端 Candy/py|js。
  /// 同名未确认覆盖时抛 [ScriptExistsOnReceiver]。
  Future<String> pushScript({
    required String name,
    required List<int> bytes,
    bool overwrite = false,
  }) async {
    final body = await _post('/script', {
      'name': name,
      'content': base64Encode(bytes),
      'overwrite': overwrite,
    }, timeout: const Duration(seconds: 180));
    return body['message']?.toString() ?? tr('脚本已推送');
  }

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> payload, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final request = await _http.postUrl(_uri(path));
    // 不跟随重定向：防冒充接收端把带令牌的请求转去第三方。
    request.followRedirects = false;
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode(payload));
    final response = await request.close().timeout(timeout);
    return _decode(response, timeout: timeout);
  }

  Future<Map<String, dynamic>> _decode(
    HttpClientResponse response, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    // 限长读取：冒充设备返回超大响应不能撑爆内存。
    final bytes = <int>[];
    await for (final chunk in response.timeout(timeout)) {
      bytes.addAll(chunk);
      if (bytes.length > 256 * 1024) {
        throw StateError(tr('推送失败（{0}）', [response.statusCode]));
      }
    }
    final text = utf8.decode(bytes, allowMalformed: true);
    Map<String, dynamic> body = const {};
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) body = Map<String, dynamic>.from(decoded);
    } catch (_) {}
    if (response.statusCode == HttpStatus.conflict &&
        body['code'] == 'exists') {
      throw ScriptExistsOnReceiver(body['name']?.toString() ?? '');
    }
    if (response.statusCode != HttpStatus.ok) {
      final message = body['message']?.toString();
      throw StateError(
        message == null || message.isEmpty
            ? tr('推送失败（{0}）', [response.statusCode])
            : message,
      );
    }
    return body;
  }

  void close() => _http.close(force: true);
}
