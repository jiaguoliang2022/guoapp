import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_language.dart';
import 'app_permissions.dart';
import 'catalog_sort.dart' show normalizedSearchText;
import 'detail_cache.dart';
import 'diary_service.dart';
import 'download_preferences.dart';
import 'drama_skip_range.dart';
import 'follow_state.dart';
import 'legacy_secret_cleanup.dart';
import 'local_files.dart';
import 'local_profiles.dart';
import 'local_snapshot.dart';
import 'mini_edge_snap.dart';
import 'models.dart';
import 'playback_preferences.dart';
import 'stats/watch_log.dart';
import 'sync/record_merge.dart';
import 'theme_color.dart';

const _usersFile = LocalFiles.marker;
const _maxRecentSearches = 100;

/// 历史上限：每模块 300 条（切模块不互相挤掉），总量 900 条防爆。
/// 与合并引擎共用同一份常量，合并结果不超备份校验上限。
const _maxHistoryPerModule = recordMergeMaxHistoryPerModule;
const _maxHistoryTotal = recordMergeMaxHistoryTotal;
const _maxSearchRunes = 80;

String _recentSearchKey(String query) {
  final normalized = normalizedSearchText(query);
  return normalized.isNotEmpty ? normalized : query.trim();
}

const _settingsFile = 'settings.json';
const _displayModes = {'auto', 'television', 'phone', 'pad', 'window'};
const _themeModes = {'light', 'dark', 'system'};
const _languages = {'system', 'zh', 'en'};
Map<String, String> get coverBlurLaunchModes => {
  'off': tr('关闭'),
  'adult': tr('仅限制级'),
  'all': tr('全部'),
};
Map<String, String> get incognitoBrowseModes => {
  'off': tr('关闭'),
  'adult': tr('仅限制级'),
  'all': tr('全部'),
};
const _movedFlags = {
  'followSystemColor': 'followSystemColor',
  'checkUpdates': 'checkUpdates',
  'autoExport': 'exportAfterDownload',
  'deleteAfterAutoExport': 'deleteAfterAutoExport',
  'deleteAfterManualExport': 'deleteAfterManualExport',
  'televisionKeyboard': 'televisionKeyboard',
};
const _movedTexts = {'themeColor', 'ignoredUpdate'};
const _backupFlagDefaults = {
  'followSystemColor': true,
  'televisionKeyboard': true,
  'historyTab': true,
  'exploreBanner': true,
  'translateContent': false,
  'blurCoversButton': true,
  'blurAllCovers': true,
  'checkUpdates': true,
  'exportAfterDownload': false,
  'deleteAfterAutoExport': false,
  'deleteAfterManualExport': false,
  'crashReports': true,
  'followNotifications': true,
  'hongguoAutoUpdate': true,
  'spiderIsolatedProcess': false,
  'v3Ui': true,
};
String get _blocked => tr('本地用户配置损坏，已锁定访问。原始记录已保留，请重新读取或从备份恢复。');
String get _unreadable =>
    tr('读写本地记录时系统报错，已锁定访问，原有记录已保留。请稍后重新读取；反复出现时请查看日记里的报错内容。');

String _userFile(String id, String name) => 'users/$id/$name.json';

List<Object?> _list(Object? value) => value is List ? value : const [];
Map<String, Object?> _map(Object? value) =>
    value is Map ? Map<String, Object?>.from(value) : {};
Iterable<Map<String, dynamic>> _rows(Object? value) =>
    _list(value).whereType<Map>().map(Map<String, dynamic>.from);

bool _sameDrama(Drama a, Drama b) =>
    identical(a, b) ||
    a.id == b.id &&
        a.source == b.source &&
        a.sourceId == b.sourceId &&
        a.title == b.title &&
        a.description == b.description &&
        a.cover == b.cover &&
        a.episodes == b.episodes &&
        a.category == b.category &&
        a.vipStatus == b.vipStatus &&
        a.heat == b.heat &&
        a.views == b.views &&
        a.onlineDate == b.onlineDate &&
        a.score == b.score &&
        a.releaseStatus == b.releaseStatus &&
        a.badge == b.badge &&
        listEquals(a.tags, b.tags);

bool _sameSeriesSeasonNotice(SeriesSeasonNotice a, SeriesSeasonNotice b) =>
    identical(a, b) ||
    a.id == b.id &&
        a.title == b.title &&
        a.season == b.season &&
        a.unit == b.unit &&
        a.read == b.read;

bool _sameSeriesSeasons(
  Map<String, SeriesSeasonNotice> a,
  Map<String, SeriesSeasonNotice> b,
) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    final other = b[entry.key];
    if (other == null || !_sameSeriesSeasonNotice(entry.value, other)) {
      return false;
    }
  }
  return true;
}

bool _sameFollowState(FollowState a, FollowState b) =>
    identical(a, b) ||
    a.knownEpisodes == b.knownEpisodes &&
        a.readEpisodes == b.readEpisodes &&
        a.seasonsSeeded == b.seasonsSeeded &&
        a.seasonsCataloged == b.seasonsCataloged &&
        _sameSeriesSeasons(a.seriesSeasons, b.seriesSeasons) &&
        sameSeriesCatalog(a.seriesCatalog, b.seriesCatalog);

class _SignalNotifier extends ChangeNotifier {
  void emit() => notifyListeners();
}

class LocalStore extends ChangeNotifier {
  LocalStore._(this.preferences, this.files, this._pinHasher);

  static Future<LocalStore> open(
    SharedPreferences preferences,
    LocalFiles files, {
    Future<String> Function(String, String)? pinHasher,
  }) async {
    final store = LocalStore._(preferences, files, pinHasher ?? hashProfilePin);
    await store._initialize();
    return store;
  }

  final SharedPreferences preferences;
  final LocalFiles files;
  final Future<String> Function(String pin, String salt) _pinHasher;
  final _appConfig = _SignalNotifier();
  Object? _appConfigKey;
  final Map<String, WatchEntry> _history = {};
  Map<String, Drama> _favorites = {};
  Map<String, FollowState> _followStates = {};
  // 收藏时刻（毫秒）：合并时与取消收藏墓碑比新旧判复活。
  Map<String, int> _favoriteAt = {};
  // 删除墓碑（当前用户）：删历史/取消收藏写，保留 90 天，
  // 合并时防已删记录被其他设备带回来。
  Map<String, RecordTombstone> _tombstones = {};
  Map<String, FollowCheck> _followChecks = {};
  Map<String, Object?> _settings = {};
  Map<String, Object?> _userSettings = {};
  Future<void> _writes = Future<void>.value();
  List<LocalProfile> _profiles = [];
  String _current = 'default';
  bool? _forceLogin;
  bool _locked = false;
  bool _disposed = false;
  bool _erased = false;
  String? _configurationError;
  String? _incognitoSource;
  String? _lastNonAdultSource;
  int _epoch = 0;
  int _failures = 0;
  DateTime _retryAfter = DateTime(2000);
  List<WatchEntry>? _cachedHistory;
  List<Drama>? _cachedFavorites;
  PlaybackPreferences? _cachedPlayback;
  DownloadPreferences? _cachedDownload;
  LocalProfile? _cachedProfile;
  List<SourceSite>? _cachedSources;
  List<SourceSite>? _cachedSourceValues;

  Listenable get appConfig => _appConfig;

  var _libraryRevision = 0;
  int get libraryRevision => _libraryRevision;

  void _invalidateCaches() {
    _libraryRevision++;
    _cachedHistory = null;
    _cachedFavorites = null;
    _cachedPlayback = null;
    _cachedDownload = null;
    _cachedProfile = null;
    _cachedSources = null;
    _cachedSourceValues = null;
  }

  Object _appConfigSignature() => (
    locked,
    _epoch,
    acceptedTerms,
    language,
    displayMode,
    themeMode,
    followSystemColor,
    themeColor,
    pureBlack,
    // 根 MaterialApp 只听 appConfig 重建：界面风格不进签名时，
    // 设置里切换要等下次启动/其他配置变化才生效。
    v3Ui,
    translateContent,
    blurCoversButton,
    blurCoversLaunch,
    blurAllCovers,
    incognitoBrowse,
    canBrowse,
    historyTab,
    sideBarExpanded,
    pcLegacyLayout,
    source,
    Object.hashAll(SourceSite.values.map((site) => site.id)),
  );

  Future<void> _initialize() async {
    _loadRestoredModules();
    try {
      await _load();
    } on FileSystemException catch (error) {
      DiaryService.add('[存储] 读写本地记录失败，原有记录已保留：$error');
      _block(_unreadable);
    }
    _invalidateCaches();
    _appConfigKey = _appConfigSignature();
  }

  Future<void> _load() async {
    try {
      if (!await files.exists()) await _migrate();
    } on FileSystemException {
      rethrow;
    } catch (error) {
      DiaryService.add('[存储] 本地记录初始化失败，已锁定保护原有记录：$error');
      _block(_blocked);
      return;
    }
    final loaded = await Future.wait<Object?>([
      _readMap(_settingsFile),
      files.read(_usersFile),
    ]);
    _settings = loaded[0] as Map<String, Object?>;
    final users = loaded[1];
    SourceSite.arrange(sourceOrder);
    try {
      if (users is! Map) throw FormatException(tr('用户配置无效'));
      _profiles = _readProfiles(users['profiles']);
      _current = users['active'] is String
          ? users['active'] as String
          : 'default';
      _forceLogin = users['forceLogin'] is bool
          ? users['forceLogin'] as bool
          : null;
    } on FileSystemException {
      rethrow;
    } catch (error) {
      DiaryService.add('[存储] 用户配置无法解析，已锁定保护原有记录：$error');
      _block(_blocked);
      return;
    }
    if (!_profiles.any((profile) => profile.id == _current)) {
      _current = _profiles.firstWhere((profile) => profile.admin).id;
    }
    _configurationError = null;
    _locked =
        (forceLogin && profile.protected) ||
        (_forceLogin == true && _profiles.length > 1);
    // 旧版红果账号的登录凭据文件启动时清掉（含备份副本），
    // 删不掉也不挡启动；settings 里的旧开关值不再读取，安全忽略。
    for (final profile in _profiles) {
      await files
          .removeFile('users/${profile.id}/hongguoSync.json')
          .catchError(
            (Object error) => DiaryService.addThrottled(
              'hongguo-credential-cleanup',
              '[存储] 旧红果登录凭据清理失败：$error',
            ),
          );
      // 同步已删除：旧同步墓碑文件启动时清掉，删不掉也不挡启动。
      await files
          .removeFile('users/${profile.id}/syncMeta.json')
          .catchError((Object _) {});
    }
    // 同步/借力已删除：旧 token 是凭据，不能只从内存摘掉等
    // 下次保存——启动时立即落盘清掉，并 scrub 写新版时改名
    // 出的 .bak 备份副本（旧版含 token）。落盘失败不挡启动，
    // 下次启动再清；WebDAV 配置在偏好里一并清。
    final hadLegacyTokens = _settings.keys.any(
      (key) => key.startsWith('pythonEngine') || key == 'pythonBorrowToken',
    );
    // 纯黑深色随原版界面删除、现行 v3 界面不生效：旧键
    // 一并清掉落盘，不留搜不到也关不掉的幽灵设置。
    // 已不在 _backupFlagDefaults 内：导出不再带、旧备份
    // 导入时 _installBackup 按表安装也不会把它写回来。
    final hadPureBlack = _settings.containsKey('pureBlack');
    _settings.removeWhere(
      (key, _) =>
          key.startsWith('pythonEngine') ||
          key == 'pythonBorrowToken' ||
          key == 'pureBlack',
    );
    if (hadLegacyTokens || hadPureBlack) {
      await _write(_settingsFile, _settings).catchError((Object error) {
        DiaryService.addThrottled(
          'legacy-token-cleanup',
          '[存储] 旧设置清理落盘失败，下次启动再清：$error',
        );
      });
    }
    await files
        .scrubBackup(_settingsFile, const ['pythonEngine', 'pythonBorrowToken'])
        .catchError((Object _) {});
    // 不 await：凭据库清理是启动维护，不能拖住记录加载（见
    // legacy_secret_cleanup.dart 的 once-per-process 说明）。
    unawaited(cleanupLegacySecretVault());
    await preferences.remove('webdav.config');
    await preferences.remove('webdav.lastSyncAt');
    await _loadUser();
  }

  Future<void> _migrate() async {
    final snapshot = LocalSnapshot(preferences);
    String? text(String key) => snapshot.getString(key);
    T decoded<T>(String? raw, T fallback) {
      try {
        final value = raw == null ? null : jsonDecode(raw);
        return value is T ? value : fallback;
      } catch (error) {
        DiaryService.addThrottled(
          'migrate-decode',
          '[存储] 旧记录某项内容无法解析，迁移时按空值处理：$error',
        );
        return fallback;
      }
    }

    String key(String name, String id) =>
        id == 'default' ? name : 'profile.$id.$name';
    final rawProfiles = text('profiles');
    if (rawProfiles == null &&
        (text('activeProfile') != null ||
            snapshot.values.keys.any((key) => key.startsWith('profile.')))) {
      throw FormatException(tr('已有用户配置缺失'));
    }
    final profiles = rawProfiles == null
        ? [LocalProfile(id: 'default', name: tr('管理员'), admin: true)]
        : _readProfiles(jsonDecode(rawProfiles));
    final contents = <String, Object?>{
      _settingsFile: {
        'displayMode': ?text('displayMode'),
        'themeMode': ?text('themeMode'),
        'sourceSwitches': decoded<Map>(text('sourceSwitches'), {}),
        'exportAfterDownload': ?snapshot.getBool('autoExport'),
        for (final entry in _movedFlags.entries)
          if (preferences.get(entry.key) case final bool value)
            entry.value: value,
        for (final name in _movedTexts)
          if (preferences.get(name) case final String value) name: value,
      },
      _usersFile: {
        'profiles': [for (final profile in profiles) profile.toJson()],
        'active': text('activeProfile') ?? 'default',
        'forceLogin': ?snapshot.getBool('forceLogin'),
      },
    };
    for (final profile in profiles) {
      final id = profile.id;
      final checks = preferences.get('followChecks.$id');
      contents.addAll({
        _userFile(id, 'history'): readJsonList(text(key('history', id))),
        _userFile(id, 'favorites'): {
          'favorites': readJsonList(text(key('favorites', id))),
          'followStates': decoded<Map>(text(key('followStates', id)), {}),
        },
        _userFile(id, 'followChecks'): decoded<Map>(
          checks is String ? checks : null,
          {},
        ),
        _userFile(id, 'settings'): {
          'source': ?text(key('source', id)),
          'playback': decoded<Map>(text(key('playback', id)), {}),
          'downloadPreferences': decoded<Map>(
            text(key('downloadPreferences', id)),
            {},
          ),
          'recentSearches': decoded<List>(text(key('recentSearches', id)), []),
        },
      });
    }
    await files.replaceAll(contents);
    await _removeLegacy();
  }

  Future<void> _removeLegacy() async {
    for (final key in preferences.getKeys().toList()) {
      if (LocalSnapshot.legacy(key) ||
          _movedFlags.containsKey(key) ||
          _movedTexts.contains(key)) {
        await preferences.remove(key);
      }
    }
  }

  Future<Object?> _readFile(String name) async {
    try {
      return await files.read(name);
    } on FormatException {
      DiaryService.add('[存储] $name 内容无法解析，已改名保留，按空记录继续');
      await files
          .quarantine(name)
          .catchError(
            (Object error) => DiaryService.addThrottled(
              'quarantine',
              '[存储] $name 改名保留失败，下次写入可能覆盖损坏原件：$error',
            ),
          );
      return null;
    }
  }

  Future<Map<String, Object?>> _readMap(String name) async =>
      _map(await _readFile(name));

  Future<
    ({
      List<Object?> favorites,
      Map<String, Object?> states,
      Map<String, Object?> favoriteAt,
    })
  >
  _readFavorites(String id) async {
    final data = await _readFile(_userFile(id, 'favorites'));
    if (data is Map) {
      return (
        favorites: _list(data['favorites']),
        states: _map(data['followStates']),
        favoriteAt: _map(data['favoriteAt']),
      );
    }
    return (
      favorites: _list(data),
      states: await _readMap(_userFile(id, 'followStates')),
      favoriteAt: const <String, Object?>{},
    );
  }

  static RecordTombstone? _tryTombstone(Map<String, dynamic> row) {
    try {
      return RecordTombstone.fromJson(row);
    } catch (_) {
      return null;
    }
  }

  Future<void> _loadUser() async {
    _history.clear();
    _favorites.clear();
    _followStates.clear();
    _favoriteAt = {};
    _tombstones = {};
    _followChecks = {};
    _userSettings = {};
    _incognitoSource = null;
    _lastNonAdultSource = null;
    _invalidateCaches();
    if (_configurationError != null) return;
    final id = _current;
    final loaded = await Future.wait<Object?>([
      _readMap(_userFile(id, 'settings')),
      _readFile(_userFile(id, 'history')),
      _readFavorites(id),
      _readFile(_userFile(id, 'followChecks')),
      _readFile(_userFile(id, 'tombstones')),
    ]);
    final userSettings = loaded[0] as Map<String, Object?>;
    final rawHistory = loaded[1];
    final collection =
        loaded[2]
            as ({
              List<Object?> favorites,
              Map<String, Object?> states,
              Map<String, Object?> favoriteAt,
            });
    final rawChecks = loaded[3];
    final rawTombstones = loaded[4];
    _userSettings = userSettings..remove('syncCode');
    final savedSource = _userSettings['source'];
    if (savedSource is String &&
        allowsSource(savedSource) &&
        !SourceSite.isAdult(savedSource)) {
      _lastNonAdultSource = savedSource;
    }
    // 损坏行跳过不挡启动，但不能无声丢记录：汇总计数后落一条日志。
    var droppedHistory = 0;
    var droppedFavorites = 0;
    var resetFollowStates = 0;
    var droppedChecks = 0;
    for (final row in _rows(rawHistory)) {
      try {
        final entry = WatchEntry.fromJson(row);
        _history[entry.drama.id] = entry;
      } catch (_) {
        droppedHistory++;
      }
    }
    for (final row in _rows(collection.favorites)) {
      try {
        final drama = Drama.fromJson(row);
        _favorites[drama.id] = drama;
      } catch (_) {
        droppedFavorites++;
      }
    }
    for (final drama in _favorites.values) {
      try {
        _followStates[drama.id] = FollowState.fromJson(
          Map<String, dynamic>.from(collection.states[drama.id] as Map),
        );
      } catch (_) {
        // 无状态记录的新收藏走这里是常态，不计数；有记录却解析失败
        // 才算状态被重置。
        if (collection.states.containsKey(drama.id)) resetFollowStates++;
        _followStates[drama.id] = FollowState.initial(drama);
      }
    }
    _favoriteAt = {
      for (final entry in collection.favoriteAt.entries)
        if (_favorites.containsKey(entry.key) &&
            entry.value is int &&
            (entry.value as int) > 0)
          entry.key: entry.value as int,
    };
    // 墓碑损坏行跳过不挡启动；过期（90 天）的载入即清。
    _tombstones = {
      for (final tombstone in pruneTombstones([
        for (final row in _rows(rawTombstones)) ?_tryTombstone(row),
      ], now: DateTime.now()))
        tombstone.key: tombstone,
    };
    final checks = _map(rawChecks);
    for (final entry in checks.entries) {
      try {
        _followChecks[entry.key] = FollowCheck.fromJson(entry.value);
      } catch (_) {
        droppedChecks++;
      }
    }
    if (droppedHistory + droppedFavorites + resetFollowStates + droppedChecks >
        0) {
      DiaryService.add(
        '[存储] 本地记录有损坏行已跳过：历史 $droppedHistory 条、'
        '收藏 $droppedFavorites 条、追剧状态重置 $resetFollowStates 条、'
        '追剧检查 $droppedChecks 条（原件未改动，下次保存会以剩余记录为准）',
      );
    }
    _invalidateCaches();
  }

  static List<LocalProfile> _readProfiles(dynamic records) {
    final profiles = (records as List)
        .map(
          (row) => LocalProfile.fromJson(Map<String, dynamic>.from(row as Map)),
        )
        .toList();
    if (profiles.isEmpty ||
        profiles.length > 20 ||
        profiles.map((profile) => profile.id).toSet().length !=
            profiles.length ||
        profiles.where((profile) => profile.admin).length != 1) {
      throw FormatException(tr('用户配置无效'));
    }
    return profiles;
  }

  void _block(String message) {
    _configurationError = message;
    _locked = true;
    _profiles = [
      LocalProfile(id: 'default', name: tr('配置待恢复'), download: false),
    ];
    _current = 'default';
    _forceLogin = null;
    _history.clear();
    _favorites.clear();
    _followStates.clear();
    _favoriteAt = {};
    _tombstones = {};
    _followChecks = {};
    _userSettings = {};
    _incognitoSource = null;
    _lastNonAdultSource = null;
    _epoch++;
    _invalidateCaches();
  }

  void _notify({bool clearLibrary = true}) {
    // 311: 设置类变更不清历史/收藏缓存，只清站源缓存，
    // 避免每次拨开关全页重算。
    if (clearLibrary) {
      _invalidateCaches();
    } else {
      _cachedSources = null;
      _cachedSourceValues = null;
    }
    if (_disposed) return;
    final nextConfig = _appConfigSignature();
    final configChanged = nextConfig != _appConfigKey;
    _appConfigKey = nextConfig;
    notifyListeners();
    if (configChanged) _appConfig.emit();
  }

  void sourcesChanged() {
    final savedSource = _userSettings['source'];
    if (_lastNonAdultSource == null &&
        savedSource is String &&
        allowsSource(savedSource) &&
        !SourceSite.isAdult(savedSource)) {
      _lastNonAdultSource = savedSource;
    }
    _notify();
  }

  ({Map<String, int> follows, Map<String, int> history})
  missingSourceRecords() {
    Map<String, int> count(Iterable<String> sources) {
      final counts = <String, int>{};
      for (final source in sources) {
        if (!SourceSite.isAvailable(source) && _visibleSource(source)) {
          counts[source] = (counts[source] ?? 0) + 1;
        }
      }
      return counts;
    }

    if (locked) return (follows: const {}, history: const {});
    return (
      follows: count(_favorites.values.map((drama) => drama.source)),
      history: count(_history.values.map((entry) => entry.drama.source)),
    );
  }

  Future<void> _write(String name, Object? value, {bool flush = true}) async {
    try {
      await (flush
          ? files.write(name, value)
          : files.writeUnflushed(name, value));
    } catch (error) {
      // 落盘失败必须留日志（含文件名与原始错误），否则记录
      // 静默丢失无从排查；对用户仍只报可行动的提示。
      DiaryService.add('[存储] 保存 $name 失败：$error');
      throw StateError(tr('未能保存，原有记录已保留；请检查存储空间和权限后重试'));
    }
  }

  void _ensureSourceCacheCurrent() {
    final current = SourceSite.values;
    if (!identical(_cachedSourceValues, current)) {
      _cachedSourceValues = current;
      _cachedSources = null;
      _cachedHistory = null;
      _cachedFavorites = null;
      _libraryRevision++;
    }
  }

  String? get configurationError => _configurationError;
  List<LocalProfile> get profiles => List.unmodifiable(_profiles);
  LocalProfile get profile => _cachedProfile ??= _profiles.firstWhere(
    (profile) => profile.id == _current,
  );
  bool get locked => _locked || _configurationError != null;
  int get profileEpoch => _epoch;
  bool get forceLogin {
    if (_configurationError != null) return true;
    final admin = _profiles.firstWhere((profile) => profile.admin);
    return _forceLogin ?? admin.protected;
  }

  bool get canDownload => !locked && (profile.admin || profile.download);
  bool get canBrowse => !locked && (profile.admin || profile.browse);
  bool get canManageOtherFollows =>
      !locked && profile.admin && _profiles.any((profile) => !profile.admin);
  bool get adminProtected =>
      _profiles.firstWhere((profile) => profile.admin).protected;

  Future<void> verifyAdmin(String pin) => _queue(
    () => _checkPin(_profiles.firstWhere((profile) => profile.admin), pin),
  );

  Future<List<String>> eraseAll(Future<List<String>> Function() wipe) async {
    var leftover = const <String>[];
    await _queue(() async {
      _requireAdmin();
      leftover = await wipe();
      _erased = true;
      await preferences.clear();
    });
    return leftover;
  }

  bool allowsSource(String source) =>
      !locked &&
      SourceSite.isAvailable(source) &&
      profile.allows(source) &&
      sourceEnabled(source);

  /// 是否已载入配置（影视接口/在线仓库/本地资源）：
  /// 未载入时正常启动只显示红果一个模块，其余站源
  /// 载入配置后才显示，清除接口后回到只剩红果。
  bool get configLoaded =>
      vodConfigAddress.isNotEmpty ||
      preferences.getBool('configLoaded') == true ||
      preferences.getBool('moduleIndexLoaded') == true;

  Future<void> setConfigLoaded(bool loaded) async {
    if (loaded) {
      await preferences.setBool('configLoaded', true);
    } else {
      await preferences.remove('configLoaded');
    }
    _cachedSources = null;
    _notify();
  }

  /// 变身：连点版本号 7 次切换，模块其他功能
  /// （运行时/仓库与接口/热加载）变身后才出现；
  /// 再连点 7 次变回来，可重复切换。变回来只隐藏，
  /// 已载入配置保留，再变身后恢复显示。
  bool get transformed => preferences.getBool('transformed') == true;

  Future<bool> toggleTransformed() async {
    final next = !transformed;
    if (!next && !sourceEnabled(hongguoSourceId)) {
      // 变身时关掉红果再变回来，未变身只剩红果一个站源：
      // 不强制启用就会无站源可用的死路（开关也关着开不了）。
      // 先落盘启用再切标记，落盘失败保持变身状态可重试。
      await _queue(() async {
        final switches = {
          ..._map(_settings['sourceSwitches']),
          hongguoSourceId: true,
        };
        await _saveSettings({..._settings, 'sourceSwitches': switches});
      });
    }
    await preferences.setBool('transformed', next);
    _notify();
    return next;
  }

  bool _visibleSource(String id) =>
      id == hongguoSourceId || (transformed && configLoaded);

  /// 门控后的站源列表：未变身（或未载入配置）只露红果，
  /// 设置/用户管理等列站源名的地方统一用它，不泄漏隐藏站源。
  /// [includeUnavailable] 供代理类设置保留已停用站源的既有配置入口。
  List<SourceSite> gatedSources({bool includeUnavailable = false}) => [
    for (final site
        in includeUnavailable ? SourceSite.allValues : SourceSite.values)
      if (_visibleSource(site.id)) site,
  ];

  List<SourceSite> get sources {
    _ensureSourceCacheCurrent();
    return _cachedSources ??= List.unmodifiable(
      SourceSite.values.where(
        (site) => allowsSource(site.id) && _visibleSource(site.id),
      ),
    );
  }

  List<SourceSite> get permittedSources => [
    for (final site in SourceSite.values)
      if (!locked && profile.allows(site.id) && _visibleSource(site.id)) site,
  ];

  bool sourceEnabled(String source) => switch (_settings['sourceSwitches']) {
    final Map switches when switches[source] is bool =>
      switches[source] as bool,
    _ => true,
  };

  Future<void> setSourceEnabled(String source, bool enabled) {
    if (source == hongguoSourceId && !enabled && !transformed) {
      return Future.error(StateError(tr('内置红果不能关闭')));
    }
    // 只校验 id 形态，不要求站源当前可用：清除配置后已装模块
    // 的站源可能不在可用列表里，仍要能禁用（开关先记下，
    // 重新载入配置后按开关显隐）。
    if (!validSourceId(source)) {
      return Future.error(StateError(tr('站源无效')));
    }
    final epoch = _epoch;
    return _queue(() async {
      _requireAdmin();
      if (epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final switches = {..._map(_settings['sourceSwitches']), source: enabled};
      await _saveSettings({..._settings, 'sourceSwitches': switches});
    });
  }

  List<String> get sourceOrder =>
      _list(_settings['sourceOrder']).whereType<String>().toList();

  Future<void> setSourceOrder(List<String> order) {
    if (order.any((id) => !validSourceId(id))) {
      return Future.error(StateError(tr('站源无效')));
    }
    final epoch = _epoch;
    return _queue(() async {
      _requireAdmin();
      if (epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      // 上限须盖住整份配置的站点数（主流接口 100+ 站），
      // 截断会让尾部站点脱离配置顺序。
      final merged = {...order, ...sourceOrder}.take(1000).toList();
      await _saveSettings({..._settings, 'sourceOrder': merged});
    });
  }

  /// 恢复/同步/换机后待补装的模块清单。持久化在偏好里：
  /// 当场取消、安装失败、仓库里没有的模块都保留，重启后
  /// 还能在备份设置里补装，不因进程结束丢失。
  static const _restoredModulesKey = 'restoredModules.pending.v1';
  // 313：补装弹窗点过取消的模块记住，同步/启动不再反复提示；
  // 清单保留，数据中心手动补装仍可装（force）。
  static const _declinedModulesKey = 'restoredModules.declined.v1';
  List<String> _restoredModules = const [];
  Set<String> _declinedModules = const {};
  bool _restoredModulesLoaded = false;

  bool get hasRestoredModules => _restoredModules.isNotEmpty;

  /// 待补装清单（只读副本，不消费）。
  List<String> get restoredModules => List.unmodifiable(_restoredModules);

  void _loadRestoredModules() {
    if (_restoredModulesLoaded) return;
    _restoredModulesLoaded = true;
    final saved = preferences.getStringList(_restoredModulesKey) ?? const [];
    _restoredModules = [
      for (final id in saved.toSet())
        if (validSourceId(id)) id,
    ].take(1000).toList();
    _declinedModules = {
      for (final id
          in preferences.getStringList(_declinedModulesKey) ?? const <String>[])
        if (validSourceId(id)) id,
    };
  }

  bool isModuleInstallDeclined(String id) {
    _loadRestoredModules();
    return _declinedModules.contains(id);
  }

  /// 记住补装取消并等落盘完成（315：原 unawaited，取消后
  /// 立刻杀进程可能没写上、重启重弹）。
  Future<void> declineModuleInstall(Iterable<String> modules) async {
    _loadRestoredModules();
    _declinedModules = {
      ..._declinedModules,
      for (final id in modules)
        if (validSourceId(id)) id,
    };
    try {
      await preferences.setStringList(
        _declinedModulesKey,
        _declinedModules.toList(),
      );
    } catch (_) {}
  }

  Future<void> _persistRestoredModules() async {
    if (_restoredModules.isEmpty) {
      await preferences.remove(_restoredModulesKey);
    } else {
      await preferences.setStringList(_restoredModulesKey, _restoredModules);
    }
  }

  /// 更新待补装清单并持久化（补装取消/失败/未知模块保留时用）。
  void retainRestoredModules(Iterable<String> modules) {
    _restoredModules = [
      for (final id in modules.toSet())
        if (validSourceId(id)) id,
    ].take(1000).toList();
    unawaited(
      _persistRestoredModules().catchError(
        (Object error) => DiaryService.addThrottled(
          'restored-modules-persist',
          '[存储] 待补装模块清单持久化失败：$error',
        ),
      ),
    );
    _notify();
  }

  List<String> takeRestoredModules() {
    final modules = _restoredModules;
    retainRestoredModules(const []);
    return modules;
  }

  Map<String, FollowCheck> get followChecks => Map.of(_followChecks);

  Future<void> saveFollowChecks(
    Map<String, FollowCheck> checks, {
    required int epoch,
  }) => _queue(() async {
    if (locked || epoch != _epoch) return;
    final kept = {
      for (final entry in _followChecks.entries)
        if (_favorites[entry.key] case final drama?
            when isIncognito(drama.source))
          entry.key: entry.value,
      for (final entry in checks.entries)
        if (_favorites[entry.key] case final drama?
            when !isIncognito(drama.source))
          entry.key: entry.value,
    };
    await _write(_userFile(_current, 'followChecks'), {
      for (final entry in kept.entries) entry.key: entry.value.toJson(),
    });
    _followChecks = kept;
  });

  /// 全部模块观看记录（统计/推荐等全量用途）。
  List<WatchEntry> get historyAll {
    _ensureSourceCacheCurrent();
    final all =
        _history.values
            .where(
              (entry) =>
                  allowsSource(entry.drama.source) &&
                  _visibleSource(entry.drama.source),
            )
            .toList()
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return List.unmodifiable(all);
  }

  String _moduleOf(String sourceId) => SourceSite.byId(sourceId).groupId;

  /// 记录实际展示的模块：当前模块有记录就显示当前模块；
  /// 当前模块无记录时自动换到最近看过的可用模块（只换
  /// 记录展示，不改当前站源，首页目录不跳戏）。
  String get historyModule {
    final all = historyAll;
    if (all.isEmpty) return _moduleOf(source);
    final current = _moduleOf(source);
    if (all.any((entry) => _moduleOf(entry.drama.source) == current)) {
      return current;
    }
    return _moduleOf(all.first.drama.source);
  }

  /// 是否因当前模块无记录自动换了记录源。
  bool get historyAutoSwitched =>
      historyAll.isNotEmpty && historyModule != _moduleOf(source);

  /// 自动换源标注文案（历史页/首页继续观看/我的页最近观看共用），
  /// 未换源时为 null。
  String? get historyAutoSwitchNote => historyAutoSwitched
      ? tr('当前模块无记录，已自动换源：{0}', [
          SourceSite.byId(history.first.drama.source).groupName,
        ])
      : null;

  /// 观看记录按模块分开：启动哪个模块显示哪个模块的；
  /// 当前模块无记录自动换源到最近看过的模块。
  List<WatchEntry> get history {
    _ensureSourceCacheCurrent();
    if (_cachedHistory case final cached?) return cached;
    final module = historyModule;
    return _cachedHistory = List.unmodifiable(
      historyAll.where((entry) => _moduleOf(entry.drama.source) == module),
    );
  }

  /// 全部模块追剧（后台更新检查/统计/日历等全量用途）。
  List<Drama> get favoritesAll {
    _ensureSourceCacheCurrent();
    return List.unmodifiable(
      _favorites.values
          .where(
            (drama) =>
                allowsSource(drama.source) && _visibleSource(drama.source),
          )
          .toList()
          .reversed,
    );
  }

  /// 追剧实际展示的模块：与 [historyModule] 同口径——当前模块
  /// 有追剧就显示当前模块；没有时自动换到最近收藏的可用模块
  /// （只换展示，不改当前站源）。
  String get favoritesModule {
    final all = favoritesAll;
    if (all.isEmpty) return _moduleOf(source);
    final current = _moduleOf(source);
    if (all.any((drama) => _moduleOf(drama.source) == current)) {
      return current;
    }
    return _moduleOf(all.first.source);
  }

  /// 是否因当前模块无追剧自动换了展示模块。
  bool get favoritesAutoSwitched =>
      favoritesAll.isNotEmpty && favoritesModule != _moduleOf(source);

  /// 自动换源标注文案（追剧页用），未换源时为 null。
  String? get favoritesAutoSwitchNote => favoritesAutoSwitched
      ? tr('当前模块无追剧，已自动换源：{0}', [
          SourceSite.byId(favorites.first.source).groupName,
        ])
      : null;

  /// 追剧按模块分开：与观看记录同口径，追剧页/首页速递随之隔离。
  List<Drama> get favorites {
    _ensureSourceCacheCurrent();
    if (_cachedFavorites case final cached?) return cached;
    final module = favoritesModule;
    return _cachedFavorites = List.unmodifiable(
      favoritesAll.where((drama) => _moduleOf(drama.source) == module),
    );
  }

  WatchEntry? watched(String id) {
    final entry = _history[id];
    return entry != null &&
            allowsSource(entry.drama.source) &&
            _visibleSource(entry.drama.source)
        ? entry
        : null;
  }

  bool isFavorite(String id) =>
      _favorites[id] != null &&
      allowsSource(_favorites[id]!.source) &&
      _visibleSource(_favorites[id]!.source);
  FollowState? following(String id) =>
      isFavorite(id) ? _followStates[id] : null;

  bool _backupFlag(String key) => switch (_settings[key]) {
    final bool value => value,
    _ => _backupFlagDefaults[key]!,
  };

  String get displayMode {
    final value = _settings['displayMode'];
    return _displayModes.contains(value) ? value as String : 'auto';
  }

  String get themeMode {
    final value = _settings['themeMode'];
    return _themeModes.contains(value) ? value as String : 'system';
  }

  String get language {
    final value = _settings['language'];
    return _languages.contains(value) ? value as String : 'zh';
  }

  bool get followSystemColor => _backupFlag('followSystemColor');
  ThemeColor get themeColor =>
      ThemeColor.byName(_settings['themeColor']) ?? ThemeColor.orange;
  bool get sideBarExpanded => preferences.getBool('sideBarExpanded') ?? true;

  /// PC 旧形态保险开关（304 A 方案全套照 TV 后保留一版）：
  /// true 时 PC 回旧宽侧栏版式，默认新版 TV 同族版式。
  bool get pcLegacyLayout => preferences.getBool('pcLegacyLayout') ?? false;

  /// PC 侧栏完全隐藏（空间全给内容，Ctrl+B 或左缘悬停找回）。
  bool get sideBarHidden => preferences.getBool('sideBarHidden') ?? false;

  /// 上次选的播放线路（按剧记忆）。
  String? playLineOf(String dramaId) =>
      preferences.getString('playLine.$dramaId');

  Future<void> setPlayLine(String dramaId, String lineId) =>
      preferences.setString('playLine.$dramaId', lineId);

  /// 导入爬虫配置的地址历史（参考 FongMi：多条记录、点选填入、
  /// 可逐条删除），最新在前，最多保留 20 条。只记地址
  /// （http/https/file），粘贴的整段 JSON 不入历史，避免撑爆偏好。
  /// 旧版只记一条的 lastCatvodImport 自动迁移为第一条。
  List<String> get catvodImportHistory {
    final history = preferences.getStringList('catvodImportHistory');
    if (history != null) return history;
    final legacy = preferences.getString('lastCatvodImport')?.trim() ?? '';
    return _isCatvodImportAddress(legacy) ? [legacy] : const [];
  }

  static bool _isCatvodImportAddress(String value) =>
      value.length <= 2048 &&
      (value.startsWith('http://') ||
          value.startsWith('https://') ||
          value.startsWith('file://'));

  /// 记录一条配置地址：已有的移到最前，超上限丢最旧。
  Future<void> addCatvodImportHistory(String value) async {
    final address = value.trim();
    if (!_isCatvodImportAddress(address)) return;
    final history = [
      address,
      for (final item in catvodImportHistory)
        if (item != address) item,
    ].take(20).toList();
    await preferences.setStringList('catvodImportHistory', history);
    await preferences.remove('lastCatvodImport');
  }

  /// 当前影视配置接口地址（单接口模型：换接口旧站点消失）。
  /// 空 = 还没载入接口，或上次是粘贴 JSON 载入。
  String get vodConfigAddress =>
      preferences.getString('vodConfigAddress')?.trim() ?? '';

  /// 配置地址更新时刻（312完全同步新者胜；旧数据为0）。
  int get vodConfigUpdatedAt => preferences.getInt('vodConfigUpdatedAt') ?? 0;

  Future<void> setVodConfigAddress(String value, {int? updatedAt}) async {
    final address = value.trim();
    if (address == vodConfigAddress && updatedAt == null) return;
    if (address.isEmpty) {
      await preferences.remove('vodConfigAddress');
    } else {
      await preferences.setString('vodConfigAddress', address);
    }
    await preferences.setInt(
      'vodConfigUpdatedAt',
      updatedAt ?? DateTime.now().millisecondsSinceEpoch,
    );
  }

  Future<void> removeCatvodImportHistory(String value) async {
    final history = [
      for (final item in catvodImportHistory)
        if (item != value) item,
    ];
    await preferences.setStringList('catvodImportHistory', history);
    await preferences.remove('lastCatvodImport');
  }

  bool get playerWide => preferences.getBool('playerWide') ?? false;
  double get playerVolume => preferences.getDouble('playerVolume') ?? 100;
  ({double left, double top, double extent})? get miniWindow {
    final values = preferences
        .getString('miniWindow')
        ?.split(',')
        .map(double.tryParse)
        .toList();
    if (values == null || values.length != 3 || values.contains(null)) {
      return null;
    }
    return (left: values[0]!, top: values[1]!, extent: values[2]!);
  }

  bool get televisionKeyboard => _backupFlag('televisionKeyboard');
  bool get historyTab => _backupFlag('historyTab');
  bool get exploreBanner => _backupFlag('exploreBanner');

  /// 原版界面已删除，只留新版：存档/备份里的 v3Ui=false 忽略。
  bool get v3Ui => true;

  /// 纯黑深色已随原版界面删除：v3Ui 恒 true，现行界面
  /// （app.dart buildV3）从不读纯黑值，旧存档/备份里的
  /// pureBlack 是幽灵设置——启动迁移清键（见 _load），
  /// 不再进备份导出，getter 恒 false 供 app.dart 旧引用。
  bool get pureBlack => false;
  bool get translateContent => _backupFlag('translateContent');
  bool get blurCoversButton => _backupFlag('blurCoversButton');
  String get blurCoversLaunch => switch (_settings['blurCoversLaunch']) {
    final String mode when coverBlurLaunchModes.containsKey(mode) => mode,
    _ => switch (_settings['blurCoversOnLaunch']) {
      true => 'all',
      false => 'off',
      _ => 'adult',
    },
  };
  bool get blurAllCovers => _backupFlag('blurAllCovers');

  /// TV 详情页背景虚化强度（0 不虚化，默认 36 与旧版一致）。
  double get tvDetailBlur => switch (_settings['tvDetailBlur']) {
    final num value => value.toDouble().clamp(0, 80),
    _ => 36,
  };
  bool get checkUpdates => _backupFlag('checkUpdates');
  bool get autoExport => _backupFlag('exportAfterDownload');
  bool get deleteAfterAutoExport => _backupFlag('deleteAfterAutoExport');
  bool get deleteAfterManualExport => _backupFlag('deleteAfterManualExport');
  bool get crashReports => _backupFlag('crashReports');
  bool get followNotifications => _backupFlag('followNotifications');
  bool get hongguoAutoUpdate => _backupFlag('hongguoAutoUpdate');
  bool get spiderIsolatedProcess => _backupFlag('spiderIsolatedProcess');

  /// TMDB API key（当前用户；不进备份，空=首页不显示 TMDB 趋势）。
  String get tmdbApiKey => locked
      ? ''
      : switch (_userSettings['tmdbApiKey']) {
          final String key => key,
          _ => '',
        };

  int get acceptedTerms => switch (_settings['acceptedTerms']) {
    final int version => version,
    _ => 0,
  };
  String get ignoredUpdate => switch (_settings['ignoredUpdate']) {
    final String version => version,
    _ => '',
  };

  String get incognitoBrowse {
    if (locked) return 'off';
    final value = _userSettings['incognitoBrowse'];
    return value is String && incognitoBrowseModes.containsKey(value)
        ? value
        : 'off';
  }

  bool isIncognito(String source) => switch (incognitoBrowse) {
    'all' => true,
    'adult' => SourceSite.isAdult(source),
    _ => false,
  };

  String get source {
    if (locked) return '';
    if (!transformed || !configLoaded) {
      return allowsSource(hongguoSourceId)
          ? hongguoSourceId
          : sources.firstOrNull?.id ?? '';
    }
    final transient = _incognitoSource;
    if (transient != null && allowsSource(transient)) return transient;
    final value = _userSettings['source'];
    final saved = value is String && allowsSource(value) ? value : null;
    if (saved != null &&
        !(incognitoBrowse == 'adult' && SourceSite.isAdult(saved))) {
      return saved;
    }
    if (incognitoBrowse == 'adult') {
      final safe = sources.where((site) => !site.adult).firstOrNull?.id;
      if (safe != null) return safe;
    }
    return sources.firstOrNull?.id ?? '';
  }

  DownloadPreferences _downloadFromSettings() {
    try {
      return DownloadPreferences.fromJson(
        Map<String, dynamic>.from(_userSettings['downloadPreferences'] as Map),
      );
    } catch (_) {
      return const DownloadPreferences();
    }
  }

  PlaybackPreferences _playbackFromSettings() {
    try {
      return PlaybackPreferences.fromJson(
        Map<String, dynamic>.from(_userSettings['playback'] as Map),
      );
    } catch (_) {
      return const PlaybackPreferences();
    }
  }

  DownloadPreferences get downloadPreferences {
    if (locked) return const DownloadPreferences();
    return _cachedDownload ??= _downloadFromSettings();
  }

  PlaybackPreferences get playbackPreferences {
    if (locked) return const PlaybackPreferences();
    return _cachedPlayback ??= _playbackFromSettings();
  }

  List<String> get recentSearches {
    if (locked) return const [];
    return _list(
      _userSettings['recentSearches'],
    ).whereType<String>().take(_maxRecentSearches).toList();
  }

  /// 搜索模式上次选择：true=聚合搜索，false=本站搜索，
  /// null=从未选过（多站源默认聚合、单站源本站）。
  bool? get searchAggregate {
    if (locked) return null;
    final value = _userSettings['searchAggregate'];
    return value is bool ? value : null;
  }

  Future<void> setSearchAggregate(bool aggregate) =>
      _userSetting('searchAggregate', aggregate);

  Map<String, Map<String, int>> _cleanDramaSkips(Object? raw) {
    final cleaned = <String, Map<String, int>>{};
    if (raw is! Map) return cleaned;
    for (final entry in raw.entries) {
      if (cleaned.length >= dramaSkipMaxEntries) break;
      final key = entry.key;
      final value = entry.value;
      if (key is! String || key.isEmpty || value is! Map) continue;
      final range = DramaSkipRange.fromJson(Map<String, dynamic>.from(value));
      if (!range.isEmpty) cleaned[key] = range.toJson();
    }
    return cleaned;
  }

  DramaSkipRange dramaSkip(String dramaId) {
    if (locked || dramaId.isEmpty) return DramaSkipRange.none;
    final raw = _userSettings['dramaSkips'];
    if (raw is! Map) return DramaSkipRange.none;
    final entry = raw[dramaId];
    if (entry is! Map) return DramaSkipRange.none;
    try {
      return DramaSkipRange.fromJson(Map<String, dynamic>.from(entry));
    } catch (_) {
      return DramaSkipRange.none;
    }
  }

  Future<void> setDramaSkip(
    String dramaId,
    DramaSkipRange range, {
    String source = '',
  }) {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      if (dramaId.isEmpty) return;
      if (source.isNotEmpty && isIncognito(source)) return;
      final clean = range.normalized();
      final next = <String, Map<String, int>>{};
      if (!clean.isEmpty) next[dramaId] = clean.toJson();
      final existing = _cleanDramaSkips(_userSettings['dramaSkips']);
      for (final entry in existing.entries) {
        if (entry.key == dramaId) continue;
        if (next.length >= dramaSkipMaxEntries) break;
        next[entry.key] = entry.value;
      }
      final settings = {..._userSettings, 'dramaSkips': next};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _notify();
    });
  }

  Future<void> _saveSettings(Map<String, Object?> settings) async {
    final previousOrder = sourceOrder;
    await _write(_settingsFile, settings);
    _settings = settings;
    final nextOrder = sourceOrder;
    if (nextOrder.length != previousOrder.length ||
        !List.generate(
          nextOrder.length,
          (i) => nextOrder[i] == previousOrder[i],
        ).every((same) => same)) {
      SourceSite.arrange(nextOrder);
    }
    _notify(clearLibrary: false);
  }

  Future<void> _setting(String key, Object value) =>
      _queue(() => _saveSettings({..._settings, key: value}));

  Future<void> _userSetting(String key, Object value) {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final settings = {..._userSettings, key: value};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _notify();
    });
  }

  Future<void> rememberSearch(String text, {String source = ''}) {
    final query = text.trim();
    if (query.isEmpty || query.runes.length > _maxSearchRunes) {
      return Future.value();
    }
    final epoch = _epoch;
    return _queue(() async {
      final incognito = source.isNotEmpty
          ? isIncognito(source)
          : incognitoBrowse == 'all';
      if (locked || incognito || epoch != _epoch) return;
      final key = _recentSearchKey(query);
      final entries = [
        query,
        ...recentSearches.where((entry) => _recentSearchKey(entry) != key),
      ].take(_maxRecentSearches).toList();
      final settings = {..._userSettings, 'recentSearches': entries};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _notify();
    });
  }

  Future<void> clearRecentSearches() {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final settings = {..._userSettings, 'recentSearches': const <String>[]};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _notify();
    });
  }

  Future<void> forgetSearch(String query) {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final current = recentSearches;
      final entries = [
        for (final entry in current)
          if (entry != query) entry,
      ];
      if (entries.length == current.length) return;
      final settings = {..._userSettings, 'recentSearches': entries};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _notify();
    });
  }

  Future<void> setForceLogin(bool value) => _queue(() async {
    _requireAdmin();
    await _saveUsers(_profiles, _current, value);
    _forceLogin = value;
    _notify();
  });

  Future<void> setSource(String value) {
    if (!_visibleSource(value)) {
      return Future.error(StateError(tr('该站源尚未载入，不能切换')));
    }
    if (!allowsSource(value)) {
      return Future.error(StateError(tr('当前用户没有此站源权限')));
    }
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      if (!allowsSource(value)) throw StateError(tr('当前用户没有此站源权限'));
      if (isIncognito(value)) {
        _incognitoSource = value;
        _notify();
        return;
      }
      final settings = {..._userSettings, 'source': value};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _incognitoSource = null;
      if (!SourceSite.isAdult(value)) _lastNonAdultSource = value;
      _notify();
    });
  }

  Future<void> setIncognitoBrowse(String value) {
    if (!incognitoBrowseModes.containsKey(value)) return Future.value();
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final settings = {..._userSettings, 'incognitoBrowse': value};
      var nextTransient = _incognitoSource;
      if (value == 'adult') {
        final saved = _userSettings['source'];
        if (saved is String && SourceSite.isAdult(saved)) {
          final fallback =
              _lastNonAdultSource != null &&
                  allowsSource(_lastNonAdultSource!) &&
                  !SourceSite.isAdult(_lastNonAdultSource!)
              ? _lastNonAdultSource
              : sources.where((site) => !site.adult).firstOrNull?.id;
          if (fallback != null) {
            settings['source'] = fallback;
            if (nextTransient == null && allowsSource(saved)) {
              nextTransient = saved;
            }
          }
        }
      }
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _incognitoSource =
          nextTransient != null &&
              allowsSource(nextTransient) &&
              isIncognito(nextTransient)
          ? nextTransient
          : null;
      // 开无痕即清详情缓存（305 P2-7）：此前缓存的选集
      // 不能在无痕下继续秒开留痕。
      if (value != 'off') await _clearDetailCache([_current]);
      _notify();
    });
  }

  Future<void> setDisplayMode(String value) {
    if (!_displayModes.contains(value)) return Future.value();
    // 同步先改内存再排队落盘：遥控自救切电视形态靠它持久化，
    // 写队列被慢写堵住时形态切了存档没切，下次启动又误判成
    // 平板、遥控再次失效。队列里的保存按执行时最新 _settings
    // 捕获，不会把这次改动冲掉。
    _settings = {..._settings, 'displayMode': value};
    _notify();
    return _setting('displayMode', value);
  }

  Future<void> setThemeMode(String value) => _themeModes.contains(value)
      ? _setting('themeMode', value)
      : Future.value();
  Future<void> setLanguage(String value) =>
      _languages.contains(value) ? _setting('language', value) : Future.value();
  Future<void> setFollowSystemColor(bool value) =>
      _setting('followSystemColor', value);
  Future<void> setThemeColor(ThemeColor value) =>
      _setting('themeColor', value.name);
  Future<void> setSideBarExpanded(bool value) => _queue(() async {
    await preferences.setBool('sideBarExpanded', value);
    _notify();
  });
  Future<void> setPcLegacyLayout(bool value) => _queue(() async {
    await preferences.setBool('pcLegacyLayout', value);
    _notify();
  });
  Future<void> setSideBarHidden(bool value) => _queue(() async {
    await preferences.setBool('sideBarHidden', value);
    _notify();
  });
  Future<void> setPlayerWide(bool value) => _queue(() async {
    await preferences.setBool('playerWide', value);
    _notify();
  });
  Future<void> setPlayerVolume(double value) =>
      _queue(() => preferences.setDouble('playerVolume', value));
  Future<void> setMiniWindow(
    ({double left, double top, double extent}) value,
  ) => _queue(
    () => preferences.setString(
      'miniWindow',
      '${value.left},${value.top},${value.extent}',
    ),
  );
  Future<void> setTelevisionKeyboard(bool value) =>
      _setting('televisionKeyboard', value);
  Future<void> setHistoryTab(bool value) => _setting('historyTab', value);
  Future<void> setExploreBanner(bool value) => _setting('exploreBanner', value);

  /// 纯黑开关已删除（见 [pureBlack]）：保留签名兼容旧调用，
  /// 不再落盘，避免把清掉的幽灵键写回来。
  Future<void> setPureBlack(bool value) => Future<void>.value();
  Future<void> setTranslateContent(bool value) =>
      _setting('translateContent', value);
  Future<void> setBlurCoversButton(bool value) =>
      _setting('blurCoversButton', value);
  Future<void> setBlurCoversLaunch(String value) =>
      coverBlurLaunchModes.containsKey(value)
      ? _setting('blurCoversLaunch', value)
      : Future.value();
  Future<void> setBlurAllCovers(bool value) => _setting('blurAllCovers', value);
  Future<void> setTvDetailBlur(double value) =>
      _setting('tvDetailBlur', value.clamp(0, 80));
  Future<void> setCheckUpdates(bool value) => _setting('checkUpdates', value);
  Future<void> setAutoExport(bool value) =>
      _setting('exportAfterDownload', value);
  Future<void> setDeleteAfterAutoExport(bool value) =>
      _setting('deleteAfterAutoExport', value);
  Future<void> setDeleteAfterManualExport(bool value) =>
      _setting('deleteAfterManualExport', value);
  Future<void> setCrashReports(bool value) => _setting('crashReports', value);
  Future<void> setFollowNotifications(bool value) =>
      _setting('followNotifications', value);
  Future<void> setHongguoAutoUpdate(bool value) =>
      _setting('hongguoAutoUpdate', value);
  Future<void> setSpiderIsolatedProcess(bool value) =>
      _setting('spiderIsolatedProcess', value);
  Future<void> setTmdbApiKey(String value) =>
      _userSetting('tmdbApiKey', value.trim());
  Future<void> setAcceptedTerms(int version) =>
      _setting('acceptedTerms', version);
  Future<void> setIgnoredUpdate(String version) =>
      _setting('ignoredUpdate', version);

  /// 在写入队列内读当前播放偏好再 [update]：调用方传 copyWith
  /// 闭包而不是整表快照，连续拨多个开关时后写的不会用旧快照
  /// 把先写的冲掉。
  Future<void> updatePlaybackPreferences(
    PlaybackPreferences Function(PlaybackPreferences current) update,
  ) {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final next = update(_playbackFromSettings());
      PlaybackPreferences.fromJson(next.toJson());
      final settings = {..._userSettings, 'playback': next.toJson()};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _cachedPlayback = null;
      _notify();
    });
  }

  /// 同 [updatePlaybackPreferences]，下载偏好版。
  Future<void> updateDownloadPreferences(
    DownloadPreferences Function(DownloadPreferences current) update,
  ) {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final next = update(_downloadFromSettings());
      DownloadPreferences.fromJson(next.toJson());
      final settings = {..._userSettings, 'downloadPreferences': next.toJson()};
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _cachedDownload = null;
      _notify();
    });
  }

  /// 整表写入（兼容入口）：新代码用 [updatePlaybackPreferences]，
  /// 快照可能冲掉队列里先写的开关。
  Future<void> setPlaybackPreferences(PlaybackPreferences value) =>
      updatePlaybackPreferences((_) => value);

  /// 整表写入（兼容入口）：新代码用 [updateDownloadPreferences]。
  Future<void> setDownloadPreferences(DownloadPreferences value) =>
      updateDownloadPreferences((_) => value);

  /// 重置播放设置：只清当前用户的播放/弹幕/手势偏好与播放器窗口状态，
  /// 历史、收藏、追剧、接口、模块都不动。
  Future<void> resetPlaybackSettings() {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      final settings = {..._userSettings}..remove('playback');
      await _write(_userFile(_current, 'settings'), settings);
      _userSettings = settings;
      _cachedPlayback = null;
      for (final key in ['playerWide', 'playerVolume', 'miniWindow']) {
        await preferences.remove(key);
      }
      _notify();
    });
  }

  /// 重置全部设置：偏好恢复默认（外观/播放/弹幕/下载/通知/更新等）。
  /// 保留：历史、收藏、追剧、搜索记录、当前站源与站源开关/顺序、
  /// 影视接口地址与导入历史、已安装模块、TMDB key、用户与权限、
  /// 已接受条款、WebDAV 自动同步配置（不在本仓设置里，重置不动）。
  /// 代理/下载并发等资源设置由调用方另行恢复默认。
  Future<void> resetAllSettings() {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) throw StateError(tr('当前用户已变更，请重试'));
      const keepGlobal = {'acceptedTerms', 'sourceOrder', 'sourceSwitches'};
      final global = {
        for (final entry in _settings.entries)
          if (keepGlobal.contains(entry.key)) entry.key: entry.value,
      };
      // incognitoBrowse 是隐私开关：重置后悄悄关掉会让后续浏览被记录，保留。
      const keepUser = {
        'source',
        'recentSearches',
        'tmdbApiKey',
        'incognitoBrowse',
      };
      final user = {
        for (final entry in _userSettings.entries)
          if (keepUser.contains(entry.key)) entry.key: entry.value,
      };
      await _write(_userFile(_current, 'settings'), user);
      _userSettings = user;
      _cachedPlayback = null;
      _cachedDownload = null;
      _incognitoSource = null;
      for (final key in [
        'sideBarExpanded',
        'sideBarHidden',
        // 旧 PC 形态保险开关：重置全部设置恢复新版式，
        // 不能重置完还停在旧形态（305 P2）。
        'pcLegacyLayout',
        'miniEdgeSnap',
        'miniEdgePause',
        'installedModuleSort',
        'playerWide',
        'playerVolume',
        'miniWindow',
        'windowOnTop',
        'windowOnTopWhilePlaying',
        'miniWindowOnTop',
        'moduleIndexUrl',
        'showLoginModules',
        'bossKey',
        'bossKeyEnabled',
        'windowMaximizeKey',
        'windowMaximizeKeyEnabled',
        // 扫码推送接收开关恢复默认（TV 自动开、PC/手机关），
        // 重置后不留手动开启的接收端（305 P3）。
        'remoteReceiverEnabled',
      ]) {
        await preferences.remove(key);
      }
      // 贴边开关有内存通知器+原生状态，只删键不够，同步复位。
      await resetMiniEdgeSnap();
      await _saveSettings(global);
    });
  }

  Future<void> _saveFavorites(
    Map<String, Drama> favorites,
    Map<String, FollowState> states, {
    Map<String, int>? favoriteAt,
  }) async {
    // 未传 favoriteAt 的调用（追剧状态更新等）保留现有
    // 收藏时刻，只过滤已不在收藏里的。
    final keptAt = {
      for (final entry in (favoriteAt ?? _favoriteAt).entries)
        if (favorites.containsKey(entry.key) && entry.value > 0)
          entry.key: entry.value,
    };
    await _write(_userFile(_current, 'favorites'), {
      'favorites': [for (final drama in favorites.values) drama.toJson()],
      'followStates': {
        for (final entry in states.entries) entry.key: entry.value.toJson(),
      },
      'favoriteAt': keptAt,
    });
    _favorites = favorites;
    _followStates = states;
    _favoriteAt = keptAt;
    _cachedFavorites = null;
    _libraryRevision++;
  }

  /// 删除墓碑落盘（当前用户轻量表，90 天过期自动清）。
  Future<void> _saveTombstones(Map<String, RecordTombstone> tombstones) async {
    final kept = pruneTombstones(tombstones.values, now: DateTime.now());
    await _write(_userFile(_current, 'tombstones'), [
      for (final tombstone in kept) tombstone.toJson(),
    ]);
    _tombstones = {for (final tombstone in kept) tombstone.key: tombstone};
  }

  /// 给 [ids] 写删除墓碑后的新表（不落盘，调用方决定顺序）。
  Map<String, RecordTombstone> _tombstoned(
    TombstoneKind kind,
    Iterable<String> ids,
  ) {
    final now = DateTime.now();
    return {
      ..._tombstones,
      for (final id in ids)
        '${kind.name}:$id': RecordTombstone(
          kind: kind,
          dramaId: id,
          deletedAt: now,
        ),
    };
  }

  /// 清掉 [ids] 的墓碑（删后重看/重新收藏/撤销删除=复活）；
  /// 无墓碑时不写文件，普通播放不增加落盘。
  Future<void> _clearTombstones(
    TombstoneKind kind,
    Iterable<String> ids,
  ) async {
    final keys = {for (final id in ids) '${kind.name}:$id'};
    if (!keys.any(_tombstones.containsKey)) return;
    await _saveTombstones(
      Map.of(_tombstones)..removeWhere((key, _) => keys.contains(key)),
    );
  }

  Future<void> _saveHistory(
    Iterable<WatchEntry> entries, {
    bool flush = true,
  }) async {
    final rows = entries.toList();
    await _write(_userFile(_current, 'history'), [
      for (final entry in rows) entry.toJson(),
    ], flush: flush);
    _history
      ..clear()
      ..addEntries(rows.map((entry) => MapEntry(entry.drama.id, entry)));
    _cachedHistory = null;
    _libraryRevision++;
  }

  Future<void> toggleFavorite(Drama drama) {
    final epoch = _epoch;
    return _queue(() async {
      if (!allowsSource(drama.source) || epoch != _epoch) return;
      // 无痕站源不新增收藏（与 saveWatch/rememberSearch 一致）；
      // 取消已有收藏仍允许。
      if (!_favorites.containsKey(drama.id) && isIncognito(drama.source)) {
        return;
      }
      final entries = Map.of(_favorites);
      final states = Map.of(_followStates);
      final favoriteAt = Map.of(_favoriteAt);
      if (entries.containsKey(drama.id)) {
        entries.remove(drama.id);
        states.remove(drama.id);
        favoriteAt.remove(drama.id);
      } else {
        if (entries.length >= 20000) throw StateError(tr('追剧数量已达上限，请先整理追剧'));
        entries[drama.id] = drama;
        favoriteAt[drama.id] = DateTime.now().millisecondsSinceEpoch;
        states[drama.id] = FollowState.initial(drama);
        for (final entry in states.entries.toList()) {
          if (entry.key == drama.id) continue;
          final pruned = entry.value.removeSeriesSeason(drama.id);
          if (!identical(pruned, entry.value)) states[entry.key] = pruned;
        }
      }
      final added =
          entries.containsKey(drama.id) && !_favorites.containsKey(drama.id);
      // 取消收藏先写墓碑再删收藏：合并时墓碑防其他设备
      // 把已取消的收藏带回来；重新收藏清墓碑（复活）。
      if (!added) {
        await _saveTombstones(_tombstoned(TombstoneKind.favorite, [drama.id]));
      }
      await _saveFavorites(entries, states, favoriteAt: favoriteAt);
      if (added) {
        await _clearTombstones(TombstoneKind.favorite, [drama.id]);
      }
      _notify();
      // 首次追剧才申请通知权限（只弹一次，见 requestWhenNeeded）：
      // 首启不弹，用户明确表达想追更新时弹最合理。取消追剧、
      // 撤销恢复不弹；提醒开关关着也不弹。
      if (added && followNotifications) {
        unawaited(
          AppPermissions.requestWhenNeeded(AppPermission.notifications),
        );
      }
    });
  }

  Future<Set<String>> profilesFollowing(String dramaId) async {
    await _writes.catchError((Object _) {});
    _requireAdmin();
    final followed = <String>{};
    for (final profile in _profiles) {
      if (profile.admin) continue;
      for (final row in _rows((await _readFavorites(profile.id)).favorites)) {
        try {
          if (Drama.fromJson(row).id == dramaId) {
            followed.add(profile.id);
            break;
          }
        } catch (_) {}
      }
    }
    return followed;
  }

  Future<void> setFavoriteForProfile(
    String profileId,
    Drama drama, {
    required bool following,
  }) => _queue(() async {
    _requireAdmin();
    final target = _profiles
        .where((profile) => !profile.admin && profile.id == profileId)
        .firstOrNull;
    if (target == null) throw StateError(tr('用户不存在'));
    if (following &&
        (!SourceSite.isAvailable(drama.source) ||
            !sourceEnabled(drama.source) ||
            !target.allows(drama.source))) {
      throw StateError(tr('该用户未开放此站源'));
    }
    final collection = await _readFavorites(target.id);
    final entries = <String, Drama>{};
    for (final row in _rows(collection.favorites)) {
      try {
        final item = Drama.fromJson(row);
        entries[item.id] = item;
      } catch (_) {}
    }
    final rawStates = collection.states;
    final favoriteAt = <String, int>{
      for (final entry in collection.favoriteAt.entries)
        if (entry.value is int && (entry.value as int) > 0)
          entry.key: entry.value as int,
    };
    final states = <String, FollowState>{};
    for (final item in entries.values) {
      try {
        states[item.id] = FollowState.fromJson(
          Map<String, dynamic>.from(rawStates[item.id] as Map),
        );
      } catch (_) {
        states[item.id] = FollowState.initial(item);
      }
    }
    if (following) {
      if (!entries.containsKey(drama.id) && entries.length >= 20000) {
        throw StateError(tr('追剧数量已达上限，请先整理追剧'));
      }
      entries[drama.id] = drama;
      favoriteAt.putIfAbsent(
        drama.id,
        () => DateTime.now().millisecondsSinceEpoch,
      );
      states.putIfAbsent(drama.id, () => FollowState.initial(drama));
      for (final entry in states.entries.toList()) {
        if (entry.key == drama.id) continue;
        final pruned = entry.value.removeSeriesSeason(drama.id);
        if (!identical(pruned, entry.value)) states[entry.key] = pruned;
      }
    } else {
      entries.remove(drama.id);
      states.remove(drama.id);
      favoriteAt.remove(drama.id);
    }
    await _write(_userFile(target.id, 'favorites'), {
      'favorites': [for (final item in entries.values) item.toJson()],
      'followStates': {
        for (final entry in states.entries) entry.key: entry.value.toJson(),
      },
      'favoriteAt': {
        for (final entry in favoriteAt.entries)
          if (entries.containsKey(entry.key)) entry.key: entry.value,
      },
    });
    // 非管理员库不进合并（只合管理员），墓碑仍按同口径记，
    // 将来口径放宽不用补数据。
    final rawTombstones = await _readFile(
      _userFile(target.id, 'tombstones'),
    ).catchError((Object _) => null);
    final tombstones = <String, RecordTombstone>{
      for (final tombstone in [
        for (final row in _rows(rawTombstones)) ?_tryTombstone(row),
      ])
        tombstone.key: tombstone,
    };
    final key = '${TombstoneKind.favorite.name}:${drama.id}';
    if (following) {
      tombstones.remove(key);
    } else {
      tombstones[key] = RecordTombstone(
        kind: TombstoneKind.favorite,
        dramaId: drama.id,
        deletedAt: DateTime.now(),
      );
    }
    await _write(_userFile(target.id, 'tombstones'), [
      for (final tombstone in pruneTombstones(
        tombstones.values,
        now: DateTime.now(),
      ))
        tombstone.toJson(),
    ]);
  });

  /// 撤销取消追剧：把删除前的剧与追剧状态原样放回（已重新
  /// 追上的不覆盖，避免撤销把更新的状态冲掉）。
  Future<void> restoreFavorites(
    Iterable<({Drama drama, FollowState? state})> entries,
  ) {
    final epoch = _epoch;
    final snapshot = entries.toList();
    return _queue(() async {
      if (epoch != _epoch) return;
      final favorites = Map.of(_favorites);
      final states = Map.of(_followStates);
      final favoriteAt = Map.of(_favoriteAt);
      final restored = <String>[];
      var changed = false;
      for (final entry in snapshot) {
        final drama = entry.drama;
        if (favorites.containsKey(drama.id) || !allowsSource(drama.source)) {
          continue;
        }
        favorites[drama.id] = drama;
        favoriteAt[drama.id] = DateTime.now().millisecondsSinceEpoch;
        states[drama.id] = entry.state ?? FollowState.initial(drama);
        restored.add(drama.id);
        changed = true;
      }
      if (!changed) return;
      await _saveFavorites(favorites, states, favoriteAt: favoriteAt);
      // 撤销取消=复活：清墓碑，合并时不再被删。
      await _clearTombstones(TombstoneKind.favorite, restored);
      _notify();
    });
  }

  Future<void> removeFavorites(Set<String> ids) {
    final epoch = _epoch;
    return _queue(() async {
      if (epoch != _epoch) return;
      final removed = {
        for (final id in ids)
          if (_favorites[id] case final drama? when allowsSource(drama.source))
            id,
      };
      if (removed.isEmpty) return;
      await _saveTombstones(_tombstoned(TombstoneKind.favorite, removed));
      await _saveFavorites(
        Map.of(_favorites)..removeWhere((id, _) => removed.contains(id)),
        Map.of(_followStates)..removeWhere((id, _) => removed.contains(id)),
        favoriteAt: Map.of(_favoriteAt)
          ..removeWhere((id, _) => removed.contains(id)),
      );
      _notify();
    });
  }

  Future<void> markUpdatesRead(String id) => markUpdatesReadBatch([id]);

  Future<void> markUpdatesReadBatch(Iterable<String> ids) {
    final epoch = _epoch;
    final targets = ids.toSet();
    return _queue(() async {
      if (locked || epoch != _epoch || targets.isEmpty) return;
      final states = Map.of(_followStates);
      var changed = false;
      for (final id in targets) {
        if (!isFavorite(id)) continue;
        final favorite = _favorites[id];
        final current = states[id];
        if (favorite == null ||
            current == null ||
            isIncognito(favorite.source)) {
          continue;
        }
        final marked = current.markRead();
        if (!_sameFollowState(marked, current)) {
          states[id] = marked;
          changed = true;
        }
      }
      if (!changed) return;
      await _saveFavorites(_favorites, states);
      _notify();
    });
  }

  Future<void> observeFollowSeasons(
    String id,
    List<DramaSeason> seasons, {
    bool? baseline,
  }) => observeFollowSeasonsBatch({id: seasons}, baseline: baseline);

  Future<void> observeFollowSeasonsBatch(
    Map<String, List<DramaSeason>> batches, {
    bool? baseline,
  }) {
    final epoch = _epoch;
    final copied = Map<String, List<DramaSeason>>.of(batches);
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      final expanded = Map<String, List<DramaSeason>>.of(copied);
      for (final list in copied.values) {
        if (list.length < 2) continue;
        for (final season in list) {
          final id = season.drama.id;
          if (_favorites.containsKey(id) && !expanded.containsKey(id)) {
            expanded[id] = list;
          }
        }
      }
      final states = Map.of(_followStates);
      final favoriteIds = _favorites.keys.toSet();
      final watchedIds = _history.keys.toSet();
      var changed = false;
      for (final entry in expanded.entries) {
        final favorite = _favorites[entry.key];
        final current = states[entry.key];
        if (favorite == null ||
            current == null ||
            !allowsSource(favorite.source) ||
            isIncognito(favorite.source)) {
          continue;
        }
        final updated = current.observeSeasons(
          anchorId: entry.key,
          seasons: entry.value,
          favoriteIds: favoriteIds,
          watchedIds: watchedIds,
          baseline: baseline,
        );
        if (!identical(updated, current)) {
          states[entry.key] = updated;
          changed = true;
        }
      }
      if (!changed) return;
      await _saveFavorites(_favorites, states);
      _notify();
    });
  }

  Future<void> saveWatch(WatchEntry watchEntry, {bool quiet = false}) {
    var entry = watchEntry;
    final epoch = _epoch;
    return _queue(() async {
      if (!allowsSource(entry.drama.source) ||
          isIncognito(entry.drama.source) ||
          epoch != _epoch) {
        return;
      }
      final id = entry.drama.id;
      final latest = _history.values.firstOrNull;
      final previousEntry = _history[id];
      final previous = previousEntry?.drama;
      final current = previous == null || previous.source != entry.drama.source
          ? entry
          : WatchEntry(
              drama: previous.merge(entry.drama),
              episode: entry.episode,
              position: entry.position,
              duration: entry.duration,
              updatedAt: entry.updatedAt,
            );
      final sorted = [
        for (final other in _history.values)
          if (other.drama.id != id) other,
        current,
      ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      // 上限按模块算：一个模块看满 300 条不挤掉其他模块的记录；
      // 总量 900 封顶防爆（sorted 已按更新时间倒序，先保最近的）。
      final perModule = <String, int>{};
      final kept = <WatchEntry>[];
      for (final item in sorted) {
        if (kept.length >= _maxHistoryTotal) break;
        final module = _moduleOf(item.drama.source);
        final count = perModule[module] ?? 0;
        if (count >= _maxHistoryPerModule) continue;
        perModule[module] = count + 1;
        kept.add(item);
      }
      await _saveHistory(kept, flush: !quiet);
      // 删后重看=复活：清历史墓碑（无墓碑不写文件）。
      await _clearTombstones(TombstoneKind.history, [id]);
      // 观看统计每日日志：只记刚刚真实推进的播放（旧时间戳的
      // 补记也不计，避免日历被污染）。
      final delta = WatchLog.deltaSeconds(previousEntry, current);
      if (delta > 0 &&
          DateTime.now().difference(current.updatedAt).abs() <
              const Duration(minutes: 10)) {
        await WatchLog(preferences, profileId: _current).add(delta);
      }
      var changed =
          !quiet ||
          latest == null ||
          latest.drama.id != id ||
          latest.episode != current.episode ||
          !_sameDrama(latest.drama, current.drama);
      var favorites = _favorites;
      var states = _followStates;
      if (states[id] case final following?) {
        final state = following.observe(current.drama);
        if (!_sameFollowState(state, following)) {
          states = Map.of(states)..[id] = state;
        }
        final favorite = _favorites[id]!;
        final merged = favorite.merge(current.drama);
        if (!_sameDrama(merged, favorite)) {
          favorites = Map.of(_favorites)..[id] = merged;
        }
      }
      for (final item in states.entries.toList()) {
        if (item.key == id) continue;
        final marked = item.value.markSeriesSeasonRead(id);
        if (!identical(marked, item.value)) {
          if (identical(states, _followStates)) states = Map.of(states);
          states[item.key] = marked;
        }
      }
      if (!identical(states, _followStates) ||
          !identical(favorites, _favorites)) {
        await _saveFavorites(favorites, states);
        changed = true;
      }
      if (changed) _notify();
    });
  }

  /// 详情缓存失效（305 P2-7）：清历史/开无痕/同步恢复
  /// 覆盖后，继续观看秒开缓存不能再拿旧记录选集播。
  /// 只清可再生缓存，失败不挡主操作。
  Future<void> _clearDetailCache([List<String>? profileIds]) async {
    try {
      await DetailCacheStore.clearAll(
        files,
        profileIds ?? [for (final profile in _profiles) profile.id],
      );
    } catch (_) {}
  }

  Future<void> clearHistory() {
    final epoch = _epoch;
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      // 只清当前展示模块的记录，不误删其他模块。
      final listed = history.map((entry) => entry.drama.id).toSet();
      if (listed.isNotEmpty) {
        await _saveTombstones(_tombstoned(TombstoneKind.history, listed));
      }
      await _saveHistory(
        _history.values.where((entry) => !listed.contains(entry.drama.id)),
      );
      await _clearDetailCache([_current]);
      _notify();
    });
  }

  Future<void> removeHistory(Set<String> ids) {
    final epoch = _epoch;
    return _queue(() async {
      if (epoch != _epoch) return;
      final removed = {
        for (final id in ids)
          if (_history[id] case final entry?
              when allowsSource(entry.drama.source))
            id,
      };
      if (removed.isEmpty) return;
      await _saveTombstones(_tombstoned(TombstoneKind.history, removed));
      await _saveHistory(
        _history.values.where((entry) => !removed.contains(entry.drama.id)),
      );
      _notify();
    });
  }

  /// 撤销删历史：把删除前的记录（集数/进度/时间）原样放回；
  /// 期间已重新看过同剧的保留新记录，不被旧快照覆盖。
  Future<void> restoreHistory(Iterable<WatchEntry> entries) {
    final epoch = _epoch;
    final snapshot = entries.toList();
    return _queue(() async {
      if (epoch != _epoch) return;
      final restored = [
        for (final entry in snapshot)
          if (!_history.containsKey(entry.drama.id) &&
              allowsSource(entry.drama.source))
            entry,
      ];
      if (restored.isEmpty) return;
      await _saveHistory([..._history.values, ...restored]);
      // 撤销删历史=复活：清墓碑。记录 updatedAt 是删除前
      // 的旧时间，不清墓碑合并时会被墓碑再删掉。
      await _clearTombstones(TombstoneKind.history, [
        for (final entry in restored) entry.drama.id,
      ]);
      _notify();
    });
  }

  Future<void> refreshDrama(Drama drama) => refreshDramas([drama]);

  Future<void> refreshDramas(Iterable<Drama> dramas) {
    final epoch = _epoch;
    final updates = dramas.toList();
    return _queue(() async {
      if (locked || epoch != _epoch) return;
      Map<String, Drama>? favorites;
      Map<String, WatchEntry>? history;
      Map<String, FollowState>? states;
      for (final drama in updates) {
        if (!allowsSource(drama.source) || isIncognito(drama.source)) continue;
        if ((favorites?[drama.id] ?? _favorites[drama.id])
            case final favorite?) {
          final merged = favorite.merge(drama);
          if (!_sameDrama(merged, favorite)) {
            (favorites ??= Map.of(_favorites))[drama.id] = merged;
          }
          final previousState = states?[drama.id] ?? _followStates[drama.id]!;
          final nextState = previousState.observe(merged);
          if (!_sameFollowState(nextState, previousState)) {
            (states ??= Map.of(_followStates))[drama.id] = nextState;
          }
        }
        if ((history?[drama.id] ?? _history[drama.id]) case final watched?) {
          final merged = watched.drama.merge(drama);
          if (!_sameDrama(merged, watched.drama)) {
            (history ??= Map.of(_history))[drama.id] = WatchEntry(
              drama: merged,
              episode: watched.episode,
              position: watched.position,
              duration: watched.duration,
              updatedAt: watched.updatedAt,
            );
          }
        }
      }
      if (favorites == null && history == null && states == null) return;
      if (favorites != null || states != null) {
        await _saveFavorites(favorites ?? _favorites, states ?? _followStates);
      }
      if (history != null) await _saveHistory(history.values);
      _notify();
    });
  }

  void _requireAdmin() {
    if (locked || !profile.admin) throw StateError(tr('仅管理员可以修改此设置'));
  }

  Future<void> _checkPin(LocalProfile target, String pin) async {
    if (DateTime.now().isBefore(_retryAfter)) {
      throw StateError(tr('密码输入过于频繁，请稍后再试'));
    }
    if (!await checkProfilePin(target, pin)) {
      _failures++;
      if (_failures >= 3) {
        _retryAfter = DateTime.now().add(
          Duration(seconds: (_failures * 2).clamp(0, 30)),
        );
      }
      throw StateError(tr('密码不正确'));
    }
    _failures = 0;
  }

  Future<void> _saveUsers(
    List<LocalProfile> profiles,
    String active,
    bool? forceLogin,
  ) => _write(_usersFile, {
    'profiles': [for (final profile in profiles) profile.toJson()],
    'active': active,
    'forceLogin': ?forceLogin,
  });

  Future<void> switchProfile(String id, {String pin = ''}) => _queue(() async {
    if (_configurationError != null) throw StateError(_configurationError!);
    final target = _profiles.firstWhere((profile) => profile.id == id);
    await _checkPin(target, pin);
    await _saveUsers(_profiles, id, _forceLogin);
    _current = id;
    _locked = false;
    try {
      await _loadUser();
    } on FileSystemException catch (error) {
      DiaryService.add('[存储] 读写本地记录失败，原有记录已保留：$error');
      _block(_unreadable);
    }
    _epoch++;
    _notify();
  });
  void lock() {
    if (!profile.protected) return;
    _locked = true;
    _incognitoSource = null;
    _lastNonAdultSource = null;
    _epoch++;
    _notify();
  }

  Future<void> saveProfile({
    String? id,
    required String name,
    required List<String> sources,
    required bool download,
    bool browse = true,
    String? pin,
  }) => _queue(() async {
    _requireAdmin();
    final old = _profiles.where((profile) => profile.id == id).firstOrNull;
    final targetId = old?.id ?? randomProfileToken();
    final cleanName = name.trim();
    if (cleanName.isEmpty || cleanName.length > 40) {
      throw StateError(tr('用户名需要 1 至 40 个字符'));
    }
    if (sources.any((source) => !validSourceId(source))) {
      throw StateError(tr('站源无效'));
    }
    if (old == null && _profiles.length >= 20) {
      throw StateError(tr('最多支持 20 个本地用户'));
    }
    var salt = old?.salt ?? '', hash = old?.pinHash ?? '';
    if (pin != null) {
      if (pin.isEmpty) {
        salt = '';
        hash = '';
      } else {
        if (pin.length < 6 || pin.length > 128) {
          throw StateError(tr('密码需要 6 至 128 个字符'));
        }
        salt = randomProfileToken();
        hash = await _pinHasher(pin, salt);
      }
    }
    _requireAdmin();
    // 管理员身份以现有记录为准：备份恢复的管理员 id 未必是
    // 'default'，按 id 推断会把唯一管理员降级、下次启动锁死。
    final isAdmin = old?.admin ?? targetId == 'default';
    final updated = LocalProfile(
      id: targetId,
      name: cleanName,
      admin: isAdmin,
      sources: sources.toSet().toList(),
      download: download,
      browse: isAdmin ? true : browse,
      salt: salt,
      pinHash: hash,
    );
    final profiles =
        [
          for (final profile in _profiles)
            if (profile.id != targetId) profile,
          updated,
        ]..sort(
          (a, b) => a.admin
              ? -1
              : b.admin
              ? 1
              : a.name.compareTo(b.name),
        );
    await _saveUsers(profiles, _current, _forceLogin);
    _profiles = profiles;
    _notify();
  });
  Future<void> deleteProfile(String id) => _queue(() async {
    _requireAdmin();
    final target = _profiles.where((profile) => profile.id == id).firstOrNull;
    if (target == null) throw StateError(tr('用户不存在'));
    if (target.admin) throw StateError(tr('不能删除管理员'));
    if (id == _current) throw StateError(tr('不能删除当前用户'));
    final profiles = _profiles.where((profile) => profile.id != id).toList();
    await _saveUsers(profiles, _current, _forceLogin);
    _profiles = profiles;
    await files.remove('users/$id').catchError((Object _) {});
    _notify();
  });

  Future<String> exportBackup({Iterable<String> modules = const []}) async {
    await _writes.catchError((Object _) {});
    return _exportBackup(modules: modules);
  }

  /// 导出专用严格读取：本地记录损坏时明确报错并停止导出，
  /// 绝不把损坏记录当空记录生成空备份（会覆盖云端/旧的好
  /// 备份）。启动时已被隔离的损坏原件（.corrupt）且现行
  /// 文件缺失时同样报错；用户已重新产生记录后不再阻拦。
  Future<Object?> _exportRead(String name) async {
    if (await files.hasCorrupt(name) && !await files.hasFile(name)) {
      throw StateError(
        tr(
          '本地记录已损坏（{0}），已停止导出，避免生成空备份覆盖好备份；'
          '损坏原件已保留，请先从备份恢复，或导出原始配置排查',
          [name],
        ),
      );
    }
    try {
      return await files.read(name);
    } on FormatException {
      throw StateError(
        tr(
          '本地记录已损坏（{0}），已停止导出，避免生成空备份覆盖好备份；'
          '原件已保留，请先从备份恢复，或导出原始配置排查',
          [name],
        ),
      );
    } on FileSystemException catch (error) {
      throw StateError(tr('读取本地记录失败（{0}），已停止导出：{1}', [name, error]));
    }
  }

  /// 不等写队列的导出：importBackup 在队列内给自己拍回滚快照时用，
  /// 等 _writes 会等到自己头上死锁。
  Future<String> _exportBackup({Iterable<String> modules = const []}) async {
    if (_configurationError != null) {
      throw StateError(tr('本地用户配置已损坏，无法导出正常备份；请从备份恢复，或导出原始配置留证排查'));
    }
    _requireAdmin();
    await _exportRead(_settingsFile);
    final libraries = <String, Object?>{};
    for (final profile in _profiles) {
      Future<Object?> read(String name) =>
          _exportRead(_userFile(profile.id, name));
      final rawSettings = await read('settings');
      if (rawSettings != null && rawSettings is! Map) {
        throw StateError(
          tr('本地记录已损坏（users/{0}/settings.json），已停止导出，避免生成空备份', [profile.id]),
        );
      }
      final settings = _map(rawSettings);
      final rawHistory = await read('history');
      if (rawHistory != null && rawHistory is! List) {
        throw StateError(
          tr('本地记录已损坏（users/{0}/history.json），已停止导出，避免生成空备份', [profile.id]),
        );
      }
      // 收藏严格读（不走 _readFavorites 的损坏按空兜底）。
      final rawFavorites = await read('favorites');
      final List<Object?> favorites;
      final Map<String, Object?> followStates;
      final Map<String, Object?> favoriteAt;
      if (rawFavorites is Map) {
        if (rawFavorites['favorites'] is! List ||
            (rawFavorites.containsKey('followStates') &&
                rawFavorites['followStates'] is! Map) ||
            (rawFavorites.containsKey('favoriteAt') &&
                rawFavorites['favoriteAt'] is! Map)) {
          throw StateError(
            tr('本地记录已损坏（users/{0}/favorites.json），已停止导出，避免生成空备份', [profile.id]),
          );
        }
        favorites = _list(rawFavorites['favorites']);
        followStates = _map(rawFavorites['followStates']);
        favoriteAt = _map(rawFavorites['favoriteAt']);
      } else if (rawFavorites is List || rawFavorites == null) {
        favorites = _list(rawFavorites);
        final rawStates = await read('followStates');
        if (rawStates != null && rawStates is! Map) {
          throw StateError(
            tr('本地记录已损坏（users/{0}/followStates.json），已停止导出', [profile.id]),
          );
        }
        followStates = _map(rawStates);
        favoriteAt = const {};
      } else {
        throw StateError(
          tr('本地记录已损坏（users/{0}/favorites.json），已停止导出，避免生成空备份', [profile.id]),
        );
      }
      final ids = {
        for (final row in favorites)
          if (row is Map) row['id'],
      };
      // 听歌数据随备份走：文件不存在才不带（恢复旧备份时
      // 保留本机听歌数据）；存在但损坏明确报错不静默丢。
      final rawMusic = await read('music');
      if (rawMusic != null && rawMusic is! Map) {
        throw StateError(
          tr('本地听歌记录已损坏（users/{0}/music.json），已停止导出，避免备份丢听歌数据', [profile.id]),
        );
      }
      // 删除墓碑随备份走（合并防已删记录复活）；损坏明确
      // 报错，不静默丢墓碑生成会复活已删记录的备份。
      final rawTombstones = await read('tombstones');
      if (rawTombstones != null && rawTombstones is! List) {
        throw StateError(
          tr('本地记录已损坏（users/{0}/tombstones.json），已停止导出，避免生成空备份', [profile.id]),
        );
      }
      final List<RecordTombstone> tombstones;
      try {
        tombstones = pruneTombstones([
          for (final row in _rows(rawTombstones)) RecordTombstone.fromJson(row),
        ], now: DateTime.now());
      } on FormatException {
        throw StateError(
          tr('本地记录已损坏（users/{0}/tombstones.json），已停止导出，避免生成空备份', [profile.id]),
        );
      }
      libraries[profile.id] = {
        'history': _list(rawHistory),
        'favorites': favorites,
        'followStates': followStates..removeWhere((id, _) => !ids.contains(id)),
        'favoriteAt': {
          for (final entry in favoriteAt.entries)
            if (ids.contains(entry.key) &&
                entry.value is int &&
                (entry.value as int) > 0)
              entry.key: entry.value,
        },
        'tombstones': [for (final tombstone in tombstones) tombstone.toJson()],
        'source': settings['source'] is String ? settings['source'] : '',
        if (settings['incognitoBrowse'] case final String mode
            when incognitoBrowseModes.containsKey(mode))
          'incognitoBrowse': mode,
        // 搜索聚合/本站选择随备份走（tmdbApiKey 是本机专有
        // 密钥，不进备份，恢复时保留本机的，见 _installBackup）。
        if (settings['searchAggregate'] case final bool aggregate)
          'searchAggregate': aggregate,
        'playback': _map(settings['playback']),
        'downloadPreferences': _map(settings['downloadPreferences']),
        'recentSearches': _list(settings['recentSearches']),
        'dramaSkips': _cleanDramaSkips(settings['dramaSkips']),
        if (rawMusic is Map) 'music': _map(rawMusic),
      };
    }
    final content = jsonEncode({
      'schema': 1,
      'app': 'zhenguojian',
      'profiles': _profiles.map((profile) => profile.toJson()).toList(),
      for (final key in _backupFlagDefaults.keys) key: _backupFlag(key),
      'displayMode': displayMode,
      'themeMode': themeMode,
      'language': language,
      'themeColor': themeColor.name,
      'blurCoversLaunch': blurCoversLaunch,
      'tvDetailBlur': tvDetailBlur,
      'forceLogin': forceLogin,
      'sourceSwitches': _map(_settings['sourceSwitches']),
      'sourceOrder': sourceOrder,
      // 上限与校验的 1000 一致，清单再长也不让导出自校验失败。
      'modules': modules.where(validSourceId).toSet().take(1000).toList(),
      'libraries': libraries,
    });
    if (utf8.encode(content).length > 8 * 1024 * 1024) {
      throw StateError(tr('备份超过 8 MiB 保存上限，请先整理记录；尚未写出备份文件'));
    }
    try {
      validateBackup(content);
    } on FormatException catch (error) {
      // 本地记录有损坏行时自校验会拦下：明确说是本机记录
      // 问题并停止导出，不生成一份恢复不了的坏备份。
      throw StateError(tr('本地记录校验未通过，已停止导出，避免生成坏备份：{0}', [error.message]));
    }
    return content;
  }

  /// 校验备份：结构损坏（缺字段/类型不对）统一报中文
  /// FormatException，不把 TypeError 英文原样抛给用户。
  Map<String, dynamic> validateBackup(String content) {
    try {
      return _validateBackup(content);
    } on FormatException {
      rethrow;
    } catch (_) {
      throw FormatException(tr('备份格式无效，请确认选的是糖果导出的备份包'));
    }
  }

  Map<String, dynamic> _validateBackup(String content) {
    if (utf8.encode(content).length > 8 * 1024 * 1024) {
      throw FormatException(tr('备份文件过大'));
    }
    final data = jsonDecode(content) as Map<String, dynamic>;
    if (data['schema'] != 1 || data['app'] != 'zhenguojian') {
      throw FormatException(tr('不支持的备份格式'));
    }
    final profiles = _readProfiles(data['profiles']);
    if (data.containsKey('themeMode') &&
        !_themeModes.contains(data['themeMode'])) {
      throw FormatException(tr('备份主题设置无效'));
    }
    if (data.containsKey('language') &&
        !_languages.contains(data['language'])) {
      throw FormatException(tr('备份语言设置无效'));
    }
    if (data.containsKey('followSystemColor') &&
            data['followSystemColor'] is! bool ||
        data.containsKey('themeColor') &&
            ThemeColor.byName(data['themeColor']) == null) {
      throw FormatException(tr('备份主题色设置无效'));
    }
    if (data.containsKey('blurCoversLaunch') &&
        !coverBlurLaunchModes.containsKey(data['blurCoversLaunch'])) {
      throw FormatException(tr('备份封面模糊设置无效'));
    }
    if (data.containsKey('tvDetailBlur') &&
        (data['tvDetailBlur'] is! num ||
            !(data['tvDetailBlur'] as num).isFinite ||
            (data['tvDetailBlur'] as num) < 0 ||
            (data['tvDetailBlur'] as num) > 80)) {
      throw FormatException(tr('备份电视详情虚化设置无效'));
    }
    if (data.containsKey('forceLogin') && data['forceLogin'] is! bool) {
      throw FormatException(tr('备份登录设置无效'));
    }
    if ({
      ..._backupFlagDefaults.keys,
      'blurCoversOnLaunch',
    }.any((key) => data.containsKey(key) && data[key] is! bool)) {
      throw FormatException(tr('备份设置无效'));
    }
    // 上限与 setSourceOrder 的 1000 对齐：主流接口 100+ 站时，
    // 100 的旧上限会让导出备份在自校验时直接失败。
    if (data['sourceSwitches'] case final Object switches) {
      if (switches is! Map ||
          switches.length > 1000 ||
          switches.entries.any(
            (entry) =>
                entry.key is! String ||
                !validSourceId(entry.key as String) ||
                entry.value is! bool,
          )) {
        throw FormatException(tr('备份站源设置无效'));
      }
    }
    if (data['sourceOrder'] case final Object order) {
      if (order is! List ||
          order.length > 1000 ||
          order.any((id) => id is! String || !validSourceId(id))) {
        throw FormatException(tr('备份站源顺序无效'));
      }
    }
    if (data['modules'] case final Object modules) {
      if (modules is! List ||
          modules.length > 1000 ||
          modules.any((id) => id is! String || !validSourceId(id))) {
        throw FormatException(tr('备份模块列表无效'));
      }
    }
    final libraries = data['libraries'] as Map;
    for (final profile in profiles) {
      final library = libraries[profile.id] as Map;
      final history = library['history'] as List,
          favorites = library['favorites'] as List;
      // 历史上限与实际保存上限一致：每模块 300、总量 900，
      // 301-900 条不能在导出自校验/恢复校验时被拒。
      if (history.length > _maxHistoryTotal || favorites.length > 20000) {
        throw FormatException(tr('备份记录过多'));
      }
      for (final row in history) {
        WatchEntry.fromJson(Map<String, dynamic>.from(row as Map));
      }
      for (final row in favorites) {
        Drama.fromJson(Map<String, dynamic>.from(row as Map));
      }
      final states = library['followStates'] as Map? ?? {};
      final favoriteIds = favorites.map((row) => (row as Map)['id']).toSet();
      if (states.length > 20000 ||
          states.keys.any((id) => id is! String || !favoriteIds.contains(id))) {
        throw FormatException(tr('备份追剧状态无效'));
      }
      for (final row in states.values) {
        FollowState.fromJson(Map<String, dynamic>.from(row as Map));
      }
      // 收藏时刻/删除墓碑（310 合并用，旧备份没有也合法）。
      if (library.containsKey('favoriteAt')) {
        final favoriteAt = library['favoriteAt'];
        if (favoriteAt is! Map ||
            favoriteAt.length > 20000 ||
            // favoriteAt 是合并辅助字段：指向已不在收藏里的
            // id 忽略即可（载入/导出时过滤），不拒整份备份。
            favoriteAt.entries.any(
              (entry) =>
                  entry.key is! String ||
                  entry.value is! int ||
                  (entry.value as int) <= 0,
            )) {
          throw FormatException(tr('备份收藏记录无效'));
        }
      }
      if (library.containsKey('tombstones')) {
        final tombstones = library['tombstones'];
        if (tombstones is! List ||
            tombstones.length > recordTombstoneMaxEntries) {
          throw FormatException(tr('备份删除记录无效'));
        }
        for (final row in tombstones) {
          RecordTombstone.fromJson(Map<String, dynamic>.from(row as Map));
        }
      }
      if (library['source'] is! String) {
        throw FormatException(tr('备份设置无效'));
      }
      if (library.containsKey('incognitoBrowse') &&
          !incognitoBrowseModes.containsKey(library['incognitoBrowse'])) {
        throw FormatException(tr('备份无痕浏览设置无效'));
      }
      if (library.containsKey('searchAggregate') &&
          library['searchAggregate'] is! bool) {
        throw FormatException(tr('备份搜索设置无效'));
      }
      PlaybackPreferences.fromJson(
        Map<String, dynamic>.from(library['playback'] as Map? ?? {}),
      );
      DownloadPreferences.fromJson(
        Map<String, dynamic>.from(library['downloadPreferences'] as Map? ?? {}),
      );
      final searches = library['recentSearches'] as List? ?? [];
      if (searches.length > _maxRecentSearches ||
          searches.any(
            (value) => value is! String || value.runes.length > _maxSearchRunes,
          )) {
        throw FormatException(tr('备份搜索记录无效'));
      }
      if (library.containsKey('music')) {
        final music = library['music'];
        if (music is! Map) {
          throw FormatException(tr('备份听歌记录无效'));
        }
        for (final entry in const {
          'scripts': 200,
          'playlists': 1000,
          'favorites': 20000,
        }.entries) {
          final rows = music[entry.key];
          if (rows != null &&
              (rows is! List ||
                  rows.length > entry.value ||
                  rows.any((row) => row is! Map))) {
            throw FormatException(tr('备份听歌记录无效'));
          }
        }
        if ((music['quality'] != null && music['quality'] is! String) ||
            (music['playMode'] != null && music['playMode'] is! String)) {
          throw FormatException(tr('备份听歌记录无效'));
        }
      }
      if (library.containsKey('dramaSkips')) {
        final skips = library['dramaSkips'];
        if (skips is! Map || skips.length > dramaSkipMaxEntries) {
          throw FormatException(tr('备份跳过片头片尾设置无效'));
        }
        for (final entry in skips.entries) {
          if (entry.key is! String ||
              (entry.key as String).isEmpty ||
              entry.value is! Map) {
            throw FormatException(tr('备份跳过片头片尾设置无效'));
          }
          final item = entry.value as Map;
          for (final field in const ['intro', 'outro']) {
            if (!item.containsKey(field)) continue;
            final value = item[field];
            if (value is! num ||
                !value.isFinite ||
                value < 0 ||
                value > dramaSkipMaxSeconds) {
              throw FormatException(tr('备份跳过片头片尾设置无效'));
            }
          }
        }
      }
    }
    return data;
  }

  Future<void> _installBackup(
    Map<String, dynamic> data, {
    bool preserveDisplayMode = false,
  }) async {
    final profiles = _readProfiles(data['profiles']);
    final previousProfileIds = [for (final profile in _profiles) profile.id];
    final libraries = data['libraries'] as Map;
    final contents = <String, Object?>{
      _settingsFile: {
        ..._settings,
        // 跨设备同步/迁移保留本机形态：手机备份带 phone，
        // 直接导入会把电视切成手机版（遥控焦点全失效）。
        'displayMode':
            preserveDisplayMode &&
                (_configurationError == null ||
                    _displayModes.contains(_settings['displayMode']))
            ? displayMode
            : _displayModes.contains(data['displayMode'])
            ? data['displayMode']
            : 'auto',
        if (data['themeMode'] case final String mode) 'themeMode': mode,
        if (data['language'] case final String language) 'language': language,
        if (ThemeColor.byName(data['themeColor']) case final color?)
          'themeColor': color.name,
        for (final key in _backupFlagDefaults.keys)
          if (data[key] case final bool value) key: value,
        if (data['sourceSwitches'] case final Map switches)
          'sourceSwitches': switches,
        if (data['sourceOrder'] case final List order) 'sourceOrder': order,
        if (data['blurCoversLaunch'] case final String mode)
          'blurCoversLaunch': mode
        else if (data['blurCoversOnLaunch'] case final bool launch)
          'blurCoversLaunch': launch ? 'all' : 'off',
        // 旧备份没有 tvDetailBlur 时保留本机值（..._settings 已带）。
        if (data['tvDetailBlur'] case final num blur)
          'tvDetailBlur': blur.toDouble().clamp(0, 80),
      },
      _usersFile: {
        'profiles': [for (final profile in profiles) profile.toJson()],
        'active': profiles.firstWhere((profile) => profile.admin).id,
        if (data['forceLogin'] case final bool force) 'forceLogin': force,
      },
    };
    for (final profile in profiles) {
      final library = libraries[profile.id] as Map;
      // 本机专有键恢复时不被覆盖：tmdbApiKey 不进备份、
      // followChecks 是本机检查进度、searchAggregate 本机
      // 已选过就保留本机（没选过才用备份里的，换机能带走）。
      final localSettings = await _readMap(
        _userFile(profile.id, 'settings'),
      ).catchError((Object _) => <String, Object?>{});
      final localChecks = await _readFile(
        _userFile(profile.id, 'followChecks'),
      ).catchError((Object _) => null);
      // 旧备份没有听歌数据：保留本机 music.json，不因恢复被删；
      // 新备份带 music 时以备份为准（换机带走歌单/收藏/音源）。
      final localMusic = library.containsKey('music')
          ? null
          : await _readFile(
              _userFile(profile.id, 'music'),
            ).catchError((Object _) => null);
      contents.addAll({
        _userFile(profile.id, 'history'): library['history'],
        _userFile(profile.id, 'favorites'): {
          'favorites': library['favorites'],
          'followStates': library['followStates'] ?? {},
          'favoriteAt': library['favoriteAt'] ?? {},
        },
        // 整包覆盖墓碑也以备份为准：旧备份没有墓碑就清空
        // 本机墓碑，不让旧墓碑把刚恢复的记录在合并时删掉。
        _userFile(profile.id, 'tombstones'): library['tombstones'] ?? [],
        _userFile(profile.id, 'followChecks'): localChecks is Map
            ? localChecks
            : const {},
        _userFile(profile.id, 'settings'): {
          'source': library['source'],
          if (library['incognitoBrowse'] case final String mode
              when incognitoBrowseModes.containsKey(mode))
            'incognitoBrowse': mode,
          if (localSettings['tmdbApiKey'] case final String key
              when key.isNotEmpty)
            'tmdbApiKey': key,
          if (localSettings['searchAggregate'] case final bool aggregate)
            'searchAggregate': aggregate
          else if (library['searchAggregate'] case final bool aggregate)
            'searchAggregate': aggregate,
          'playback': library['playback'] ?? {},
          'downloadPreferences': library['downloadPreferences'] ?? {},
          'recentSearches': library['recentSearches'] ?? [],
          'dramaSkips': _cleanDramaSkips(library['dramaSkips']),
        },
        if (library['music'] case final Map music)
          _userFile(profile.id, 'music'): _map(music)
        else if (localMusic is Map)
          _userFile(profile.id, 'music'): _map(localMusic),
      });
    }
    try {
      // 备份外未知文件尽量保留（未知记录文件、损坏隔离原件等）。
      files.preserveUnknownOnNextReplace = true;
      try {
        await files.replaceAll(contents);
      } finally {
        files.preserveUnknownOnNextReplace = false;
      }
    } catch (error) {
      DiaryService.add('[存储] 恢复备份落盘失败：$error');
      throw StateError(tr('未能保存，原有记录已保留；请检查存储空间和权限后重试'));
    }
    await _removeLegacy();
    await _initialize();
    // 同步/恢复覆盖记录后清详情缓存（305 P2-7）：旧缓存
    // 选集与新记录对不上，继续观看不能秒开旧数据。
    // replaceAll 保留未知文件，detailCache.json 不清会残留。
    await _clearDetailCache([
      ...previousProfileIds,
      for (final profile in profiles) profile.id,
    ]);
    _restoredModules = [
      if (data['modules'] case final List modules)
        ...modules.cast<String>().toSet(),
    ].take(1000).toList();
    await _persistRestoredModules().catchError(
      (Object error) => DiaryService.addThrottled(
        'restored-modules-persist',
        '[存储] 待补装模块清单持久化失败：$error',
      ),
    );
    if (_restoredModules.isNotEmpty) {
      // 用户主动恢复含模块的备份即视为启用模块：解除
      // transformed/configLoaded 门控，否则补装完仍被隐藏、
      // 记录也看不见。只开不开回，恢复无模块备份不关本机状态。
      await preferences.setBool('transformed', true);
      await preferences.setBool('configLoaded', true);
      _cachedSources = null;
    }
    _epoch++;
    _notify();
  }

  /// 恢复/合并备份：先给当前记录拍快照，安装中途失败自动
  /// 回滚到快照，原有记录不丢。快照拍不出来（如超上限）
  /// 时仍尝试，整包覆盖靠 replaceAll 暂存区保证落盘失败
  /// 时原目录不动。
  ///
  /// [mode] 默认整包覆盖（文件恢复/强制下载等显式路径）；
  /// 合并模式只合管理员的历史/收藏/墓碑（见
  /// mergeAdminRecords），本机用户、设置、听歌、其他用户
  /// 记录全部保留。[remoteConfigAddress] 是对方配置地址
  /// （扫码推送单独传）：本机为空才记下，不同保留本机；
  /// 这里只记地址不载入站点，载入由调用方走配置载入路径。
  /// 合并返回摘要，整包覆盖返回 null。
  Future<RecordMergeSummary?> importBackup(
    String content, {
    bool preserveDisplayMode = false,
    RecordImportMode mode = RecordImportMode.overwrite,
    String remoteConfigAddress = '',
  }) => _queueValue(() async {
    _requireAdmin();
    final data = validateBackup(content);
    final previousConfigAddress = vodConfigAddress;
    String? snapshot;
    try {
      // 快照带上当前待补装清单：回滚时清单一并还原，不被清掉。
      snapshot = await _exportBackup(modules: _restoredModules);
    } catch (error) {
      DiaryService.add('[存储] 恢复前快照失败，无回滚副本继续：$error');
    }
    try {
      if (mode == RecordImportMode.merge) {
        return await _mergeBackup(
          data,
          remoteConfigAddress: remoteConfigAddress,
        );
      }
      await _installBackup(data, preserveDisplayMode: preserveDisplayMode);
      return null;
    } catch (error) {
      // 合并可能已记下对方配置地址：回滚时一并还原。
      if (mode == RecordImportMode.merge &&
          vodConfigAddress != previousConfigAddress) {
        await setVodConfigAddress(
          previousConfigAddress,
        ).catchError((Object _) {});
      }
      if (snapshot != null) {
        try {
          await _installBackup(
            validateBackup(snapshot),
            preserveDisplayMode: preserveDisplayMode,
          );
          DiaryService.add('[存储] 恢复备份失败，已回滚到恢复前记录');
        } catch (rollbackError) {
          DiaryService.add('[存储] 恢复回滚也失败：$rollbackError');
        }
      }
      rethrow;
    }
  });

  /// 合并导入：只合管理员库。当前用户必须是管理员
  /// （_requireAdmin 已保证），内存里的记录就是管理员的。
  Future<RecordMergeSummary> _mergeBackup(
    Map<String, dynamic> data, {
    required String remoteConfigAddress,
  }) async {
    final remoteAdmin = _readProfiles(
      data['profiles'],
    ).firstWhere((profile) => profile.admin);
    final library = (data['libraries'] as Map)[remoteAdmin.id] as Map;
    final remoteFavorites = [
      for (final row in _rows(library['favorites'])) Drama.fromJson(row),
    ];
    final remoteStates = _map(library['followStates']);
    final remote = AdminRecords(
      history: [
        for (final row in _rows(library['history'])) WatchEntry.fromJson(row),
      ],
      favorites: remoteFavorites,
      followStates: {
        for (final drama in remoteFavorites)
          if (remoteStates[drama.id] is Map)
            drama.id: FollowState.fromJson(
              Map<String, dynamic>.from(remoteStates[drama.id] as Map),
            ),
      },
      favoriteAt: {
        for (final entry in _map(library['favoriteAt']).entries)
          if (entry.value is int) entry.key: entry.value as int,
      },
      tombstones: [
        for (final row in _rows(library['tombstones']))
          RecordTombstone.fromJson(row),
      ],
      vodConfigAddress: remoteConfigAddress,
    );
    final localAddress = vodConfigAddress;
    final merged = mergeAdminRecords(
      local: AdminRecords(
        history: _history.values.toList(),
        favorites: _favorites.values.toList(),
        followStates: Map.of(_followStates),
        favoriteAt: Map.of(_favoriteAt),
        tombstones: _tombstones.values.toList(),
        vodConfigAddress: localAddress,
      ),
      remote: remote,
      now: DateTime.now(),
    );
    // 落盘顺序：墓碑、历史、收藏。任一步失败由 importBackup
    // 快照回滚整包，不留半合并状态。
    await _saveTombstones({
      for (final tombstone in merged.tombstones) tombstone.key: tombstone,
    });
    await _saveHistory(merged.history);
    await _saveFavorites(
      {for (final drama in merged.favorites) drama.id: drama},
      merged.followStates,
      favoriteAt: merged.favoriteAt,
    );
    final configFromRemote =
        localAddress.isEmpty && merged.vodConfigAddress.isNotEmpty;
    if (configFromRemote) {
      await setVodConfigAddress(merged.vodConfigAddress);
    }
    // 对方模块清单并入待补装（不覆盖本机已有清单）：
    // 合并来的记录可能来自本机没装的模块，补装入口要露。
    final remoteModules = [
      if (data['modules'] case final List modules) ...modules.cast<String>(),
    ];
    if (remoteModules.isNotEmpty) {
      _restoredModules = {
        ..._restoredModules,
        ...remoteModules,
      }.take(1000).toList();
      await _persistRestoredModules().catchError(
        (Object error) => DiaryService.addThrottled(
          'restored-modules-persist',
          '[存储] 待补装模块清单持久化失败：$error',
        ),
      );
      await preferences.setBool('transformed', true);
      await preferences.setBool('configLoaded', true);
      _cachedSources = null;
    }
    await _clearDetailCache([_current]);
    // 合并不切用户、不递增 epoch：自动合并（WebDAV 冲突）
    // 时排队中的播放保存不被误杀。
    _notify();
    return RecordMergeSummary(
      history: merged.history.length,
      favorites: merged.favorites.length,
      tombstones: merged.tombstones.length,
      vodConfigAddress: merged.vodConfigAddress,
      configFromRemote: configFromRemote,
    );
  }

  Future<LocalProfile?> _originalAdmin() async {
    Object? records;
    try {
      final users = await files.read(_usersFile);
      if (users is Map) records = users['profiles'];
    } catch (error) {
      DiaryService.addThrottled(
        'original-admin-read',
        '[存储] 读取原管理员配置失败，改走旧存储兜底：$error',
      );
    }
    if (records == null) {
      try {
        final raw = preferences.getString(LocalSnapshot.storageKey);
        final values = raw == null
            ? null
            : (jsonDecode(raw) as Map)['values'] as Map;
        records = jsonDecode(
          (values?['profiles'] as String?) ??
              preferences.getString('profiles') ??
              '[]',
        );
      } catch (error) {
        DiaryService.addThrottled(
          'original-admin-legacy',
          '[存储] 旧存储里的原管理员配置无法解析：$error',
        );
      }
    }
    for (final row in _list(records)) {
      if (row is Map && row['admin'] == true) {
        try {
          return LocalProfile.fromJson(Map<String, dynamic>.from(row));
        } catch (error) {
          DiaryService.addThrottled(
            'original-admin-profile',
            '[存储] 原管理员记录无法解析：$error',
          );
        }
      }
    }
    return null;
  }

  /// 是否是「导出原始配置」生成的 recovery 文件（不是普通备份）。
  static bool isRecoveryData(String content) {
    try {
      final data = jsonDecode(content);
      return data is Map &&
          data['app'] == 'zhenguojian' &&
          data['recovery'] == true;
    } catch (_) {
      return false;
    }
  }

  /// 导入原始配置 recovery：只接受本应用导出格式，路径白名单
  /// 防目录穿越，users.json/settings.json 必须可解析且用户
  /// 配置合法；管理员密码校验与备份恢复同口径。保留本机
  /// displayMode，未知文件尽量保留。校验不过明确报错，
  /// 不把损坏原件原样写回去再次锁死。
  Future<void> _recoverRawData(String content, {required String pin}) async {
    if (utf8.encode(content).length > 16 * 1024 * 1024) {
      throw FormatException(tr('原始配置文件过大，无法直接恢复'));
    }
    final decoded = jsonDecode(content);
    final rawFiles = decoded is Map ? decoded['files'] : null;
    if (rawFiles is! Map || rawFiles.isEmpty) {
      throw FormatException(tr('这份原始配置没有可恢复的记录文件，只能人工取证排查，不能直接恢复'));
    }
    if (rawFiles.length > 500) {
      throw FormatException(tr('原始配置文件过多，无法直接恢复'));
    }
    final pathPattern = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_./-]*$');
    final contents = <String, String>{};
    var total = 0;
    for (final entry in rawFiles.entries) {
      final name = entry.key;
      final value = entry.value;
      if (name is! String ||
          value is! String ||
          !pathPattern.hasMatch(name) ||
          name.contains('..') ||
          name.split('/').length > 4 ||
          name.endsWith('.tmp')) {
        throw FormatException(tr('原始配置含不安全的文件路径，已拒绝恢复'));
      }
      total += utf8.encode(value).length;
      if (total > 16 * 1024 * 1024) {
        throw FormatException(tr('原始配置文件过大，无法直接恢复'));
      }
      contents[name] = value;
    }
    final usersRaw = contents[_usersFile];
    if (usersRaw == null) {
      throw FormatException(tr('这份原始配置缺用户配置（users.json），只能人工取证排查，不能直接恢复'));
    }
    final List<LocalProfile> profiles;
    try {
      final users = jsonDecode(usersRaw);
      if (users is! Map) throw const FormatException('users');
      profiles = _readProfiles(users['profiles']);
    } catch (_) {
      throw FormatException(tr('原始配置里的用户配置已损坏，无法直接恢复；请改用普通备份恢复，这份文件只可人工取证'));
    }
    // settings.json 损坏就不要写回去：启动会再次隔离并可能
    // 丢设置；明确报错让用户改用普通备份。
    final settingsRaw = contents[_settingsFile];
    if (settingsRaw != null) {
      try {
        final settings = jsonDecode(settingsRaw);
        if (settings is! Map) throw const FormatException('settings');
        // 保留本机显示形态（本机 settings 已损坏读不到时，
        // 不拿 auto 覆盖原始配置里的形态）。
        if (_displayModes.contains(_settings['displayMode'])) {
          contents[_settingsFile] = jsonEncode({
            ...Map<String, Object?>.from(settings),
            'displayMode': displayMode,
          });
        }
      } catch (_) {
        throw FormatException(tr('原始配置里的 settings.json 已损坏，无法直接恢复；请改用普通备份恢复'));
      }
    }
    final originalAdmin = await _originalAdmin();
    final recoveryAdmin = profiles.firstWhere((profile) => profile.admin);
    final verifier = originalAdmin?.protected == true
        ? originalAdmin!
        : recoveryAdmin;
    if (!verifier.protected) {
      throw StateError(tr('无法验证管理员身份，请使用包含管理员密码的备份恢复'));
    }
    await _checkPin(verifier, pin);
    try {
      await files.replaceAllRaw(contents, preserveUnknown: true);
    } catch (error) {
      DiaryService.add('[存储] 原始配置恢复落盘失败：$error');
      throw StateError(tr('未能保存，原有记录已保留；请检查存储空间和权限后重试'));
    }
    await _removeLegacy();
    await _initialize();
    await _clearDetailCache();
    _epoch++;
    _notify();
  }

  Future<void> recoverBackup(String content, {required String pin}) =>
      _queue(() async {
        if (_configurationError == null) throw StateError(tr('请从设置中恢复备份'));
        if (isRecoveryData(content)) {
          await _recoverRawData(content, pin: pin);
          return;
        }
        final data = validateBackup(content);
        final originalAdmin = await _originalAdmin();
        final backupAdmin = _readProfiles(
          data['profiles'],
        ).firstWhere((profile) => profile.admin);
        final verifier = originalAdmin?.protected == true
            ? originalAdmin!
            : backupAdmin;
        if (!verifier.protected) {
          throw StateError(tr('无法验证管理员身份，请使用包含管理员密码的备份恢复'));
        }
        await _checkPin(verifier, pin);
        // 损坏恢复保留本机显示形态：备份来自手机也不能把
        // 电视切成手机版（遥控焦点失效）。
        await _installBackup(data, preserveDisplayMode: true);
      });

  Future<String> exportRecoveryData() async {
    if (_configurationError == null) throw StateError(tr('请从设置中导出备份'));
    return jsonEncode({
      'app': 'zhenguojian',
      'recovery': true,
      'values': {
        for (final key in preferences.getKeys())
          if (LocalSnapshot.legacy(key)) key: preferences.get(key),
      },
      'files': await files.dump(),
    });
  }

  Future<void> reload() => _queue(() async {
    final previousProfiles = _configurationError == null
        ? jsonEncode(_profiles)
        : null;
    final previousId = _current;
    final previousLocked = locked;
    await preferences.reload();
    await _initialize();
    if (_configurationError == null &&
        previousProfiles == jsonEncode(_profiles) &&
        previousId == _current) {
      _locked = previousLocked;
    } else {
      _epoch++;
    }
    _notify();
  });

  Future<void> _queue(Future<void> Function() action) =>
      _queueValue<void>(action);

  Future<T> _queueValue<T>(Future<T> Function() action) {
    final result = _writes.catchError((Object _) {}).then<T>((_) {
      if (_erased) return null as T;
      return action();
    });
    _writes = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  @override
  void dispose() {
    _disposed = true;
    _appConfig.dispose();
    super.dispose();
  }
}
