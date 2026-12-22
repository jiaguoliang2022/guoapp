import 'dart:async';
import 'dart:convert';

import 'local_files.dart';
import 'models.dart';

/// 继续观看秒开的详情+选集落盘缓存（借鉴 Mnyyds 的思路自写，
/// GPL-3.0 同许可）：每用户最多 24 部、7 天内先行渲染并起播，
/// 后台 SWR 刷新无感替换，刷新失败保留缓存。缓存是新增的
/// 可再生数据，单独落 `users/<id>/detailCache.json`，不动
/// 观看历史等既有记录格式；老用户无此文件即按无缓存走，
/// 首次打开详情成功后自动写入。损坏/超龄/超限都只丢缓存，
/// 绝不连带丢历史、收藏等真实记录。
class CachedDramaDetail {
  const CachedDramaDetail(this.detail, this.savedAt);
  final DramaDetail detail;
  final DateTime savedAt;
}

class DetailCacheStore {
  DetailCacheStore(this.files, this.profileId, {DateTime Function()? now})
    : _now = now ?? DateTime.now {
    _live.add(this);
  }

  static const maxEntries = 24;
  static const maxAge = Duration(days: 7);

  /// 预取时缓存新于此时长就不重复拉详情，避免每次进首页
  /// 都把继续观看名单整排重刷一遍打站源；点开时 SWR 仍刷新。
  static const prefetchFreshAge = Duration(hours: 6);

  /// 单条上限：选集 raw 异常膨胀时不落盘，防 24 条撑爆存储。
  static const _maxEntryBytes = 2 * 1024 * 1024;

  final LocalFiles files;
  final String profileId;
  final DateTime Function() _now;

  String get _file => 'users/$profileId/detailCache.json';

  /// 内存镜像（旧→新，LinkedHashMap 插入序即 LRU 序）：
  /// 冷启动首次 peek/put 时从盘上载入一次，之后同进程
  /// 秒开不读盘。key 为 `source\nid`，同 id 不同站源不串。
  final _entries = <String, CachedDramaDetail>{};
  Future<void>? _loading;
  Future<void> _writes = Future<void>.value();
  int _generation = 0;

  /// 已构造的实例登记表：设置「清理缓存」经仓储层清盘时
  /// 同步清掉内存镜像，否则清完同进程仍命中旧缓存。
  /// 实例随用户切换产生、数量有界，clear 后只剩空壳。
  static final _live = <DetailCacheStore>{};

  static String keyOf(Drama drama) => '${drama.source}\n${drama.id}';

  Future<void> _ensureLoaded() {
    final generation = _generation;
    return _loading ??= () async {
      Object? raw;
      try {
        raw = await files.read(_file);
      } catch (_) {
        // 缓存文件损坏只当无缓存：下次 put 覆盖重写，
        // 不隔离、不报错、不挡详情正常加载。
        raw = null;
      }
      if (generation != _generation) return;
      final rows = raw is Map ? raw['entries'] : null;
      if (rows is List) {
        for (final row in rows) {
          final entry = _decode(row);
          if (entry == null) continue;
          _entries.remove(keyOf(entry.detail.drama));
          _entries[keyOf(entry.detail.drama)] = entry;
        }
      }
      _prune();
    }();
  }

  bool _expired(CachedDramaDetail entry) =>
      _now().difference(entry.savedAt) > maxAge;

  void _prune() {
    _entries.removeWhere((_, entry) => _expired(entry));
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  /// 7 天内的缓存先行返回；超龄视为失效并淘汰（走正常
  /// 加载+幕布兜底），不拿过期选集秒开播错集。
  /// [touch] 为假时只查不刷新 LRU 序（预取名单批量
  /// 检查用，否则名单首的大卡片会被后续检查挤成最旧）。
  Future<CachedDramaDetail?> peek(Drama drama, {bool touch = true}) async {
    await _ensureLoaded();
    final key = keyOf(drama);
    final entry = _entries[key];
    if (entry == null) return null;
    if (_expired(entry)) {
      _entries.remove(key);
      _persist();
      return null;
    }
    if (touch) {
      // 命中即刷新 LRU 序：常看的剧不被新剧挤掉。
      _entries.remove(key);
      _entries[key] = entry;
    }
    return entry;
  }

  Future<void> put(DramaDetail detail) async {
    if (detail.episodes.isEmpty && detail.playLines.isEmpty) return;
    final encoded = _encode(detail, _now());
    if (encoded == null) return;
    await _ensureLoaded();
    final key = keyOf(detail.drama);
    _entries.remove(key);
    _entries[key] = CachedDramaDetail(detail, _now());
    _prune();
    _persist();
    await _writes;
  }

  /// 串行落盘：并发 put 共用同一 .tmp 临时文件，
  /// 不串行会互相踩写出半截 JSON。
  void _persist() {
    final snapshot = {
      'version': 1,
      'entries': [
        for (final entry in _entries.values)
          ?_encode(entry.detail, entry.savedAt),
      ],
    };
    _writes = _writes.then((_) async {
      try {
        await files.write(_file, snapshot);
      } catch (_) {
        // 落盘失败只丢这次缓存，内存镜像仍可秒开，
        // 不向详情/播放路径抛错。
      }
    });
  }

  Future<void> clear() async {
    // 代次递增作废在途载入，清完可立即重新积累缓存。
    _generation++;
    _loading = null;
    _entries.clear();
    await _writes.catchError((Object _) {});
    await files.removeFile(_file).catchError((Object _) {});
  }

  /// 设置「清理缓存」闭环：清全部用户的详情缓存盘文件
  /// 与同进程内存镜像。只清可再生缓存，不动历史/收藏。
  static Future<void> clearAll(
    LocalFiles files,
    List<String> profileIds,
  ) async {
    await Future.wait([
      for (final store in _live.where((store) => identical(store.files, files)))
        store.clear(),
    ]);
    for (final id in profileIds) {
      await files
          .removeFile('users/$id/detailCache.json')
          .catchError((Object _) {});
    }
  }

  /// 测试/诊断用：当前缓存剧 id（旧→新）。
  Future<List<String>> cachedDramaIds() async {
    await _ensureLoaded();
    return [for (final entry in _entries.values) entry.detail.drama.id];
  }

  Map<String, dynamic>? _encode(DramaDetail detail, DateTime savedAt) {
    try {
      final entry = <String, dynamic>{
        'savedAt': savedAt.millisecondsSinceEpoch,
        'drama': detail.drama.toJson(),
        'chapters': [for (final episode in detail.episodes) episode.raw],
        'playLines': [
          for (final line in detail.playLines)
            {
              'id': line.id,
              'name': line.name,
              'chapters': [for (final episode in line.episodes) episode.raw],
            },
        ],
        'lineId': detail.lineId,
        'warning': detail.warning,
      };
      if (utf8.encode(jsonEncode(entry)).length > _maxEntryBytes) return null;
      return entry;
    } catch (_) {
      // raw 含不可 JSON 化内容时放弃缓存该剧，不影响播放。
      return null;
    }
  }

  CachedDramaDetail? _decode(Object? row) {
    try {
      if (row is! Map) return null;
      final json = Map<String, dynamic>.from(row);
      final savedAt = DateTime.fromMillisecondsSinceEpoch(
        (json['savedAt'] as num?)?.toInt() ?? 0,
      );
      final drama = Drama.fromJson(
        Map<String, dynamic>.from(json['drama'] as Map),
      );
      if (drama.id.isEmpty) return null;
      List<Episode> episodesOf(Object? rows) => [
        for (var i = 0; i < (rows as List? ?? const []).length; i++)
          Episode(Map<String, dynamic>.from((rows as List)[i] as Map), i + 1),
      ];
      final lines = [
        for (final line in json['playLines'] as List? ?? const [])
          PlayLine(
            id: (line as Map)['id'] as String? ?? '',
            name: line['name'] as String? ?? '',
            episodes: episodesOf(line['chapters']),
          ),
      ].where((line) => line.episodes.isNotEmpty).toList();
      final episodes = episodesOf(json['chapters']);
      if (episodes.isEmpty && lines.isEmpty) return null;
      return CachedDramaDetail(
        DramaDetail(
          drama,
          episodes,
          warning: json['warning'] as String? ?? '',
          playLines: lines,
          lineId: json['lineId'] as String? ?? '',
        ),
        savedAt,
      );
    } catch (_) {
      return null;
    }
  }
}

/// 详情预取队列：并发 2、FIFO 不丢弃、继续观看大卡片
/// 可插队首。同剧重复入队去重（排队中插队首只挪位，
/// 在途共享同一结果）。Python 站源同实例串行：同一
/// source 的串行任务同时只跑一个，后面的同站任务等，
/// 其他站任务可越过它先跑（FIFO 只在可跑集合内保序，
/// 不让一个慢站堵死整队）。与既有播放预载的取舍：
/// 预载取链仍是可取消的 background（切集让路），
/// 详情预取不丢弃、只在仓储/爬虫层降为不抢 resolve
/// 的后台优先级（见 SpiderCallPriority.backgroundKeep）。
class DetailPrefetchQueue {
  DetailPrefetchQueue({
    required this.fetch,
    required this.serialSource,
    this.concurrency = 2,
  });

  final Future<DramaDetail> Function(Drama drama) fetch;
  final bool Function(String source) serialSource;
  final int concurrency;

  final _queued = <_PrefetchTask>[];
  final _tasks = <String, _PrefetchTask>{};
  final _serialBusy = <String>{};
  var _running = 0;

  int get pendingCount => _queued.length;
  int get runningCount => _running;
  List<String> get queuedDramaIds => [
    for (final task in _queued) task.drama.id,
  ];

  Future<DramaDetail> enqueue(Drama drama, {bool front = false}) {
    final key = DetailCacheStore.keyOf(drama);
    final existing = _tasks[key];
    if (existing != null) {
      if (front && _queued.remove(existing)) {
        _queued.insert(0, existing);
      }
      return existing.completer.future;
    }
    final task = _PrefetchTask(drama);
    _tasks[key] = task;
    if (front) {
      _queued.insert(0, task);
    } else {
      _queued.add(task);
    }
    _pump();
    return task.completer.future;
  }

  void _pump() {
    while (_running < concurrency) {
      final index = _queued.indexWhere(
        (task) =>
            !serialSource(task.drama.source) ||
            !_serialBusy.contains(task.drama.source),
      );
      if (index < 0) return;
      final task = _queued.removeAt(index);
      _running++;
      if (serialSource(task.drama.source)) {
        _serialBusy.add(task.drama.source);
      }
      unawaited(() async {
        try {
          final detail = await fetch(task.drama);
          if (!task.completer.isCompleted) task.completer.complete(detail);
        } catch (error, stackTrace) {
          if (!task.completer.isCompleted) {
            task.completer.completeError(error, stackTrace);
          }
        } finally {
          _running--;
          _serialBusy.remove(task.drama.source);
          _tasks.remove(DetailCacheStore.keyOf(task.drama));
          _pump();
        }
      }());
    }
  }
}

class _PrefetchTask {
  _PrefetchTask(this.drama);
  final Drama drama;
  final completer = Completer<DramaDetail>();
}
