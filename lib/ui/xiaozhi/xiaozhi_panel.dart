import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app_language.dart';
import '../../current_playback.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../xiaozhi/xiaozhi_account.dart';
import '../../xiaozhi/xiaozhi_agent.dart';
import '../../xiaozhi/xiaozhi_device.dart';
import '../../xiaozhi/xiaozhi_local.dart';
import '../../xiaozhi/xiaozhi_memory.dart';
import '../../xiaozhi/xiaozhi_store.dart';
import '../../xiaozhi/xiaozhi_tools.dart';
import '../app_scope.dart';
import '../detail/detail_page.dart';
import '../shell/app_shell.dart';
import '../v3/v3_tokens.dart';
import '../widgets/cover_image.dart';
import 'xiaozhi_login.dart';

/// 打开小智面板：手机底部玻璃面板，TV/桌面居中 Dialog。
Future<void> showXiaozhiPanel(
  BuildContext context, {
  required LocalStore store,
}) {
  final form = AppScope.formFactorOf(context);
  final panel = XiaozhiPanel(store: store);
  if (form == FormFactor.phone || form == FormFactor.pad) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => panel,
    );
  }
  return showDialog<void>(
    context: context,
    builder: (_) => Dialog(
      backgroundColor: Colors.transparent,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 720),
        child: panel,
      ),
    ),
  );
}

class _Bubble {
  _Bubble({
    required this.mine,
    this.text = '',
    this.cards = const [],
    this.label = '',
  });
  final bool mine;
  String text;
  final List<Drama> cards;
  final String label;
}

class XiaozhiPanel extends StatefulWidget {
  const XiaozhiPanel({super.key, required this.store});
  final LocalStore store;

  @override
  State<XiaozhiPanel> createState() => _XiaozhiPanelState();
}

class _XiaozhiPanelState extends State<XiaozhiPanel> {
  late final _xstore = XiaozhiStore(widget.store);
  late final _device = XiaozhiDevice(_xstore);
  late final _account = XiaozhiAccount(_xstore);
  late final _memory = XiaozhiMemory(_xstore);
  late final _tools = XiaozhiTools(
    repository: AppScope.of(context).repository,
    store: widget.store,
    memory: _memory,
  );
  late final _local = XiaozhiLocal(
    store: widget.store,
    memory: _memory,
    tools: _tools,
  );
  XiaozhiAgent? _agent;

  final _input = TextEditingController();
  final _scroll = ScrollController();
  final _bubbles = <_Bubble>[];
  _Bubble? _assistantBubble;
  String _status = '正在准备…';
  bool _connected = false;
  bool _statusError = false;
  bool _ready = false;
  bool _busy = false;
  String _pendingAfterBind = '';

  bool get _bound => _device.bound;

  @override
  void initState() {
    super.initState();
    unawaited(_init());
  }

  @override
  void dispose() {
    unawaited(_agent?.close());
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _init() async {
    await _xstore.load();
    if (!mounted) return;
    // 恢复可见聊天记录。
    for (final item in _memory.chat) {
      _bubbles.add(
        _Bubble(
          mine: item.mine,
          text: item.text,
          cards: item.cards,
          label: item.label,
        ),
      );
    }
    if (_bubbles.isEmpty) {
      _bubbles.add(_Bubble(mine: false, text: '我是小智，找剧搭子。说个题材，或者让我按口味推荐。'));
    }
    setState(() => _ready = true);
    _scrollDown();
    await _device.refresh();
    if (!mounted) return;
    setState(() {});
    if (_account.signedIn) {
      unawaited(_verifyAndSync());
    }
    if (_bound) {
      _connectAgent();
    } else {
      _setStatus('设备未绑定 · 本地找剧可用，登录后解锁云端对话', false, false);
    }
  }

  /// 已登录：确认智能体还在、设备真绑上了，并同步人设；失效自动换码重绑。
  Future<void> _verifyAndSync() async {
    final health = await _account.verifyDeviceBinding(_device.deviceId);
    if (!mounted) return;
    switch (health) {
      case '正常':
        if (!_bound) await _device.markBound();
        final result = await _account.ensureAgentPrompt();
        if (!mounted) return;
        if (result.startsWith('提示词同步失败')) {
          _setStatus('小智提示词没同步上：${result.substring(8)}', _connected, true);
        }
        if (_agent == null) _connectAgent();
        setState(() {});
      case '没有智能体':
      case '绑定已失效':
      case '设备未绑定':
        await _recoverDeleted(health);
      default:
        break;
    }
  }

  Future<void> _recoverDeleted(String reason) async {
    await _account.forgetBoundAgent();
    await _device.refresh();
    if (!mounted) return;
    if (_device.code.length == 6 && _account.signedIn) {
      final bind = await _account.bindDevice(_device.code);
      if (!mounted) return;
      if (bind.ok) {
        await _device.markBound();
        if (!mounted) return;
        setState(() {});
        await _agent?.reconnectNow(force: true);
        if (_agent == null) _connectAgent();
        _setStatus('已自动重新绑定小智', _connected, false);
        return;
      }
    }
    await _device.markUnbound(_device.code);
    if (!mounted) return;
    setState(() {});
    _setStatus('原智能体已删除，点“手机号登录激活”重新绑定', false, true);
  }

  void _connectAgent() {
    _agent ??= XiaozhiAgent(
      device: _device,
      tools: _tools,
      version: AppScope.of(context).version,
      onStatus: (text, connected, error) {
        if (mounted) _setStatus(text, connected, error);
      },
      onAssistant: _onAssistant,
      onCards: (rows, label) {
        if (!mounted) return;
        _addBubble(_Bubble(mine: false, cards: rows, label: label));
        _memory.addChat(mine: false, cards: rows, label: label);
      },
      onOpen: (drama, episode) => unawaited(_openDrama(drama, episode)),
      onPlayerAction: _runPlayerAction,
    );
    unawaited(_agent!.connect());
  }

  void _setStatus(String text, bool connected, bool error) {
    if (!mounted) return;
    setState(() {
      _status = text;
      _connected = connected;
      _statusError = error;
    });
  }

  void _addBubble(_Bubble bubble) {
    if (!mounted) return;
    setState(() => _bubbles.add(bubble));
    _scrollDown();
  }

  void _say(String text) {
    _addBubble(_Bubble(mine: false, text: text));
    _memory.addChat(mine: false, text: text);
    _memory.addTurn('assistant', text);
  }

  void _onAssistant(String text, bool done) {
    if (!mounted) return;
    if (text.isNotEmpty) {
      final clean = _sanitizeTitles(text);
      setState(() {
        if (_assistantBubble == null) {
          _assistantBubble = _Bubble(mine: false, text: clean);
          _bubbles.add(_assistantBubble!);
        } else {
          _assistantBubble!.text += clean;
        }
      });
      _scrollDown();
    }
    if (done && _assistantBubble != null) {
      final full = _assistantBubble!.text;
      _assistantBubble = null;
      if (full.isNotEmpty) {
        _memory.addChat(mine: false, text: full);
        _memory.addTurn('assistant', full);
      }
    }
  }

  /// 防幻觉：模型编造的《片名》与卡片对不上时改写为“这部”。
  String _sanitizeTitles(String text) {
    final known = {
      for (final drama in _memory.pushed) drama.title,
      if (_memory.current != null) _memory.current!.drama.title,
    };
    if (known.isEmpty) return text;
    return text.replaceAllMapped(RegExp(r'《([^》]{1,40})》'), (match) {
      final title = match.group(1)!;
      return known.contains(title) ? match.group(0)! : '这部';
    });
  }

  Future<void> _openDrama(Drama drama, int? episode) async {
    _memory.rememberOpened(drama);
    if (!mounted) return;
    await openPage<void>(
      context,
      (_) => DetailPage(
        store: widget.store,
        drama: drama,
        autoplay: true,
        initialEpisode: episode,
      ),
    );
  }

  void _runPlayerAction(String action) {
    final session = CurrentPlayback.session;
    if (session == null) return;
    switch (action) {
      case 'play':
        session.setPlaying(true);
      case 'pause':
        session.pause();
      case 'next':
        unawaited(session.next());
      case 'previous':
        unawaited(session.previous());
      case 'repeat':
        unawaited(session.seekTo(Duration.zero));
        session.setPlaying(true);
      default:
        if (action.startsWith('episode:')) {
          final number = int.tryParse(action.substring(8));
          if (number == null) return;
          final index = session.detail.episodes.indexWhere(
            (e) => e.number == number,
          );
          if (index >= 0) session.start(index);
        }
    }
    // 正在看回写记忆。
    _memory.rememberViewing(session.detail.drama, session.episode.number);
  }

  Future<void> _send(String raw) async {
    final text = raw.trim();
    if (text.isEmpty || _busy) return;
    _input.clear();
    _assistantBubble = null;
    _addBubble(_Bubble(mine: true, text: text));
    _memory.addChat(mine: true, text: text);
    _memory.addTurn('user', text);
    setState(() => _busy = true);
    try {
      // 本地指令层先接；未绑定时本地同样可用。
      final local = await _local.handle(text);
      if (!mounted) return;
      if (local.handled) {
        if (local.cards.isNotEmpty) {
          _addBubble(
            _Bubble(mine: false, cards: local.cards, label: local.label),
          );
          _memory.addChat(mine: false, cards: local.cards, label: local.label);
        }
        if (local.say.isNotEmpty) _say(local.say);
        if (local.action.isNotEmpty) _runPlayerAction(local.action);
        if (local.openDrama != null) {
          await _openDrama(local.openDrama!, local.openEpisode);
        }
        return;
      }
      if (!_bound) {
        // 先向官方确认一次绑定状态，真绑了就继续这句。
        await _device.refresh();
        if (!mounted) return;
        if (!_bound) {
          _pendingAfterBind = text;
          _say('这台设备还没绑定小智。先点上面的“手机号登录激活”，绑定好我马上接着帮你办，不用再说一遍。');
          _setStatus('设备未绑定 · 先登录绑定，绑定后自动继续', false, true);
          setState(() {});
          return;
        }
        _connectAgent();
      }
      _connectAgent();
      _agent!.send(text);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loginAndBind() async {
    if (!Platform.isAndroid && !Platform.isIOS && !Platform.isMacOS) {
      // 桌面无统一 WebView：系统浏览器登录 + 激活卡手动添加。
      await launchUrl(Uri.parse('https://xiaozhi.me/login'));
      _say('已在浏览器打开小智登录页。登录后在控制台添加设备，输入上面的 6 位激活码即可。');
      return;
    }
    final token = await openPage<String>(
      context,
      (_) => const XiaozhiLoginPage(),
    );
    if (!mounted || token == null || token.isEmpty) return;
    await _account.saveToken(token);
    await _device.refresh();
    if (!mounted) return;
    if (_device.code.length != 6) {
      // 可能已绑定过：核对设备绑定。
      final health = await _account.verifyDeviceBinding(_device.deviceId);
      if (!mounted) return;
      if (health == '正常') {
        await _device.markBound();
        await _afterBound();
        return;
      }
      _say('激活码还没准备好，点“立即检测一次”再试。');
      setState(() {});
      return;
    }
    final bind = await _account.bindDevice(_device.code);
    if (!mounted) return;
    if (bind.ok) {
      await _device.markBound();
      await _afterBound();
    } else {
      _say(bind.message);
      setState(() {});
    }
  }

  Future<void> _afterBound() async {
    if (!mounted) return;
    setState(() {});
    _say('绑定好了，我在线了。');
    if (_agent == null) {
      _connectAgent();
    } else {
      await _agent!.reconnectNow(force: true);
    }
    final pending = _pendingAfterBind;
    _pendingAfterBind = '';
    if (pending.isNotEmpty && mounted) {
      // 绑定前说的话自动续办（不重复上屏）。
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      if (mounted) _agent?.send(pending);
    }
  }

  Future<void> _detectOnce() async {
    _setStatus('正在检测绑定状态…', _connected, false);
    await _device.refresh();
    if (!mounted) return;
    if (_account.signedIn) {
      final health = await _account.verifyDeviceBinding(_device.deviceId);
      if (!mounted) return;
      if (health == '正常' && !_bound) {
        await _device.markBound();
        await _afterBound();
        return;
      }
    }
    setState(() {});
    _setStatus(
      _bound ? '已绑定小智账号' : '设备未绑定 · 本地找剧可用，登录后解锁云端对话',
      _connected,
      !_bound,
    );
    if (_bound && _agent == null) _connectAgent();
  }

  void _scrollDown() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: V3.medium,
        curve: V3.ease,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final height = MediaQuery.sizeOf(context).height * 0.82;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: V3Glass(
        radius: 24,
        color: V3.bgPrimary.withValues(alpha: 0.92),
        child: SizedBox(
          height: height,
          child: Column(
            children: [
              _header(),
              if (_ready && !_bound) _activationCard(),
              Expanded(child: _chatList()),
              _chips(),
              _inputRow(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header() => Padding(
    padding: const EdgeInsets.fromLTRB(18, 14, 10, 6),
    child: Row(
      children: [
        Container(
          width: 34,
          height: 34,
          decoration: const BoxDecoration(
            gradient: V3.accentGradient,
            shape: BoxShape.circle,
          ),
          child: const Icon(Icons.auto_awesome, size: 18, color: Colors.white),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tr('小智 · 找剧搭子'),
                style: const TextStyle(
                  color: V3.textPrimary,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
              GestureDetector(
                onTap: () => unawaited(_agent?.reconnectNow()),
                child: Text(
                  _status,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: _statusError
                        ? const Color(0xFFF59E0B)
                        : _connected
                        ? const Color(0xFF34D399)
                        : V3.textTertiary,
                    fontSize: 12,
                  ),
                ),
              ),
            ],
          ),
        ),
        IconButton(
          tooltip: tr('清空聊天'),
          icon: const Icon(Icons.delete_outline, color: V3.textTertiary),
          onPressed: () async {
            await _memory.clearChat();
            if (!mounted) return;
            setState(() {
              _bubbles
                ..clear()
                ..add(_Bubble(mine: false, text: '聊天已清空。想看什么题材？'));
            });
          },
        ),
        IconButton(
          icon: const Icon(Icons.close, color: V3.textTertiary),
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
    ),
  );

  Widget _activationCard() => Container(
    margin: const EdgeInsets.fromLTRB(16, 6, 16, 4),
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: Colors.white.withValues(alpha: 0.06),
      borderRadius: BorderRadius.circular(V3.radiusSheet),
      border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          tr('绑定小智账号后可云端对话找剧；未绑定本地找剧照常可用。对话经小智云端处理。'),
          style: const TextStyle(color: V3.textSecondary, fontSize: 13),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: DecoratedBox(
                decoration: const BoxDecoration(
                  gradient: V3.accentGradient,
                  borderRadius: BorderRadius.all(Radius.circular(999)),
                ),
                child: TextButton(
                  onPressed: () => unawaited(_loginAndBind()),
                  child: Text(
                    tr('手机号登录激活'),
                    style: const TextStyle(color: Colors.white),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            OutlinedButton(
              onPressed: () => unawaited(_detectOnce()),
              child: Text(tr('立即检测一次')),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: Text(
                '${tr('激活码')} ${_device.code.isEmpty ? '------' : _device.code} · MAC ${_device.deviceId}',
                style: const TextStyle(color: V3.textTertiary, fontSize: 12),
              ),
            ),
            IconButton(
              tooltip: tr('复制激活码'),
              icon: const Icon(Icons.copy, size: 16, color: V3.textTertiary),
              onPressed: () =>
                  Clipboard.setData(ClipboardData(text: _device.code)),
            ),
          ],
        ),
      ],
    ),
  );

  Widget _chatList() => ListView.builder(
    controller: _scroll,
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
    itemCount: _bubbles.length,
    itemBuilder: (context, index) {
      final bubble = _bubbles[index];
      return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Column(
          crossAxisAlignment: bubble.mine
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.start,
          children: [
            if (bubble.text.isNotEmpty)
              Container(
                constraints: BoxConstraints(
                  maxWidth: MediaQuery.sizeOf(context).width * 0.78,
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  gradient: bubble.mine ? V3.accentGradient : null,
                  color: bubble.mine
                      ? null
                      : Colors.white.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Text(
                  bubble.text,
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                ),
              ),
            if (bubble.cards.isNotEmpty) ...[
              if (bubble.label.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6, bottom: 6),
                  child: Text(
                    bubble.label,
                    style: const TextStyle(
                      color: V3.textTertiary,
                      fontSize: 12,
                    ),
                  ),
                ),
              SizedBox(
                height: 196,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: bubble.cards.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 10),
                  itemBuilder: (context, i) => _card(bubble.cards[i]),
                ),
              ),
            ],
          ],
        ),
      );
    },
  );

  Widget _card(Drama drama) => GestureDetector(
    onTap: () {
      _memory.anchorTo(drama);
      unawaited(_openDrama(drama, null));
    },
    child: SizedBox(
      width: 104,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(V3.radiusPoster),
            child: SizedBox(
              width: 104,
              height: 140,
              child: DramaCover(drama: drama, radius: V3.radiusPoster),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            drama.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: V3.textPrimary, fontSize: 13),
          ),
          Text(
            [
              if (drama.category.isNotEmpty) drama.category,
              if (drama.episodes > 0) tr('共{0}集', [drama.episodes]),
            ].join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: V3.textTertiary, fontSize: 11),
          ),
        ],
      ),
    ),
  );

  Widget _chips() => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
    child: Row(
      children: [
        for (final chip in const ['按口味推荐', '热门榜单', '继续观看', '追剧更新', '推荐一部玄幻的'])
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ActionChip(
              label: Text(chip),
              onPressed: () => unawaited(_send(chip)),
            ),
          ),
      ],
    ),
  );

  Widget _inputRow() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
    child: Row(
      children: [
        Expanded(
          child: TextField(
            controller: _input,
            style: const TextStyle(color: V3.textPrimary),
            decoration: InputDecoration(
              hintText: tr('跟小智说一句，比如：推荐一部玄幻的'),
              hintStyle: const TextStyle(color: V3.textTertiary),
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.07),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(999),
                borderSide: BorderSide.none,
              ),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 18,
                vertical: 12,
              ),
            ),
            textInputAction: TextInputAction.send,
            onSubmitted: (value) => unawaited(_send(value)),
          ),
        ),
        const SizedBox(width: 10),
        DecoratedBox(
          decoration: const BoxDecoration(
            gradient: V3.accentGradient,
            shape: BoxShape.circle,
          ),
          child: IconButton(
            icon: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.send_rounded, color: Colors.white),
            onPressed: () => unawaited(_send(_input.text)),
          ),
        ),
      ],
    ),
  );
}
