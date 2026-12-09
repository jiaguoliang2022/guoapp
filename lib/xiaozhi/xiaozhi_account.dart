import 'dart:convert';
import 'dart:io';

import 'xiaozhi_device.dart';
import 'xiaozhi_persona.dart';
import 'xiaozhi_store.dart';

/// 小智控制台账号：手机号登录（官方 WebView 页）拿到 token 后，
/// 把本机 6 位激活码绑到账号智能体，并同步人设提示词与长期记忆。
class XiaozhiAccount {
  XiaozhiAccount(this.store);

  final XiaozhiStore store;
  bool _promptChecked = false;

  static const _base = 'https://xiaozhi.me/api';

  String get token => store.text('accountToken');
  bool get signedIn => token.isNotEmpty;
  int get _boundAgentId => store.number('boundAgentId');

  Future<void> saveToken(String value) {
    var clean = value.trim();
    if (clean.length >= 2 && clean.startsWith('"') && clean.endsWith('"')) {
      clean = clean.substring(1, clean.length - 1);
    }
    if (clean.startsWith('Bearer ')) clean = clean.substring(7).trim();
    return store.update({'accountToken': clean});
  }

  Future<void> clear() => store.remove(['accountToken', 'boundAgentId']);

  Future<void> forgetBoundAgent() async {
    _promptChecked = false;
    await store.update({'boundAgentId': 0});
  }

  /// 校验本地记着的智能体还在不在：正常 / 没有智能体 / 绑定已失效 / 未登录 / 检查失败。
  Future<String> verifyBinding() async {
    if (!signedIn) return '未登录';
    try {
      final list = await _agents();
      if (list.isEmpty) return '没有智能体';
      final remembered = _boundAgentId;
      if (remembered != 0 && list.every((a) => a.id != remembered)) {
        return '绑定已失效';
      }
      return '正常';
    } catch (error) {
      return '检查失败：${_message(error, '读取智能体失败')}';
    }
  }

  /// 逐个智能体查 devices 列表匹配 MAC，确认这台设备真绑上了。
  /// 返回：正常 / 设备未绑定 / 没有智能体 / 未登录 / 检查失败。
  Future<String> verifyDeviceBinding(String mac) async {
    if (!signedIn) return '未登录';
    final List<({int id, String name})> list;
    try {
      list = await _agents();
    } catch (error) {
      return '检查失败：${_message(error, '读取智能体失败')}';
    }
    if (list.isEmpty) return '没有智能体';
    final target = _normalizeMac(mac);
    var failed = 0;
    var lastError = '';
    final checked = list.take(6).toList();
    for (final agent in checked) {
      try {
        final body = await _get('/agents/${agent.id}/devices');
        if (_containsMac(body, target)) {
          await store.update({'boundAgentId': agent.id});
          return '正常';
        }
      } catch (error) {
        failed++;
        lastError = _message(error, '读取设备列表失败');
      }
    }
    if (checked.isNotEmpty && failed == checked.length) {
      return '检查失败：$lastError';
    }
    return '设备未绑定';
  }

  bool _containsMac(Object? value, String target) => switch (value) {
    final Map map => map.values.any((v) => _containsMac(v, target)),
    final List list => list.any((v) => _containsMac(v, target)),
    final String text => _normalizeMac(text) == target,
    _ => false,
  };

  static String _normalizeMac(String value) =>
      value.trim().toLowerCase().replaceAll(':', '').replaceAll('-', '');

  /// 把 6 位激活码绑定到账号；没有智能体先自动建「糖果小智」。
  Future<({bool ok, String message, String agentName})> bindDevice(
    String verificationCode,
  ) async {
    if (!signedIn) return (ok: false, message: '还没有登录小智账号', agentName: '');
    final code = verificationCode.trim();
    if (code.length != 6) {
      return (ok: false, message: '设备激活码还没准备好，请点“立即检测一次”', agentName: '');
    }
    try {
      var list = await _agents();
      if (list.isEmpty) {
        await _createAgent('糖果小智');
        list = await _agents();
        if (list.isEmpty) throw XiaozhiHttpError('账号里还没有智能体，自动创建后仍未读到');
      }
      final result = await _bindToAgent(list.first, code);
      try {
        await ensureAgentPrompt();
      } catch (_) {}
      return result;
    } catch (error) {
      return (
        ok: false,
        message: await _friendly(_message(error, '绑定失败')),
        agentName: '',
      );
    }
  }

  Future<({bool ok, String message, String agentName})> _bindToAgent(
    ({int id, String name}) agent,
    String code,
  ) async {
    final response = await _post('/agents/${agent.id}/devices', {
      'verificationCode': code,
    });
    if (response['success'] == false) {
      throw XiaozhiHttpError(response['message']?.toString() ?? '控制台没有接受这个激活码');
    }
    await store.update({'boundAgentId': agent.id});
    return (ok: true, message: '已绑定到「${agent.name}」', agentName: agent.name);
  }

  /// 同步人设与长期记忆；只改 character/memory_type，其余配置原样带回。
  Future<String> ensureAgentPrompt() async {
    if (!signedIn) return '还没登录小智账号';
    if (_promptChecked) return '提示词已同步';
    try {
      final list = await _agents();
      if (list.isEmpty) return '账号里还没有智能体';
      final remembered = _boundAgentId;
      final agent = list.firstWhere(
        (a) => a.id == remembered,
        orElse: () => list.first,
      );
      final result = await _syncPrompt(agent.id);
      _promptChecked = true;
      return result;
    } catch (error) {
      return '提示词同步失败：${_message(error, '未知错误')}';
    }
  }

  Future<String> _syncPrompt(int agentId) async {
    final detail = await _get('/agents/$agentId');
    final data = detail['data'];
    final agent = data is Map && data['agent'] is Map
        ? Map<String, dynamic>.from(data['agent'] as Map)
        : <String, dynamic>{};
    final current = agent['character']?.toString().trim() ?? '';
    final memory = agent['memory_type']?.toString().trim() ?? '';
    if (current.contains(XiaozhiPersona.version) &&
        (memory == 'LONG_TERM' || memory == 'SHORT_TERM')) {
      return '提示词已是最新';
    }
    final payload = <String, Object?>{};
    for (final key in const [
      'language',
      'tts_voice',
      'asr_speed',
      'tts_speech_speed',
      'tts_pitch',
      'llm_model',
      'teen_mode',
      'mcp_endpoints',
      'knowledge_base_ids',
    ]) {
      if (agent[key] != null) payload[key] = agent[key];
    }
    payload['character'] = XiaozhiPersona.prompt;
    payload['memory_type'] = 'LONG_TERM';
    final response = await _post('/agents/$agentId/config', payload);
    if (response['success'] == false) {
      throw XiaozhiHttpError(response['message']?.toString() ?? '控制台拒绝保存提示词');
    }
    return '提示词已同步';
  }

  Future<List<({int id, String name})>> _agents() async {
    final body = await _get('/agents?page=1&pageSize=24&summary=true');
    final data = body['data'];
    if (data is! List) return const [];
    final rows = <({int id, String name})>[];
    for (final row in data) {
      if (row is! Map) continue;
      final id = (row['id'] as num?)?.toInt() ?? 0;
      if (id <= 0) continue;
      var name = row['name']?.toString() ?? '';
      if (name.isEmpty) name = row['agent_name']?.toString() ?? '';
      rows.add((id: id, name: name.isEmpty ? '小智智能体' : name));
    }
    return rows;
  }

  Future<void> _createAgent(String name) async {
    final response = await _post('/agents', {'agent_name': name});
    if (response['success'] == false) {
      throw XiaozhiHttpError(response['message']?.toString() ?? '创建智能体失败');
    }
  }

  Future<Map<String, dynamic>> _get(String path) => _execute('GET', path);

  Future<Map<String, dynamic>> _post(String path, Object body) =>
      _execute('POST', path, body);

  Future<Map<String, dynamic>> _execute(
    String method,
    String path, [
    Object? body,
  ]) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    try {
      final request = await client.openUrl(method, Uri.parse('$_base$path'));
      request.headers.set('Authorization', 'Bearer $token');
      if (body != null) {
        request.headers.contentType = ContentType(
          'application',
          'json',
          charset: 'utf-8',
        );
        request.write(jsonEncode(body));
      }
      final response = await request.close().timeout(
        const Duration(seconds: 18),
      );
      final text = await response.transform(utf8.decoder).join();
      Map<String, dynamic> json = {};
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) json = Map<String, dynamic>.from(decoded);
      } catch (_) {}
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw XiaozhiHttpError(
          json['message']?.toString() ?? 'HTTP ${response.statusCode}',
        );
      }
      if (json['success'] == false) {
        throw XiaozhiHttpError(json['message']?.toString() ?? '请求未成功');
      }
      return json;
    } finally {
      client.close(force: true);
    }
  }

  static String _message(Object error, String fallback) =>
      error is XiaozhiHttpError ? error.message : fallback;

  Future<String> _friendly(String message) async {
    final lower = message.toLowerCase();
    final expired = lower.contains('unauthorized') || lower.contains('401');
    if (expired) await clear();
    if (lower.contains('verification') && lower.contains('code')) {
      return '激活码不正确或已过期，点“立即检测一次”拿新码再试';
    }
    if (expired) return '登录已过期，请重新用手机号登录';
    return message;
  }
}
