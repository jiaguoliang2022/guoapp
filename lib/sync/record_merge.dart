import 'dart:math';

import '../app_language.dart';
import '../follow_state.dart';
import '../models.dart';

/// 记录合并引擎（310 路 B）：扫码推送 / 换机迁移 / WebDAV
/// 冲突不再整包覆盖，按剧合并管理员的历史与收藏。
///
/// 规则（纯函数，可测）：
/// - 历史同 drama.id 取 updatedAt 较新者整条（重看旧集
///   时间新就以旧集为准，不按集数取大）；
/// - 收藏取并集，FollowState 的 known/read 取大；
/// - 删除墓碑保留 90 天：墓碑比记录新则删记录，记录比
///   墓碑新（删后重看/重新收藏）则记录复活、墓碑清除；
/// - 配置地址本机为空才取对方，不同保留本机；
/// - 只合管理员一个库，其他用户/设置/听歌不进合并，
///   由调用方保留本机（整包覆盖仍是显式选项）。
///
/// 收藏本身没有时间戳，靠 favoriteAt（收藏时刻毫秒，
/// 310 起记录，旧记录为 0）与墓碑比新旧：旧版收藏
/// 遇墓碑按已删处理，删后重新收藏时刻更新则复活。

/// 历史上限与 LocalStore 保存上限同口径（每模块 300、
/// 总量 900）：合并结果不能超过备份校验上限。
const recordMergeMaxHistoryPerModule = 300;
const recordMergeMaxHistoryTotal = 900;

/// 墓碑保留期：90 天后自动清，太久没同步的设备再合并
/// 可能把已删记录带回来，这是保留期换体积的取舍。
const recordTombstoneRetention = Duration(days: 90);

/// 墓碑表上限（防无限膨胀）：超限只留最新的。
const recordTombstoneMaxEntries = 5000;

/// 导入方式：合并（默认）或整包覆盖（显式选择）。
enum RecordImportMode { merge, overwrite }

enum TombstoneKind { history, favorite }

/// 一条删除墓碑：哪部剧、删的是历史还是收藏、何时删。
class RecordTombstone {
  const RecordTombstone({
    required this.kind,
    required this.dramaId,
    required this.deletedAt,
  });

  final TombstoneKind kind;
  final String dramaId;
  final DateTime deletedAt;

  String get key => '${kind.name}:$dramaId';

  Map<String, dynamic> toJson() => {
    'kind': kind.name,
    'id': dramaId,
    'deletedAt': deletedAt.millisecondsSinceEpoch,
  };

  factory RecordTombstone.fromJson(Map<String, dynamic> json) {
    final kind = switch (json['kind']) {
      'history' => TombstoneKind.history,
      'favorite' => TombstoneKind.favorite,
      _ => null,
    };
    final id = json['id'];
    final deletedAt = json['deletedAt'];
    if (kind == null ||
        id is! String ||
        id.isEmpty ||
        id.length > 512 ||
        deletedAt is! int ||
        deletedAt <= 0) {
      throw FormatException(tr('删除记录无效'));
    }
    return RecordTombstone(
      kind: kind,
      dramaId: id,
      deletedAt: DateTime.fromMillisecondsSinceEpoch(deletedAt),
    );
  }
}

/// 管理员一个库的记录集合（合并的输入/输出）。
class AdminRecords {
  const AdminRecords({
    this.history = const [],
    this.favorites = const [],
    this.followStates = const {},
    this.favoriteAt = const {},
    this.tombstones = const [],
    this.vodConfigAddress = '',
  });

  final List<WatchEntry> history;
  final List<Drama> favorites;
  final Map<String, FollowState> followStates;

  /// 收藏时刻（毫秒）：drama.id -> 时刻，旧记录缺失为 0。
  final Map<String, int> favoriteAt;
  final List<RecordTombstone> tombstones;
  final String vodConfigAddress;
}

/// 一次合并导入的结果摘要（界面提示/WebDAV 状态用）。
class RecordMergeSummary {
  const RecordMergeSummary({
    required this.history,
    required this.favorites,
    required this.tombstones,
    required this.vodConfigAddress,
    required this.configFromRemote,
  });

  final int history;
  final int favorites;
  final int tombstones;
  final String vodConfigAddress;

  /// 本机原为空、配置地址取自对方。
  final bool configFromRemote;
}

/// 配置地址合并：本机为空取对方，不同保留本机，
/// 对方为空不清空本机。
String mergeConfigAddress(String local, String remote) =>
    local.trim().isNotEmpty ? local.trim() : remote.trim();

/// 墓碑表清理：去重取最新、丢 90 天前的、封顶。
/// [now] 注入便于测试。
List<RecordTombstone> pruneTombstones(
  Iterable<RecordTombstone> tombstones, {
  required DateTime now,
}) {
  final cutoff = now.subtract(recordTombstoneRetention);
  final byKey = <String, RecordTombstone>{};
  for (final tombstone in tombstones) {
    if (tombstone.deletedAt.isBefore(cutoff)) continue;
    final previous = byKey[tombstone.key];
    if (previous == null || tombstone.deletedAt.isAfter(previous.deletedAt)) {
      byKey[tombstone.key] = tombstone;
    }
  }
  final list = byKey.values.toList()
    ..sort((a, b) {
      final byTime = b.deletedAt.compareTo(a.deletedAt);
      return byTime != 0 ? byTime : a.key.compareTo(b.key);
    });
  return list.length > recordTombstoneMaxEntries
      ? list.sublist(0, recordTombstoneMaxEntries)
      : list;
}

FollowState _mergeFollowState(FollowState a, FollowState b) {
  final known = max(a.knownEpisodes, b.knownEpisodes);
  final reads = [a.readEpisodes, b.readEpisodes].whereType<int>();
  final read = reads.isEmpty ? null : reads.reduce(max);
  final seasons = <String, SeriesSeasonNotice>{};
  for (final notice in [...a.seriesSeasons.values, ...b.seriesSeasons.values]) {
    final previous = seasons[notice.id];
    seasons[notice.id] = previous == null
        ? notice
        : SeriesSeasonNotice(
            id: notice.id,
            title: notice.title,
            season: max(previous.season, notice.season),
            unit: notice.unit,
            // 任一端已读即已读，不把读过的提醒再弹出来。
            read: previous.read || notice.read,
          );
  }
  final catalog = normalizeSeriesCatalog([
    ...a.seriesCatalog,
    ...b.seriesCatalog,
  ]);
  return FollowState(
    knownEpisodes: known,
    readEpisodes: read == null ? null : min(read, known),
    seriesSeasons: seasons,
    seriesCatalog: catalog.length >= 2 ? catalog : const [],
    seasonsSeeded: a.seasonsSeeded || b.seasonsSeeded,
    seasonsCataloged:
        a.seasonsCataloged || b.seasonsCataloged || catalog.length >= 2,
  );
}

/// 按剧合并两份管理员记录。幂等：merge(merge(a,b),b)
/// 与 merge(a,b) 相同；交换 local/remote 结果记录集合
/// 相同（收藏顺序以 local 为准，配置地址以 local 为准）。
AdminRecords mergeAdminRecords({
  required AdminRecords local,
  required AdminRecords remote,
  required DateTime now,
}) {
  final tombstones = {
    for (final tombstone in pruneTombstones([
      ...local.tombstones,
      ...remote.tombstones,
    ], now: now))
      tombstone.key: tombstone,
  };

  // 历史：同剧取 updatedAt 新者整条；墓碑更新则删，
  // 记录更新（删后重看）则复活并清墓碑。
  final historyById = <String, WatchEntry>{};
  for (final entry in [...remote.history, ...local.history]) {
    final previous = historyById[entry.drama.id];
    // remote 先入、local 后入：同时间戳本机整条优先。
    if (previous == null || !entry.updatedAt.isBefore(previous.updatedAt)) {
      historyById[entry.drama.id] = entry;
    }
  }
  final history = <WatchEntry>[];
  for (final entry in historyById.values) {
    final tombstone =
        tombstones['${TombstoneKind.history.name}:${entry.drama.id}'];
    if (tombstone != null && !entry.updatedAt.isAfter(tombstone.deletedAt)) {
      continue;
    }
    if (tombstone != null) tombstones.remove(tombstone.key);
    history.add(entry);
  }
  history.sort((a, b) {
    final byTime = b.updatedAt.compareTo(a.updatedAt);
    return byTime != 0 ? byTime : a.drama.id.compareTo(b.drama.id);
  });
  // 上限与保存同口径：每模块 300、总量 900，先保最近的。
  final perModule = <String, int>{};
  final keptHistory = <WatchEntry>[];
  for (final entry in history) {
    if (keptHistory.length >= recordMergeMaxHistoryTotal) break;
    final module = SourceSite.byId(entry.drama.source).groupId;
    final count = perModule[module] ?? 0;
    if (count >= recordMergeMaxHistoryPerModule) continue;
    perModule[module] = count + 1;
    keptHistory.add(entry);
  }

  // 收藏：并集。本机顺序在前，对方独有的按对方顺序
  // 追加（收藏列表展示是倒序，追加即视为较新收藏）。
  final favoriteAt = <String, int>{};
  for (final entry in [
    ...local.favoriteAt.entries,
    ...remote.favoriteAt.entries,
  ]) {
    favoriteAt[entry.key] = max(favoriteAt[entry.key] ?? 0, entry.value);
  }
  final favoritesById = <String, Drama>{};
  for (final drama in [...local.favorites, ...remote.favorites]) {
    final previous = favoritesById[drama.id];
    // 同剧资料取集数多的那份（更新更全），同集数保留先到
    // 的（本机优先），保证幂等。
    if (previous == null || drama.episodes > previous.episodes) {
      favoritesById[drama.id] = drama;
    }
  }
  final favorites = <Drama>[];
  final followStates = <String, FollowState>{};
  final keptFavoriteAt = <String, int>{};
  for (final drama in favoritesById.values) {
    // 收藏上限与保存/备份校验同口径：本机在前优先保留。
    if (favorites.length >= 20000) break;
    final tombstone = tombstones['${TombstoneKind.favorite.name}:${drama.id}'];
    final at = favoriteAt[drama.id] ?? 0;
    if (tombstone != null && at <= tombstone.deletedAt.millisecondsSinceEpoch) {
      continue;
    }
    if (tombstone != null) tombstones.remove(tombstone.key);
    favorites.add(drama);
    if (at > 0) keptFavoriteAt[drama.id] = at;
    final localState = local.followStates[drama.id];
    final remoteState = remote.followStates[drama.id];
    followStates[drama.id] = switch ((localState, remoteState)) {
      (final a?, final b?) => _mergeFollowState(a, b),
      (final a?, null) => a,
      (null, final b?) => b,
      _ => FollowState.initial(drama),
    };
  }

  return AdminRecords(
    history: keptHistory,
    favorites: favorites,
    followStates: followStates,
    favoriteAt: keptFavoriteAt,
    tombstones: pruneTombstones(tombstones.values, now: now),
    vodConfigAddress: mergeConfigAddress(
      local.vodConfigAddress,
      remote.vodConfigAddress,
    ),
  );
}
