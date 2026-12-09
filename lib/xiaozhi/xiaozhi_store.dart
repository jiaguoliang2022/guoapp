import 'dart:async';
import 'dart:math';

import '../local_store.dart';

/// 小智全部本机状态的持久化：设备身份、OTA endpoint、绑定状态、账号 token、
/// 会话记忆与聊天记录，统一落 `users/<id>/xiaozhi.json`。
///
/// 不进 WebDAV 同步（设备身份本就不该跨设备）；写入走串行队列，
/// 用户切换（profileEpoch 变化）或锁定后拒绝落盘，避免串号。
/// token 一期明文存用户目录（与唐三果现状持平），二期补系统凭据加密。
class XiaozhiStore {
  XiaozhiStore(this.store);

  final LocalStore store;
  Map<String, Object?> _data = {};
  bool _loaded = false;
  Future<void> _queue = Future<void>.value();
  late final int _epoch = store.profileEpoch;

  String get _file => 'users/${store.profile.id}/xiaozhi.json';

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final raw = await store.files.read(_file);
      if (raw is Map) _data = Map<String, Object?>.from(raw);
    } catch (_) {
      _data = {};
    }
  }

  Object? get(String key) => _data[key];

  String text(String key) => _data[key] as String? ?? '';

  bool flag(String key) => _data[key] == true;

  int number(String key) => (_data[key] as num?)?.toInt() ?? 0;

  /// 串行写入；锁定或用户已切换时静默丢弃。
  Future<void> update(Map<String, Object?> patch) {
    _data = {..._data, ...patch};
    final snapshot = Map<String, Object?>.of(_data);
    _queue = _queue.then((_) async {
      if (store.locked || store.profileEpoch != _epoch) return;
      try {
        await store.files.write(_file, snapshot);
      } catch (_) {
        // 落盘失败不阻塞对话，下次写入会带上最新快照。
      }
    });
    return _queue;
  }

  Future<void> remove(List<String> keys) {
    for (final key in keys) {
      _data.remove(key);
    }
    return update(const {});
  }

  // ---- 设备身份 ----

  /// 本地管理位 MAC（首字节 0x02），不会与真实路由器 MAC 冲突。
  String get deviceId {
    var mac = text('mac');
    if (mac.isEmpty) {
      final random = Random.secure();
      final bytes = List.generate(6, (_) => random.nextInt(256));
      bytes[0] = (bytes[0] & 0xFC) | 0x02;
      mac = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(':');
      unawaited(update({'mac': mac, 'uuid': _uuid()}));
    }
    return mac;
  }

  String get clientId {
    var uuid = text('uuid');
    if (uuid.isEmpty) {
      uuid = _uuid();
      unawaited(update({'uuid': uuid}));
    }
    return uuid;
  }

  static String _uuid() {
    final random = Random.secure();
    final bytes = List.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0F) | 0x40;
    bytes[8] = (bytes[8] & 0x3F) | 0x80;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }

  /// 换一套设备身份（智能体被删等自愈场景），旧绑定随之作废。
  Future<void> resetIdentity() async {
    await remove([
      'mac',
      'uuid',
      'code',
      'message',
      'bound',
      'boundAt',
      'wsUrl',
      'wsToken',
      'boundAgentId',
    ]);
    // 触发重新生成并落盘。
    deviceId;
    clientId;
  }
}
