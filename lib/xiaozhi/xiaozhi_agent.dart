import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models.dart';
import 'xiaozhi_device.dart';
import 'xiaozhi_tools.dart';

/// 小智真会话：按官方 WebSocket 协议连绑定设备所属智能体，
/// 把本机站源注册成 MCP 工具。文本走 listen/detect（≤16 字压缩），
/// 语音 Opus 二期再接；下行二进制帧一期丢弃。
class XiaozhiAgent {
  XiaozhiAgent({
    required this.device,
    required this.tools,
    required this.version,
    required this.onStatus,
    required this.onAssistant,
    required this.onCards,
    required this.onOpen,
    required this.onPlayerAction,
  });

  final XiaozhiDevice device;
  final XiaozhiTools tools;
  final String version;
  final void Function(String text, bool connected, bool error) onStatus;
  final void Function(String text, bool done) onAssistant;
  final void Function(List<Drama> rows, String label) onCards;
  final void Function(Drama drama, int? episode) onOpen;
  final void Function(String action) onPlayerAction;

  WebSocket? _socket;
  String _sessionId = '';
  bool _ready = false;
  bool _connecting = false;
  bool _closed = false;
  bool _assistantOpen = false;
  bool _speaking = false;
  int _retryRound = 0;
  bool _reconnectPending = false;
  Timer? _reconnectTimer;
  Timer? _readyTimer;
  final _pending = <String>[];

  bool get isReady => _ready && !_reconnectPending;

  static const _constraints = [
    '甜宠',
    '虐恋',
    '先婚后爱',
    '追妻',
    '双男主',
    '双女主',
    '女主搞事业',
    '大女主',
    '无CP',
    '爽剧',
    '萌宝',
    '闪婚',
    '离婚',
    '复仇',
    '逆袭',
    '重生',
    '穿越',
    '古装',
    '悬疑',
    '玄幻',
    '都市',
    '爱情',
    '年代',
    '宫斗',
    '修仙',
  ];
  static const _genres = [
    '玄幻',
    '逆袭',
    '复仇',
    '穿越',
    '古装',
    '都市',
    '爱情',
    '悬疑',
    '重生',
    '系统',
    '战神',
    '总裁',
    '萌宝',
    '年代',
    '宫斗',
    '修仙',
  ];

  /// 官方文本通道只接受 16 字以内的短句；完整原话走本机记忆回注。
  static String compact(String text) {
    final clean = text.trim();
    if (clean.isEmpty) return clean;
    final positive = clean
        .replaceAll(RegExp(r'不要[^，。；、,;]*'), '')
        .replaceAll(RegExp(r'不看[^，。；、,;]*'), '')
        .replaceAll(RegExp(r'别[^，。；、,;]*'), '')
        .trim();
    final keyword = positive
        .replaceAll(
          RegExp(
            r'推荐|帮我|帮忙|给我|找|搜索|搜|想看|看看|一部|几部|短剧|电视剧|剧|的|了|吧|吗|呢|啊|。|，|、|！|？|\s',
          ),
          '',
        )
        .trim();
    final negativeMatch = RegExp(r'(不要|不看|别)[^，。；、,;]*').firstMatch(clean);
    final negative = (negativeMatch?.group(0) ?? '')
        .replaceAll(RegExp(r'短剧|电视剧|剧|的|了|吧|吗|呢|啊|。|，|、|！|？|\s'), '')
        .trim();
    final hasConstraint =
        _constraints.any(clean.contains) || negative.isNotEmpty;
    final wireKeyword = keyword.replaceAll(
      RegExp(r'^[、，,；;：:]+|[、，,；;：:]+$'),
      '',
    );

    String take16(String value) =>
        value.length <= 16 ? value : value.substring(0, 16);

    if (clean.length <= 16) {
      if (hasConstraint &&
          (clean.contains('推荐') ||
              clean.contains('猜我喜欢') ||
              clean.contains('类似'))) {
        final picked = wireKeyword.isNotEmpty ? wireKeyword : negative;
        return take16(picked.isEmpty ? clean : picked);
      }
      return clean;
    }
    if (wireKeyword.isNotEmpty &&
        wireKeyword != '猜我喜欢' &&
        wireKeyword != '热门榜单') {
      return take16(wireKeyword);
    }
    if (negative.isNotEmpty) return take16(negative);
    final found = _genres.where(clean.contains).toList();
    final short = switch (clean) {
      final c when c.contains('预约') || c.contains('追剧') => '我的预约',
      final c when c.contains('热门') || c.contains('榜单') || c.contains('热播') =>
        '热门榜单',
      final c when c.contains('继续') || c.contains('没看完') || c.contains('上次') =>
        '继续观看',
      final c
          when c.contains('猜我喜欢') ||
              c.contains('喜欢') ||
              c.contains('推荐') ||
              c.contains('类似') =>
        found.isEmpty ? '猜我喜欢' : '推荐${found.take(2).join()}',
      final c when c.contains('搜索') || c.contains('找') || c.contains('想看') =>
        found.isEmpty ? '搜索短剧' : '搜索${found.take(2).join()}',
      _ => clean,
    };
    return take16(short);
  }

  Future<void> connect() async {
    _closed = false;
    onStatus('正在连接小智智能体…', false, false);
    if (device.endpoint == null) {
      await device.refresh();
    }
    final endpoint = device.endpoint;
    if (endpoint == null) {
      onStatus('拿不到会话地址，请先点“立即检测一次”', false, true);
      return;
    }
    await _open(endpoint);
  }

  /// 手动重连/绑定完成后强制重连，重置退避并重新 OTA。
  Future<void> reconnectNow({bool force = false}) async {
    if (_closed) return;
    if (_connecting && !force) return;
    _reconnectTimer?.cancel();
    _reconnectPending = false;
    _retryRound = 0;
    _ready = false;
    _sessionId = '';
    _pending.clear();
    await _closeSocket();
    _connecting = false;
    await device.refresh();
    await connect();
  }

  Future<void> _open(({String url, String token}) endpoint) async {
    await _closeSocket();
    _connecting = true;
    try {
      final socket = await WebSocket.connect(
        endpoint.url,
        headers: {
          'Authorization': 'Bearer ${endpoint.token}',
          'Protocol-Version': '1',
          'Device-Id': device.deviceId,
          'Client-Id': device.clientId,
        },
      ).timeout(const Duration(seconds: 15));
      if (_closed) {
        await socket.close();
        return;
      }
      _socket = socket;
      socket.pingInterval = const Duration(seconds: 20);
      socket.add(
        jsonEncode({
          'type': 'hello',
          'version': 1,
          'transport': 'websocket',
          'features': {'mcp': true, 'aec': false},
          'audio_params': {
            'format': 'opus',
            'sample_rate': 16000,
            'channels': 1,
            'frame_duration': 60,
          },
        }),
      );
      socket.listen(
        (data) {
          if (!identical(_socket, socket) || _closed) return;
          if (data is String) _onText(data);
          // 二进制 Opus 帧一期丢弃（无 TTS 播放）。
        },
        onError: (Object error) => _onFailure(socket, error),
        onDone: () => _onClosed(socket),
        cancelOnError: true,
      );
    } catch (error) {
      _connecting = false;
      // 401/403 多为 endpoint 失效或智能体被删：清缓存重走 OTA；
      // 403 停重连等面板自愈，避免无限转圈。
      final text = '$error';
      if (text.contains('401') || text.contains('403')) {
        await device.store.remove(['wsUrl', 'wsToken']);
      }
      if (text.contains('403')) {
        onStatus('原智能体已被删除，重新打开小智面板会自动换新激活码', false, true);
        return;
      }
      _scheduleReconnect();
    }
  }

  void send(String text) {
    final clean = text.trim();
    if (clean.isEmpty) return;
    final wire = compact(clean);
    if (_sessionId.isEmpty || !_ready) {
      _pending.add(wire);
      onStatus('正在唤醒智能体，消息已排队…', false, false);
      return;
    }
    if (_speaking) {
      _speaking = false;
      _sendJson({'session_id': _sessionId, 'type': 'abort'});
    }
    _sendListen(wire);
  }

  void _sendListen(String text) => _sendJson({
    'session_id': _sessionId,
    'type': 'listen',
    'state': 'detect',
    'text': text,
  });

  void _sendJson(Map<String, Object?> value) {
    try {
      _socket?.add(jsonEncode(value));
    } catch (_) {}
  }

  Future<void> close() async {
    _closed = true;
    _pending.clear();
    _sessionId = '';
    _reconnectTimer?.cancel();
    _readyTimer?.cancel();
    await _closeSocket();
  }

  Future<void> _closeSocket() async {
    final socket = _socket;
    _socket = null;
    try {
      await socket?.close(1000, 'bye');
    } catch (_) {}
  }

  void _scheduleReconnect() {
    if (_closed || _reconnectPending) return;
    _reconnectPending = true;
    _ready = false;
    _sessionId = '';
    final shift = _retryRound > 3 ? 3 : _retryRound;
    var delayMs = 1000 << shift;
    if (delayMs > 15000) delayMs = 15000;
    _retryRound++;
    onStatus('连接中断，${delayMs ~/ 1000} 秒后自动重连…', false, true);
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(milliseconds: delayMs), () async {
      _reconnectPending = false;
      if (_closed) return;
      final endpoint = device.endpoint;
      if (endpoint != null) {
        await _open(endpoint);
      } else {
        await connect();
      }
    });
  }

  void _onFailure(WebSocket socket, Object error) {
    if (!identical(_socket, socket) || _closed) return;
    _socket = null;
    _connecting = false;
    _scheduleReconnect();
  }

  void _onClosed(WebSocket socket) {
    if (!identical(_socket, socket) || _closed) return;
    _socket = null;
    _connecting = false;
    _scheduleReconnect();
  }

  void _onText(String text) {
    Map<String, dynamic> json;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return;
      json = Map<String, dynamic>.from(decoded);
    } catch (_) {
      return;
    }
    switch (json['type']) {
      case 'hello':
        _sessionId = json['session_id']?.toString() ?? '';
        _retryRound = 0;
        _reconnectPending = false;
        onStatus('已连接，正在唤醒智能体…', false, false);
        final queued = List.of(_pending);
        _pending.clear();
        _readyTimer?.cancel();
        _readyTimer = Timer(const Duration(milliseconds: 1500), () {
          if (_closed || _socket == null) return;
          _connecting = false;
          _ready = true;
          onStatus('已连接 · 小智智能体在线', true, false);
          final later = List.of(_pending);
          _pending.clear();
          for (final wire in [...queued, ...later]) {
            _sendListen(wire);
          }
        });
      case 'stt':
        // 一期无语音输入，忽略识别回显。
        break;
      case 'tts':
        switch (json['state']) {
          case 'start':
            _speaking = true;
          case 'sentence_start':
            final sentence = json['text']?.toString() ?? '';
            // 工具调用前的内部标记句以 % 开头，不展示。
            if (sentence.isNotEmpty && !sentence.trimLeft().startsWith('%')) {
              _assistantOpen = true;
              onAssistant(sentence, false);
            }
          case 'stop':
            _speaking = false;
            if (_assistantOpen) {
              _assistantOpen = false;
              onAssistant('', true);
            }
        }
      case 'llm':
        final answer = json['text']?.toString() ?? '';
        if (answer.isNotEmpty && answer != '😊') {
          _assistantOpen = true;
          onAssistant(answer, false);
        }
      case 'mcp':
        final payload = json['payload'];
        if (payload is Map) {
          unawaited(_handleMcp(Map<String, dynamic>.from(payload)));
        }
      case 'system':
        if (json['command'] == 'reboot') unawaited(close());
    }
  }

  void _reply(Object? id, Map<String, Object?> result) {
    _sendJson({
      'session_id': _sessionId,
      'type': 'mcp',
      'payload': {'jsonrpc': '2.0', 'id': id, 'result': result},
    });
  }

  Future<void> _handleMcp(Map<String, dynamic> payload) async {
    switch (payload['method']) {
      case 'initialize':
        _reply(payload['id'], {
          'protocolVersion': '2024-11-05',
          'capabilities': {'tools': <String, Object?>{}},
          'serverInfo': {'name': 'candy-drama', 'version': version},
        });
      case 'notifications/initialized':
      case 'notifications/cancelled':
        break;
      case 'tools/list':
        _reply(payload['id'], {'tools': _toolDefs});
      case 'server/discover':
        _reply(payload['id'], {
          'supportedVersions': ['2026-07-28', '2024-11-05'],
          'capabilities': {'tools': <String, Object?>{}},
          'ttlMs': 60000,
          'cacheScope': 'private',
        });
      case 'tools/call':
        final params = payload['params'] is Map
            ? Map<String, dynamic>.from(payload['params'] as Map)
            : <String, dynamic>{};
        final name = params['name']?.toString() ?? '';
        final args = params['arguments'] is Map
            ? Map<String, dynamic>.from(params['arguments'] as Map)
            : <String, dynamic>{};
        XiaozhiToolResult result;
        try {
          result = await tools.call(name, args);
        } catch (error) {
          result = XiaozhiToolResult('调用失败：$error');
        }
        if (_closed) return;
        _reply(payload['id'], {
          'content': [
            {'type': 'text', 'text': result.text},
          ],
          'isError': false,
        });
        if (result.cards.isNotEmpty) onCards(result.cards, result.label);
        if (result.openDrama != null) {
          onOpen(result.openDrama!, result.openEpisode);
        }
        if (result.action.isNotEmpty) onPlayerAction(result.action);
    }
  }

  static Map<String, Object?> _tool(
    String name,
    String description,
    Map<String, Object?> schema,
  ) => {'name': name, 'description': description, 'inputSchema': schema};

  static final _toolDefs = <Map<String, Object?>>[
    _tool('self.drama.search', '在糖果片库搜索短剧。用户说出题材、关键词、剧名时调用，返回可直接点击播放的短剧卡片。', {
      'type': 'object',
      'properties': {
        'keyword': {'type': 'string', 'description': '剧名或题材关键词，例如 玄幻、逆袭、复仇'},
      },
      'required': ['keyword'],
    }),
    _tool(
      'self.drama.recommend',
      '根据用户在本机的观看记录和收藏推荐短剧，返回可点击的卡片。用户说“猜我喜欢”“推荐几部”时调用。',
      {'type': 'object', 'properties': <String, Object?>{}},
    ),
    _tool('self.drama.trending', '读取糖果当前热播榜，返回排名靠前的短剧卡片。用户问最近什么火、热门榜时调用。', {
      'type': 'object',
      'properties': <String, Object?>{},
    }),
    _tool(
      'self.drama.play',
      '在糖果直接打开并播放短剧。用户说“播放某某剧”时 title 传剧名；用户只说“播放”“播放吧”“继续看”时 title 留空，直接续播上次观看，不要反问剧名。',
      {
        'type': 'object',
        'properties': {
          'title': {'type': 'string', 'description': '要播放的短剧剧名；只说“播放”时留空'},
        },
      },
    ),
    _tool(
      'self.player.control',
      '直接控制糖果播放器。用户说“播放/继续播/暂停/下一集/上一集/重播/第N集”时调用，不要再问确认。action 取 play、pause、resume、next、previous、repeat、episode；episode 仅 action=episode 时传集数（从 1 开始）。',
      {
        'type': 'object',
        'properties': {
          'action': {
            'type': 'string',
            'enum': [
              'play',
              'pause',
              'resume',
              'next',
              'previous',
              'repeat',
              'episode',
            ],
          },
          'episode': {'type': 'integer', 'description': '要播放的集数，从 1 开始'},
        },
        'required': ['action'],
      },
    ),
    _tool(
      'self.drama.continue_watching',
      '读取用户的观看进度，列出上次没看完的短剧。用户说“继续观看”“上次没看完”“看到第几集”时调用。',
      {'type': 'object', 'properties': <String, Object?>{}},
    ),
    _tool(
      'self.drama.reservations',
      '读取用户追剧的新更新。用户说“我的追剧”“追剧更新了什么”“预约了哪些新剧”时调用。',
      {'type': 'object', 'properties': <String, Object?>{}},
    ),
  ];
}
