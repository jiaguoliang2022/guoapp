import 'dart:async';

import '../models.dart';
import 'xiaozhi_store.dart';

/// 小智本机会话记忆：最近轮次原话、推过的剧、锚点、正在看的剧+集数，
/// 以及面板可见聊天记录。工具结果不受 16 字限制，靠它理解指代。
class XiaozhiMemory {
  XiaozhiMemory(this.store);

  final XiaozhiStore store;

  static const _maxTurns = 16;
  static const _maxPushed = 12;
  static const _maxChat = 80;

  List<({String role, String text})> get turns {
    final raw = store.get('turns');
    if (raw is! List) return const [];
    return [
      for (final row in raw)
        if (row is Map)
          (role: row['r']?.toString() ?? '', text: row['t']?.toString() ?? ''),
    ];
  }

  void addTurn(String role, String text) {
    final clean = text.trim();
    if (clean.isEmpty) return;
    final kept = clean.length > 240 ? clean.substring(0, 240) : clean;
    final list = turns.toList();
    if (list.isNotEmpty && list.last.role == role && list.last.text == kept) {
      return;
    }
    list.add((role: role, text: kept));
    final trimmed = list.length > _maxTurns
        ? list.sublist(list.length - _maxTurns)
        : list;
    unawaited(
      store.update({
        'turns': [
          for (final turn in trimmed) {'r': turn.role, 't': turn.text},
        ],
      }),
    );
  }

  List<Drama> get pushed {
    final raw = store.get('pushed');
    if (raw is! List) return const [];
    return [
      for (final row in raw)
        if (row is Map) Drama.fromJson(Map<String, dynamic>.from(row)),
    ];
  }

  void rememberPushed(List<Drama> rows) {
    if (rows.isEmpty) return;
    final merged = <String, Drama>{};
    for (final drama in rows) {
      if (drama.id.isNotEmpty) merged[drama.id] = drama;
    }
    for (final drama in pushed) {
      merged.putIfAbsent(drama.id, () => drama);
    }
    final kept = merged.values.take(_maxPushed).toList();
    unawaited(
      store.update({
        'pushed': [for (final drama in kept) drama.toJson()],
        if (kept.isNotEmpty) 'anchor': kept.first.id,
      }),
    );
  }

  void rememberQuery(String keyword) {
    final clean = keyword.trim();
    if (clean.isEmpty) return;
    unawaited(
      store.update({
        'query': clean.length > 80 ? clean.substring(0, 80) : clean,
      }),
    );
  }

  ({Drama drama, int episode})? get current {
    final raw = store.get('current');
    if (raw is! Map) return null;
    final series = raw['series'];
    if (series is! Map) return null;
    final episode = (raw['episode'] as num?)?.toInt() ?? 1;
    return (
      drama: Drama.fromJson(Map<String, dynamic>.from(series)),
      episode: episode < 1 ? 1 : episode,
    );
  }

  void rememberOpened(Drama drama) {
    final old = current;
    final episode = old?.drama.id == drama.id ? old!.episode : 1;
    rememberViewing(drama, episode);
  }

  void rememberViewing(Drama drama, int episode) {
    unawaited(
      store.update({
        'current': {
          'series': drama.toJson(),
          'episode': episode < 1 ? 1 : episode,
        },
        'anchor': drama.id,
      }),
    );
  }

  void anchorTo(Drama drama) => unawaited(store.update({'anchor': drama.id}));

  /// “换一部”：在上一批推荐里找还没看的一部。
  Drama? nextPushed() {
    final list = pushed;
    if (list.isEmpty) return null;
    if (list.length == 1) return list.first;
    final anchor = store.text('anchor');
    final currentId = current?.drama.id ?? '';
    final anchorIndex = list.indexWhere((d) => d.id == anchor);
    final ordered = anchorIndex >= 0
        ? [...list.sublist(anchorIndex + 1), ...list.take(anchorIndex + 1)]
        : list;
    for (final drama in ordered) {
      if (drama.id != currentId) return drama;
    }
    return ordered.first;
  }

  /// “刚才那部”：优先锚点，再退回正在看的。
  Drama? lastDiscussed() {
    final list = pushed;
    final anchor = store.text('anchor');
    for (final drama in list) {
      if (drama.id == anchor) return drama;
    }
    return current?.drama ?? list.firstOrNull;
  }

  /// 清空聊天上下文；绑定与正在看保留。
  Future<void> clearChat() =>
      store.remove(['turns', 'pushed', 'query', 'anchor', 'chat']);

  /// 工具结果前缀，约 200 字内。
  String contextLine() {
    var lastUser = '';
    for (final turn in turns.reversed) {
      if (turn.role == 'user') {
        lastUser = turn.text;
        break;
      }
    }
    if (lastUser.length > 48) lastUser = lastUser.substring(0, 48);
    var query = store.text('query');
    if (query.length > 24) query = query.substring(0, 24);
    final names = pushed
        .take(4)
        .map(
          (d) =>
              '《${d.title.length > 16 ? d.title.substring(0, 16) : d.title}》',
        )
        .join('、');
    final watching = current == null
        ? ''
        : '《${current!.drama.title.length > 20 ? current!.drama.title.substring(0, 20) : current!.drama.title}》第${current!.episode}集';
    final parts = <String>[
      if (lastUser.isNotEmpty) '用户上次说：$lastUser',
      if (query.isNotEmpty) '上次搜的是：$query',
      if (names.isNotEmpty) '上次推过：$names',
      if (watching.isNotEmpty) '正在看：$watching',
    ];
    if (parts.isEmpty) return '';
    return '【本机会话记忆】${parts.join('；')}。'
        '用户说“换一部/刚才那部/继续看”时按这份记忆理解，不要当成第一次对话。';
  }

  // ---- 可见聊天记录（只用于 UI 恢复，不发模型） ----

  List<({bool mine, String text, List<Drama> cards, String label})> get chat {
    final raw = store.get('chat');
    if (raw is! List) return const [];
    return [
      for (final row in raw)
        if (row is Map)
          (
            mine: row['mine'] == true,
            text: row['text']?.toString() ?? '',
            cards: [
              for (final card in (row['cards'] as List? ?? const []))
                if (card is Map)
                  Drama.fromJson(Map<String, dynamic>.from(card)),
            ],
            label: row['label']?.toString() ?? '',
          ),
    ];
  }

  void addChat({
    required bool mine,
    String text = '',
    List<Drama> cards = const [],
    String label = '',
  }) {
    if (text.trim().isEmpty && cards.isEmpty) return;
    final list = chat.toList()
      ..add((mine: mine, text: text, cards: cards, label: label));
    final trimmed = list.length > _maxChat
        ? list.sublist(list.length - _maxChat)
        : list;
    unawaited(
      store.update({
        'chat': [
          for (final item in trimmed)
            {
              'mine': item.mine,
              'text': item.text,
              'label': item.label,
              'cards': [for (final drama in item.cards) drama.toJson()],
            },
        ],
      }),
    );
  }
}
