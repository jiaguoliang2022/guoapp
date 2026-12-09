import 'dart:async';

import '../core_bridge.dart';
import '../local_store.dart';
import '../models.dart';

/// 小智多站源聚合搜索：限并发逐源容错，超时先返回已到结果。
/// 红果模块与 catvod 爬虫模块同等参与；站源已按权限/开关过滤。
class XiaozhiSearch {
  XiaozhiSearch(this.repository, this.store);

  final AppRepository repository;
  final LocalStore store;

  static const _concurrency = 5;
  static const _timeout = Duration(seconds: 9);

  /// 关键词归一化：口语转标签、去后缀。
  static String normalizeKeyword(String raw) {
    var keyword = raw.trim();
    const spoken = {
      '女主搞事业': '大女主',
      '不要霸总': '甜宠',
      '甜一点': '甜宠',
      '土甜': '甜宠',
      '虐': '甜宠',
      '爽': '爽剧',
    };
    for (final entry in spoken.entries) {
      if (keyword.contains(entry.key)) return entry.value;
    }
    keyword = keyword
        .replaceAll(RegExp(r'(短剧|电视剧|剧集|的剧|剧)$'), '')
        .replaceAll(RegExp(r'^(推荐|帮我找|找|搜索|搜|想看|看看)'), '')
        .trim();
    return keyword.isEmpty ? raw.trim() : keyword;
  }

  Future<List<Drama>> search(String rawKeyword, {int limit = 8}) async {
    final keyword = normalizeKeyword(rawKeyword);
    if (keyword.isEmpty) return const [];
    final sources = store.sources;
    if (sources.isEmpty) return const [];
    // 当前站源优先排前。
    final ordered = [
      ...sources.where((s) => s.id == store.source),
      ...sources.where((s) => s.id != store.source),
    ];
    final results = <String, List<Drama>>{};
    var next = 0;
    Future<void> worker() async {
      while (next < ordered.length) {
        final site = ordered[next++];
        try {
          final page = await repository
              .catalog(site.id, query: keyword)
              .timeout(_timeout);
          if (page.items.isNotEmpty) results[site.id] = page.items;
        } catch (_) {
          // 单源失败/超时不拖垮聚合。
        }
      }
    }

    await Future.wait(
      [for (var i = 0; i < _concurrency && i < ordered.length; i++) worker()],
    ).timeout(_timeout + const Duration(seconds: 2), onTimeout: () => const []);

    // 按站源顺序合并，去重（归一化标题+集数），当前站源与集数多者优先。
    final seen = <String>{};
    final merged = <Drama>[];
    for (final site in ordered) {
      final items = [...?results[site.id]]
        ..sort((a, b) => b.episodes.compareTo(a.episodes));
      for (final drama in items) {
        final key = '${_titleKey(drama.title)}|${drama.episodes}';
        if (!seen.add(key)) continue;
        merged.add(drama);
        if (merged.length >= limit) return merged;
      }
    }
    return merged;
  }

  static String _titleKey(String title) =>
      title.replaceAll(RegExp(r'[\s《》【】\[\]（）()]'), '').toLowerCase();
}
