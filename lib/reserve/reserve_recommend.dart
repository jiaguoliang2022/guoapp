import 'dart:async';

import '../aggregate_search.dart';
import '../core_bridge.dart';
import '../local_store.dart';
import '../models.dart';
import 'taste_profile.dart';

/// 看完无限流同类推荐（红果式）：刚看完这部是强信号，
/// 同题材/同风格优先，再叠加长期口味画像（收藏、播放记录、
/// 搜索）排序；已看、明确不要的题材、VIP 剧都不进自动播放
/// 候选，宁可少推不凑数。
abstract final class ReserveRecommend {
  /// 看完后浮层倒计时秒数，到点自动播放推荐剧。
  static const countdownSeconds = 5;

  /// 从候选池挑同类同风格：与当前剧共享标签越多个越靠前，
  /// 同分类再加成，长期口味分（[TasteProfile.score]）
  /// 决定同档次里谁更对他胃口。池子原顺序作最后 tie-break
  /// （站源推荐/榜单的热度顺序不丢）。
  static List<Drama> pick({
    required Drama current,
    required Iterable<Drama> pool,
    required TasteProfile taste,
    Set<String> excludeIds = const {},
    Set<String> excludeTitles = const {},
    int limit = 5,
  }) {
    final currentTags = TasteProfile.tagsOf(current).toSet();
    final seenTitles = <String>{};
    final rows = <({Drama drama, double score, int order})>[];
    var order = 0;
    for (final drama in pool) {
      order++;
      if (drama.id.isEmpty || drama.id == current.id || drama.vip) continue;
      if (excludeIds.contains(drama.id)) continue;
      final titleKey = TasteProfile.titleKeyOf(drama.title);
      if (excludeTitles.contains(titleKey)) continue;
      if (!seenTitles.add(titleKey)) continue;
      if (taste.isHardAvoid(drama)) continue;
      final shared = TasteProfile.tagsOf(drama)
          .where(currentTags.contains)
          .length;
      var score = shared * 3.0 + taste.score(drama);
      if (drama.category.isNotEmpty && drama.category == current.category) {
        score += 2;
      }
      // 同站源解析/播放链路刚验证过，轻微优先，少一次跨站失败。
      if (drama.source == current.source) score += 0.5;
      rows.add((drama: drama, score: score, order: order));
    }
    rows.sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      return byScore != 0 ? byScore : a.order.compareTo(b.order);
    });
    return [for (final row in rows.take(limit)) row.drama];
  }

  /// 为什么推这部：只说真实命中的共享标签与口味点，不编。
  static List<String> reasons({
    required Drama current,
    required Drama candidate,
    required TasteProfile taste,
  }) {
    final currentTags = TasteProfile.tagsOf(current).toSet();
    final shared = [
      for (final tag in TasteProfile.tagsOf(candidate))
        if (currentTags.contains(tag)) tag,
    ];
    final reasons = <String>[...shared.take(2)];
    for (final reason in taste.reasonsFor(candidate)) {
      if (!reasons.contains(reason)) reasons.add(reason);
    }
    return reasons.take(3).toList();
  }

  /// 拉候选池并排序：站源推荐 + 爱看题材/当前剧标签定向
  /// 聚合搜索 + 同站同分类目录 + 榜单兜底，多路并行、单路
  /// 失败不拖垮整体。无痕模式不读历史/搜索记录，只按当前
  /// 剧同类挑。
  static Future<({List<Drama> candidates, TasteProfile taste})> fetch({
    required AppRepository repository,
    required LocalStore store,
    required Drama current,
    Set<String> excludeIds = const {},
    Set<String> excludeTitles = const {},
  }) async {
    final incognito = store.incognitoBrowse != 'off';
    final taste = incognito
        ? TasteProfile.build()
        : TasteProfile.build(
            favorites: store.favoritesAll,
            history: store.historyAll,
            recentSearches: store.recentSearches,
          );

    final pool = <String, Drama>{};
    void addAll(Iterable<Drama> rows) {
      for (final drama in rows) {
        if (drama.id.isNotEmpty) pool.putIfAbsent(drama.id, () => drama);
      }
    }

    // 定向搜索只用片库认的题材词，冷门标签搜了也白搜。
    final searchTags = <String>{
      for (final tag in TasteProfile.tagsOf(current))
        if (TasteProfile.knownTags.contains(tag)) tag,
      ...taste.topLikes,
    }.take(3);
    final aggregate = AggregateSearch(
      repository,
      store,
      perSourceTimeout: const Duration(seconds: 8),
    );

    await Future.wait([
      for (final site in store.sources.where((s) => s.recommends).take(4))
        () async {
          try {
            final page = await repository
                .recommendations(site.id, 'find_drama')
                .timeout(const Duration(seconds: 8));
            addAll(page.items);
          } catch (_) {}
        }(),
      if (current.category.isNotEmpty)
        () async {
          try {
            final page = await repository
                .catalog(current.source)
                .timeout(const Duration(seconds: 8));
            addAll(page.items);
          } catch (_) {}
        }(),
      for (final tag in searchTags)
        () async {
          try {
            final progress = await aggregate
                .search(tag)
                .last
                .timeout(const Duration(seconds: 9));
            addAll(progress.groups.map((group) => group.first).take(8));
          } catch (_) {}
        }(),
      // 榜单兜底：推荐/搜索都薄时靠热度榜补池。
      () async {
        try {
          final boards = await repository.rankingBoards().timeout(
            const Duration(seconds: 8),
          );
          for (final board in boards) {
            if (!store.allowsSource(board.source)) continue;
            try {
              final page = await repository
                  .rankings(board)
                  .timeout(const Duration(seconds: 8));
              addAll(
                page.items
                    .map((item) => item.drama)
                    .whereType<Drama>()
                    .take(20),
              );
              break;
            } catch (_) {}
          }
        } catch (_) {}
      }(),
    ]).timeout(const Duration(seconds: 12), onTimeout: () => const []);

    final candidates = pick(
      current: current,
      pool: pool.values,
      taste: taste,
      excludeIds: {
        ...excludeIds,
        if (!incognito)
          for (final entry in store.historyAll) entry.drama.id,
      },
      excludeTitles: {
        for (final title in excludeTitles) TasteProfile.titleKeyOf(title),
        if (!incognito)
          for (final entry in store.historyAll)
            TasteProfile.titleKeyOf(entry.drama.title),
      },
    );
    return (candidates: candidates, taste: taste);
  }
}
