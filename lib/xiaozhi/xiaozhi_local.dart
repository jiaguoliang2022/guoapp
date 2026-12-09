import '../current_playback.dart';
import '../local_store.dart';
import '../models.dart';
import 'xiaozhi_memory.dart';
import 'xiaozhi_tools.dart';

/// 本地指令层结果：handled=false 表示没接住，整句上云。
class XiaozhiLocalResult {
  const XiaozhiLocalResult.handled({
    this.say = '',
    this.cards = const [],
    this.label = '',
    this.openDrama,
    this.openEpisode,
    this.action = '',
  }) : handled = true;

  const XiaozhiLocalResult.pass()
    : handled = false,
      say = '',
      cards = const [],
      label = '',
      openDrama = null,
      openEpisode = null,
      action = '';

  final bool handled;
  final String say;
  final List<Drama> cards;
  final String label;
  final Drama? openDrama;
  final int? openEpisode;
  final String action;
}

/// 确定性指令本地秒执行，开放语义才上云。
/// 顺序：序号选 → 指代（换一部/刚才那部/看到哪了）→ 播放器指令 →
/// 题材/榜单/口味本地出卡。带复杂条件且 >12 字的句子本地不接，整句上云。
class XiaozhiLocal {
  XiaozhiLocal({
    required this.store,
    required this.memory,
    required this.tools,
  });

  final LocalStore store;
  final XiaozhiMemory memory;
  final XiaozhiTools tools;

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
    '甜宠',
    '虐恋',
    '先婚后爱',
    '追妻',
    '大女主',
    '爽剧',
    '闪婚',
    '离婚',
  ];

  static const _cnDigits = {
    '零': 0,
    '一': 1,
    '二': 2,
    '两': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };

  /// 解析阿拉伯/中文集数：“第5集”“第五集”“第一百零五集”。
  static int? episodeNumber(String text) {
    final arabic = RegExp(r'第\s*(\d+)\s*[集话回]').firstMatch(text);
    if (arabic != null) return int.tryParse(arabic.group(1)!);
    final cn = RegExp(r'第\s*([零一二两三四五六七八九十百]+)\s*[集话回]').firstMatch(text);
    if (cn == null) return null;
    var value = 0;
    var section = 0;
    for (final char in cn.group(1)!.split('')) {
      if (char == '十') {
        section = (section == 0 ? 1 : section) * 10;
        value += section;
        section = 0;
      } else if (char == '百') {
        section = (section == 0 ? 1 : section) * 100;
        value += section;
        section = 0;
      } else {
        section = _cnDigits[char] ?? 0;
      }
    }
    value += section;
    return value > 0 ? value : null;
  }

  Future<XiaozhiLocalResult> handle(String raw) async {
    final text = raw.trim();
    if (text.isEmpty) return const XiaozhiLocalResult.pass();

    // 复杂条件长句整句上云，靠记忆回注理解。
    final complex =
        text.length > 12 &&
        (text.contains('不要') ||
            text.contains('不看') ||
            text.contains('但是') ||
            text.contains('不过'));
    if (complex) return const XiaozhiLocalResult.pass();

    // 序号选：第一部/第二个/第3个。
    final pick = _pickIndex(text);
    if (pick != null && memory.pushed.length > pick) {
      final drama = memory.pushed[pick];
      memory.anchorTo(drama);
      return XiaozhiLocalResult.handled(
        say: '好，就这部《${drama.title}》，点卡片就能看。',
        cards: [drama],
        label: '你选的',
      );
    }

    // 指代：换一部。
    if (RegExp(r'^(换一部|换一个|换个|再来一部|下一部)[。！!？?]?$').hasMatch(text)) {
      final drama = memory.nextPushed();
      if (drama != null) {
        memory.anchorTo(drama);
        return XiaozhiLocalResult.handled(
          say: '换这部《${drama.title}》看看？',
          cards: [drama],
          label: '换一部',
        );
      }
      final rows = await tools.recommendRows();
      if (rows.isNotEmpty) {
        memory.rememberPushed(rows);
        return XiaozhiLocalResult.handled(
          say: '给你换了几部新的，看看合不合口味。',
          cards: rows,
          label: '换一批',
        );
      }
    }

    // 指代：刚才那部 / 这部 + 播放或集数。
    final referent = RegExp(r'(刚才那部|刚刚那部|上一部|这部|那部)').hasMatch(text);
    if (referent) {
      final drama = memory.lastDiscussed();
      if (drama != null) {
        final episode = episodeNumber(text);
        if (episode != null || text.contains('播放') || text.contains('看')) {
          return XiaozhiLocalResult.handled(
            say: episode != null
                ? '好，《${drama.title}》第$episode集，这就打开。'
                : '好，打开《${drama.title}》。',
            cards: [drama],
            label: '刚才那部',
            openDrama: drama,
            openEpisode: episode,
          );
        }
        return XiaozhiLocalResult.handled(
          say: '刚才说的是《${drama.title}》，点卡片就能看。',
          cards: [drama],
          label: '刚才那部',
        );
      }
    }

    // 看到哪了。
    if (RegExp(r'(看到哪|看到第几集|我看到哪)').hasMatch(text)) {
      final current = memory.current;
      final history = store.history.firstOrNull;
      if (current != null) {
        return XiaozhiLocalResult.handled(
          say: '你在看《${current.drama.title}》第${current.episode}集。',
          cards: [current.drama],
          label: '正在看',
        );
      }
      if (history != null) {
        return XiaozhiLocalResult.handled(
          say: '上次看到《${history.drama.title}》第${history.episode}集。',
          cards: [history.drama],
          label: '继续观看',
        );
      }
      return const XiaozhiLocalResult.handled(say: '还没有观看记录，先找一部看看吧。');
    }

    // 播放器指令（有正在播放的 session 才接）。
    final player = _playerCommand(text);
    if (player != null) return player;

    // 播放《剧名》/ 播放某某。
    final playTitle = RegExp(r'^(播放|打开|看)\s*《?([^》，。！？]{2,30})》?\s*$')
        .firstMatch(text);
    if (playTitle != null) {
      final title = playTitle.group(2)!.trim();
      if (!const {'一下', '吧', '这个', '那个'}.contains(title)) {
        final result = await tools.call('self.drama.play', {'title': title});
        return XiaozhiLocalResult.handled(
          say: result.openDrama != null
              ? '好，打开《${result.openDrama!.title}》。'
              : '片库里没找到《$title》，换个名字试试？',
          cards: result.cards,
          label: result.label,
          openDrama: result.openDrama,
        );
      }
    }

    // 题材/榜单/口味本地出卡。
    final genre = _genres.where(text.contains).firstOrNull;
    if (genre != null &&
        (text.contains('推荐') ||
            text.contains('找') ||
            text.contains('想看') ||
            text.contains('来点') ||
            text.contains('来一部') ||
            text.length <= 8)) {
      final rows = await tools.search.search(genre);
      if (rows.isNotEmpty) {
        memory.rememberQuery(genre);
        memory.rememberPushed(rows);
        return XiaozhiLocalResult.handled(
          say: '给你找了几部$genre的，看看第一部合不合口味。',
          cards: rows,
          label: '$genre推荐',
        );
      }
    }
    if (RegExp(r'^(热门榜单|热门|榜单|热播|最近什么火|什么最火)').hasMatch(text)) {
      final rows = await tools.trendingRows();
      if (rows.isNotEmpty) {
        memory.rememberPushed(rows);
        return XiaozhiLocalResult.handled(
          say: '这是现在的热门榜单，第一部最火。',
          cards: rows,
          label: '热门榜单',
        );
      }
    }
    if (RegExp(r'(猜我喜欢|按我口味|按我的口味|随便来点|随便推荐)').hasMatch(text)) {
      final rows = await tools.recommendRows();
      if (rows.isNotEmpty) {
        memory.rememberPushed(rows);
        return XiaozhiLocalResult.handled(
          say: '按你平时的口味挑了几部，看看第一部。',
          cards: rows,
          label: '按你的口味推荐',
        );
      }
    }
    if (RegExp(r'^(继续观看|继续看|上次没看完)').hasMatch(text)) {
      final entries = store.history.take(8).toList();
      if (entries.isNotEmpty) {
        final rows = [for (final e in entries) e.drama];
        memory.rememberPushed(rows);
        return XiaozhiLocalResult.handled(
          say:
              '上次看到《${entries.first.drama.title}》第${entries.first.episode}集，点卡片接着看。',
          cards: rows,
          label: '继续观看',
        );
      }
      return const XiaozhiLocalResult.handled(say: '还没有观看记录，先找一部看看吧。');
    }

    return const XiaozhiLocalResult.pass();
  }

  int? _pickIndex(String text) {
    final match = RegExp(r'^第\s*(\d+|[一二两三四五六七八九十])\s*[部个][。！!？?]?$')
        .firstMatch(text);
    if (match == null) return null;
    final raw = match.group(1)!;
    final value =
        int.tryParse(raw) ?? _cnDigits[raw] ?? (raw == '十' ? 10 : null);
    if (value == null || value < 1) return null;
    return value - 1;
  }

  XiaozhiLocalResult? _playerCommand(String text) {
    final session = CurrentPlayback.session;
    final episode = episodeNumber(text);
    String? action;
    var say = '';
    if (RegExp(r'^(暂停|停一下|先停)[。！!？?]?$').hasMatch(text)) {
      action = 'pause';
      say = '已暂停。';
    } else if (RegExp(r'^(播放|继续播放|继续播|接着播)[。！!？?]?$').hasMatch(text)) {
      action = 'play';
      say = '继续播放。';
    } else if (RegExp(r'^(下一集|下集)[。！!？?]?$').hasMatch(text)) {
      action = 'next';
      say = '下一集。';
    } else if (RegExp(r'^(上一集|上集)[。！!？?]?$').hasMatch(text)) {
      action = 'previous';
      say = '上一集。';
    } else if (RegExp(r'^(重播|从头播|重新播放)[。！!？?]?$').hasMatch(text)) {
      action = 'repeat';
      say = '从头播放这一集。';
    } else if (episode != null && RegExp(r'^(播放|看|跳到|去)?\s*第').hasMatch(text)) {
      // 无 session 时“第N集”可能指刚才那部，交给指代/上云处理。
      if (session == null) return null;
      action = 'episode:$episode';
      say = '跳到第$episode集。';
    }
    if (action == null) return null;
    if (session == null) {
      return const XiaozhiLocalResult.handled(say: '当前没有正在播放的剧，先选一部播放吧。');
    }
    return XiaozhiLocalResult.handled(say: say, action: action);
  }
}
