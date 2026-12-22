import 'dart:async';

import 'core_bridge.dart';
import 'detail_cache.dart';
import 'local_store.dart';
import 'models.dart';

/// 详情缓存+预取的共享服务：同一 LocalStore（同进程）
/// 内详情页与首页预取共用同一缓存镜像与同一预取队列，
/// 去重与 Python 同实例串行才成立。按当前用户隔离：
/// 切用户即换缓存文件与队列，旧用户队列任务完成也只写
/// 旧用户缓存文件，不串到新用户。无痕站源不读不写不预取
/// （无痕口径：不保存本地缓存）。
class DetailCacheService {
  DetailCacheService._(this.store, this.repository, this.profileId)
    : cache = DetailCacheStore(store.files, profileId) {
    queue = DetailPrefetchQueue(
      fetch: _fetchAndCache,
      serialSource: repository.isPythonSpiderSource,
    );
  }

  final LocalStore store;
  final AppRepository repository;
  final String profileId;
  final DetailCacheStore cache;
  late final DetailPrefetchQueue queue;

  static final _byStore = Expando<DetailCacheService>('detailCacheService');

  factory DetailCacheService.forStore(
    LocalStore store,
    AppRepository repository,
  ) {
    final existing = _byStore[store];
    if (existing != null &&
        identical(existing.repository, repository) &&
        existing.profileId == store.profile.id) {
      return existing;
    }
    return _byStore[store] = DetailCacheService._(
      store,
      repository,
      store.profile.id,
    );
  }

  bool _usable(Drama drama) =>
      store.profile.id == profileId &&
      store.allowsSource(drama.source) &&
      !store.isIncognito(drama.source);

  Future<CachedDramaDetail?> peek(Drama drama) async {
    if (!_usable(drama)) return null;
    return cache.peek(drama);
  }

  /// 详情页前台加载成功后顺手落盘，下次继续观看秒开。
  Future<void> putFresh(DramaDetail detail) async {
    if (!_usable(detail.drama)) return;
    await cache.put(detail);
  }

  /// 后台刷新（SWR/预取共用队列）：不抢 resolve 的
  /// 后台优先级拉详情，成功落盘并返回新详情，失败抛给
  /// 调用方决定保留缓存（预取调用方忽略失败）。
  Future<DramaDetail> refresh(Drama drama, {bool front = false}) =>
      queue.enqueue(drama, front: front);

  Future<DramaDetail> _fetchAndCache(Drama drama) async {
    if (!_usable(drama)) {
      // 已切用户/无权/无痕：不打站源，空成功让调用方
      // 保留既有缓存渲染，不报错打扰。
      return DramaDetail(drama, const []);
    }
    final detail = await repository.detailBackground(drama);
    if (detail.episodes.isNotEmpty || detail.playLines.isNotEmpty) {
      await cache.put(detail);
    }
    return detail;
  }

  /// 继续观看预取名单：大卡片（名单首）插队首，其余按
  /// 最近观看顺序 FIFO 排队不丢弃。缓存还新（6 小时内）
  /// 的跳过重复拉取；无权/无痕跳过。名单上限与缓存上限
  /// 对齐 24 部，排再多也会被淘汰、白打站源。
  void prefetchContinue(List<WatchEntry> entries) {
    // 预加载开关关着就不预取（与 explore_feed 同口径，
    // 服务层兜底防其它调用方绕过）。SWR refresh 不受
    // 此限：那是用户已点开详情后的后台刷新。
    if (!store.playbackPreferences.preload) return;
    final seen = <String>{};
    final dramas = [
      for (final entry in entries)
        if (seen.add(DetailCacheStore.keyOf(entry.drama)) &&
            _usable(entry.drama))
          entry.drama,
    ].take(DetailCacheStore.maxEntries).toList();
    if (dramas.isEmpty) return;
    unawaited(() async {
      for (var i = 0; i < dramas.length; i++) {
        final drama = dramas[i];
        final cached = await cache.peek(drama, touch: false);
        if (cached != null &&
            DateTime.now().difference(cached.savedAt) <
                DetailCacheStore.prefetchFreshAge) {
          continue;
        }
        // 首个（大卡片）队首，其余 FIFO；失败不中断名单。
        unawaited(
          refresh(drama, front: i == 0).catchError((Object _) {
            return DramaDetail(drama, const []);
          }),
        );
      }
    }());
  }
}
