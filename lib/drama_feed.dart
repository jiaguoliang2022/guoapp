import 'dart:async';

import 'package:flutter/foundation.dart';

import 'models.dart';

typedef PageLoader = Future<CatalogPage> Function(int page, bool force);

class DramaFeed extends ChangeNotifier {
  DramaFeed({
    required this.load,
    this.cached,
    this.cumulative = false,
    this.autoRetryDelays = const [
      Duration(milliseconds: 600),
      Duration(milliseconds: 1500),
    ],
  });
  final PageLoader load;
  final Future<CatalogPage> Function()? cached;
  final bool cumulative;

  /// 换站源首拉常因爬虫冷启动/上游瞬时失败而空手而归，
  /// 以前要用户点重试才出数据。首拉失败且无任何条目时
  /// 按此间隔自动重试（force 绕过空缓存）；真空站源
  /// （无错误空页）不重试，避免无谓请求放大。
  final List<Duration> autoRetryDelays;

  List<Drama> _items = const [];
  bool _loading = false;
  bool _loadingMore = false;
  bool _hasMore = false;
  String _error = '';
  int _next = 1;
  int _generation = 0;
  bool _disposed = false;

  List<Drama> get items => _items;
  bool get loading => _loading;
  bool get loadingMore => _loadingMore;
  bool get hasMore => _hasMore;
  String get error => _error;
  bool get canLoadMore =>
      _hasMore && !_loading && !_loadingMore && _error.isEmpty;

  Future<void> reload({bool force = false}) async {
    final generation = ++_generation;
    _loading = true;
    _loadingMore = false;
    _error = '';
    _notify();
    if (!force && cached != null) {
      try {
        final page = await cached!();
        if (generation != _generation) return;
        if (page.items.isNotEmpty) {
          _accept(page, more: false, requested: page.page);
          if (page.fresh && page.warning.isEmpty) {
            _loading = false;
            _notify();
            return;
          }
          _notify();
        }
      } catch (_) {}
    }
    await _fetch(generation, page: 1, force: force, more: false);
    var attempt = 0;
    for (final delay in autoRetryDelays) {
      attempt++;
      if (generation != _generation || _disposed) return;
      if (_items.isNotEmpty || _error.isEmpty) return;
      // 被并发取消的请求多等一轮：取消源头常是同批预取，
      // 前两次重试可能仍撞上，第三次基本已平息。
      if (attempt > 2 && !_error.contains('中断')) return;
      _loading = true;
      _notify();
      await Future<void>.delayed(delay);
      if (generation != _generation || _disposed) return;
      await _fetch(generation, page: 1, force: true, more: false);
    }
  }

  Future<void> loadMore() async {
    if (_loading || _loadingMore || !_hasMore) return;
    final generation = ++_generation;
    _loadingMore = true;
    _error = '';
    _notify();
    await _fetch(generation, page: _next, force: false, more: true);
  }

  void update(Drama drama) {
    if (!_items.any((item) => item.id == drama.id)) return;
    _items = [
      for (final item in _items) item.id == drama.id ? item.merge(drama) : item,
    ];
    _notify();
  }

  Future<void> _fetch(
    int generation, {
    required int page,
    required bool force,
    required bool more,
  }) async {
    try {
      final result = await load(page, force);
      if (generation != _generation) return;
      _accept(result, more: more, requested: page);
    } catch (error) {
      if (generation != _generation) return;
      _error = _friendlyError(error.toString());
    }
    _loading = _loadingMore = false;
    _notify();
  }

  void _accept(CatalogPage page, {required bool more, required int requested}) {
    // 刷新拿到空页（上游瞬时空结果/部分失败）不能清掉已有
    // 列表，与日历/排行榜同口径：保留旧数据与分页位置，
    // warning 照常透出；首次加载本就为空时仍进空状态。
    final keepOld =
        page.items.isEmpty && _items.isNotEmpty && (cumulative || !more);
    if (keepOld) {
      _error = _friendlyError(page.warning);
      return;
    }
    if (cumulative || !more) {
      _items = page.items;
    } else {
      final known = {for (final item in _items) item.id};
      _items = [
        ..._items,
        for (final item in page.items)
          if (known.add(item.id)) item,
      ];
    }
    final failed = page.warning.isNotEmpty;
    _next = failed ? requested : page.page + 1;
    _hasMore = page.hasMore || failed;
    _error = _friendlyError(page.warning);
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    super.dispose();
  }
}

/// 原生层英文取消/超时错误不直接给用户看。
String _friendlyError(String raw) {
  final lower = raw.toLowerCase();
  if (lower.contains('context canceled') ||
      lower.contains('context cancelled') ||
      lower.contains('request canceled') ||
      lower.contains('request cancelled')) {
    return '站源响应被中断，请重试';
  }
  if (lower.contains('context deadline exceeded')) {
    return '站源响应超时，请重试';
  }
  // Go 网络错误形如「站名连接失败： Get "http://…?[redacted]": 原因」，
  // 长 URL 把关键原因挤到截断之外。去掉 Get "URL": 前缀，
  // 只留站名与原因，原因一眼可见。
  final match = RegExp(r'^(.*?)[:：]\s*(?:Get|Post|Head)\s+"[^"]*":\s*(.+)$',
          dotAll: true)
      .firstMatch(raw.trim());
  if (match != null) {
    return '${match.group(1)}：${match.group(2)!.trim()}';
  }
  return raw;
}
