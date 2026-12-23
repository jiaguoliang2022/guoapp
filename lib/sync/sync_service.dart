import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../app_language.dart';
import '../diary_service.dart';
import '../local_store.dart';
import 'record_merge.dart';
import 'sync_envelope.dart';
import 'webdav_client.dart';

/// WebDAV 密码保管抽象：默认系统凭据库（Android KeyStore /
/// iOS·macOS Keychain / Windows DPAPI / Linux libsecret），
/// 测试注入内存实现。密码不进偏好明文、不进备份、不进日志。
abstract interface class SyncPasswordStore {
  Future<String?> read();
  Future<void> write(String password);
  Future<void> delete();
}

class SecureSyncPasswordStore implements SyncPasswordStore {
  const SecureSyncPasswordStore();

  static const _key = 'sync.webdav.password';
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(resetOnError: false),
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );
  static const _timeout = Duration(seconds: 5);

  @override
  Future<String?> read() => _storage.read(key: _key).timeout(_timeout);

  @override
  Future<void> write(String password) =>
      _storage.write(key: _key, value: password).timeout(_timeout);

  @override
  Future<void> delete() => _storage.delete(key: _key).timeout(_timeout);
}

enum SyncOutcome {
  uploaded,
  downloaded,

  /// 两边都改过：已自动按剧合并并回传云端，不用用户选边。
  merged,
  upToDate,
  conflict,
  skipped,
  failed,
}

/// WebDAV 自动同步服务（Jordan 拍板口径）：
/// - 启动拉取、退出/切后台上传，失败不阻塞、状态可见；
/// - 云端与本机都带时间戳+设备标识，裁决见 [decideSync]：
///   本地较新不被旧云端覆盖，云端较新且本机未改才恢复，
///   两边都改自动按剧合并（历史取新/收藏并集/墓碑删）
///   并回传云端；合并或回传再失败才保留冲突入口；
/// - 手动上传/下载兜底；全端同步码/借力引擎不加回。
class SyncService extends ChangeNotifier {
  SyncService({
    this._passwordStore = const SecureSyncPasswordStore(),
    SyncTransport Function(Uri fileUri, String username, String password)?
    transportFactory,
  }) : _transportFactory =
           transportFactory ??
           ((uri, username, password) => WebDavSyncTransport(
             fileUri: uri,
             username: username,
             password: password,
           ));

  static final SyncService instance = SyncService();

  static const _urlKey = 'sync.webdav.url';
  static const _usernameKey = 'sync.webdav.username';
  static const _autoKey = 'sync.webdav.auto';
  static const _deviceIdKey = 'sync.deviceId';
  static const _baseUpdatedAtKey = 'sync.baseUpdatedAt';
  // 上次同步时云端信封的内容指纹（并发同时间戳裁决用）。
  static const _baseHashKey = 'sync.baseHash';
  // 上次同步后本机导出的指纹（判本机是否改过；恢复时本机
  // 专有键保留会让它与云端指纹不同，故分开记）。
  static const _baseLocalHashKey = 'sync.baseLocalHash';
  static const _lastSyncAtKey = 'sync.lastSyncAt';

  final SyncPasswordStore _passwordStore;
  final SyncTransport Function(Uri, String, String) _transportFactory;

  LocalStore? _store;
  Future<List<String>> Function()? _moduleIds;
  String _url = '';
  String _username = '';
  bool _hasPassword = false;
  bool _auto = true;
  bool _busy = false;
  bool _loaded = false;
  bool _startupPullDone = false;
  bool _startupPullBlocked = false;
  String _status = '';
  SyncEnvelope? _pendingConflict;
  bool _remoteCorrupt = false;
  // 配置代次：保存/清除配置即递增。在途同步完成时若代次
  // 已变，不回写基准（基准属于已被清/换掉的旧配置）。
  int _configGeneration = 0;
  int _activeGeneration = 0;
  Completer<void>? _cancelSignal;

  bool get configured =>
      _url.isNotEmpty && _username.isNotEmpty && _hasPassword;
  bool get autoSync => _auto;
  bool get busy => _busy;
  String get url => _url;
  String get username => _username;
  String get status => _status;
  bool get hasPendingConflict => _pendingConflict != null;
  SyncEnvelope? get pendingConflict => _pendingConflict;

  /// 最近一次拉取发现云端文件损坏/格式不支持：界面据此
  /// 提示用覆盖上传自救（不先解码云端文件）。
  bool get remoteCorrupt => _remoteCorrupt;

  DateTime? get lastSyncAt {
    final millis = _store?.preferences.getInt(_lastSyncAtKey);
    return millis == null ? null : DateTime.fromMillisecondsSinceEpoch(millis);
  }

  /// app 层接线：store 就绪后调用一次。只读配置不联网，
  /// 拉取由调用方在启动后 unawaited 触发，不阻塞首屏。
  Future<void> attach(
    LocalStore store, {
    required Future<List<String>> Function() moduleIds,
  }) async {
    _store = store;
    _moduleIds = moduleIds;
    if (_loaded) return;
    _loaded = true;
    // 启动时锁定/非管理员跳过了拉取：解锁或切回管理员后补拉一次。
    store.addListener(() {
      if (!_startupPullBlocked || _startupPullDone || _busy) return;
      if (!configured || !_auto) return;
      if (store.locked || !store.profile.admin) return;
      unawaited(pullOnStartup());
    });
    final preferences = store.preferences;
    _url = preferences.getString(_urlKey) ?? '';
    _username = preferences.getString(_usernameKey) ?? '';
    _auto = preferences.getBool(_autoKey) ?? true;
    try {
      _hasPassword = (await _passwordStore.read())?.isNotEmpty ?? false;
    } catch (error) {
      // 凭据库不可用（Linux 无 libsecret 等）：按未配置处理，
      // 设置页重新保存时会把错误报给用户，不挡启动。
      DiaryService.add('[同步] 读取 WebDAV 密码失败：$error');
      _hasPassword = false;
    }
    _status = configured ? tr('已配置，等待同步') : tr('未配置 WebDAV');
    notifyListeners();
  }

  String get _deviceId {
    final preferences = _store!.preferences;
    var id = preferences.getString(_deviceIdKey) ?? '';
    if (id.isEmpty) {
      final random = Random.secure();
      id = List.generate(
        16,
        (_) => '0123456789abcdef'[random.nextInt(16)],
      ).join();
      unawaited(preferences.setString(_deviceIdKey, id));
    }
    return id;
  }

  String get _deviceName {
    final host = Platform.localHostname.trim();
    if (host.isNotEmpty) return host;
    return switch (Platform.operatingSystem) {
      'android' => tr('安卓设备'),
      'ios' => 'iPhone/iPad',
      'windows' => 'Windows',
      'macos' => 'Mac',
      'linux' => 'Linux',
      _ => tr('糖果设备'),
    };
  }

  /// 保存配置。密码为空表示不修改已存密码（界面不回显密码），
  /// 但地址或账号变了时不许拿旧密码去试新服务器：必须重填。
  /// 保存后顺带测一次连通（GET，404 也算通），失败把错误抛给界面，
  /// 配置本身已落盘，用户改对密码再保存即可。
  /// 同步进行中不许改配置（busy 守卫），免得在途同步把基准
  /// 回写到新配置头上。
  Future<void> saveConfig({
    required String url,
    required String username,
    required String password,
  }) async {
    if (_busy) throw StateError(tr('同步进行中，请稍后再改配置'));
    final store = _requireStore();
    final fileUri = WebDavSyncTransport.resolveFileUri(url);
    final cleanUsername = username.trim();
    if (cleanUsername.isEmpty) throw StateError(tr('请填写 WebDAV 账号'));
    final sameTarget =
        _url.isNotEmpty &&
        cleanUsername == _username &&
        WebDavSyncTransport.resolveFileUri(_url) == fileUri;
    if (password.isEmpty && _hasPassword && _url.isNotEmpty && !sameTarget) {
      throw StateError(tr('地址或账号已变更，请重新填写密码'));
    }
    if (password.isEmpty && !_hasPassword) {
      throw StateError(tr('请填写 WebDAV 密码'));
    }
    _busy = true;
    _configGeneration++;
    notifyListeners();
    try {
      if (password.isNotEmpty) {
        await _passwordStore.write(password);
        _hasPassword = true;
      }
      _url = url.trim();
      _username = cleanUsername;
      await store.preferences.setString(_urlKey, _url);
      await store.preferences.setString(_usernameKey, _username);
      // 换了服务器/账号：旧基准作废，下次同步重新裁决，
      // 避免拿旧云端的时间戳判断新云端。原样重存保留基准，
      // 不然下次同步会误报冲突。
      if (!sameTarget) {
        await store.preferences.remove(_baseUpdatedAtKey);
        await store.preferences.remove(_baseHashKey);
        await store.preferences.remove(_baseLocalHashKey);
      }
      _pendingConflict = null;
      _remoteCorrupt = false;
      _setStatus(tr('配置已保存，正在测试连接'));
      try {
        await (await _transport(fileUri)).fetch();
      } catch (error) {
        _setStatus(tr('连接测试失败：{0}', [error]));
        rethrow;
      }
      _setStatus(tr('连接正常'));
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> clearConfig() async {
    if (_busy) throw StateError(tr('同步进行中，请稍后再改配置'));
    final store = _requireStore();
    _busy = true;
    _configGeneration++;
    notifyListeners();
    try {
      _url = '';
      _username = '';
      _hasPassword = false;
      _pendingConflict = null;
      _remoteCorrupt = false;
      await _passwordStore.delete().catchError((Object _) {});
      for (final key in const [
        _urlKey,
        _usernameKey,
        _baseUpdatedAtKey,
        _baseHashKey,
        _baseLocalHashKey,
        _lastSyncAtKey,
      ]) {
        await store.preferences.remove(key);
      }
      _setStatus(tr('未配置 WebDAV'));
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> setAutoSync(bool enabled) async {
    _auto = enabled;
    await _requireStore().preferences.setBool(_autoKey, enabled);
    notifyListeners();
  }

  /// 启动拉取：云端较新且本机未改才恢复；本机较新则顺手上传；
  /// 冲突保留本机并提示。任何失败只记状态，不阻塞启动。
  Future<SyncOutcome> pullOnStartup() async {
    if (!configured || !_auto) return SyncOutcome.skipped;
    final outcome = await _guarded(() => _syncOnce(manual: false));
    // 锁定跳过不算完成，等解锁监听补拉；其余结果本会话不再重复拉。
    if (outcome == SyncOutcome.skipped) {
      _startupPullBlocked = true;
    } else {
      _startupPullDone = true;
      _startupPullBlocked = false;
    }
    return outcome;
  }

  /// 退出/切后台上传：本机没改过直接跳过（指纹比对），
  /// 云端已被别的设备改过则报冲突而不是覆盖。
  /// [deadline] 给退出流程限时：到时取消在途请求（中止
  /// 连接）而不是放任它写到一半被进程带走留半截文件。
  Future<SyncOutcome> pushOnBackground({Duration? deadline}) async {
    if (!configured || !_auto) return SyncOutcome.skipped;
    final work = _guarded(() => _syncOnce(manual: false, uploadOnly: true));
    if (deadline == null) return work;
    final outcome = await work.timeout(
      deadline,
      onTimeout: () {
        cancelInFlight();
        return SyncOutcome.skipped;
      },
    );
    if (outcome == SyncOutcome.skipped && _busy) {
      // 等取消真正落地再返回，退出流程不会在 PUT 半截时
      // 就把进程带走；再给一小段宽限，超了也不挡退出。
      await work.timeout(
        const Duration(seconds: 2),
        onTimeout: () => SyncOutcome.skipped,
      );
    }
    return outcome;
  }

  /// 取消在途同步请求（退出超时调用）。
  void cancelInFlight() {
    final signal = _cancelSignal;
    if (signal != null && !signal.isCompleted) signal.complete();
  }

  /// 手动立即同步（拉+推裁决，与启动同口径）。
  Future<SyncOutcome> syncNow() => _guarded(() => _syncOnce(manual: true));

  /// 手动强制上传：界面已向用户确认覆盖云端时调用。
  /// 云端文件损坏/格式不支持时不先解码卡死：解不出来就
  /// 直接覆盖上传自救（网络/鉴权错误仍如实报错，不盲写）。
  Future<SyncOutcome> forceUpload() => _guarded(() async {
    final store = _requireStore();
    _requireAdminUnlocked(store);
    ({SyncEnvelope envelope, String? etag})? remote;
    var corrupt = false;
    try {
      remote = await _fetchRemote();
    } on FormatException {
      corrupt = true;
    }
    await _upload(
      store,
      remote: remote?.envelope,
      // 强制覆盖不带条件写：用户已确认以本机为准。
      conditional: false,
    );
    _pendingConflict = null;
    _remoteCorrupt = false;
    _setStatus(corrupt ? tr('云端文件损坏，已覆盖上传') : tr('已上传到云端'));
    return SyncOutcome.uploaded;
  });

  /// 手动强制下载：界面已确认替换本机时调用，恢复失败自动回滚。
  Future<SyncOutcome> forceDownload() => _guarded(() async {
    final store = _requireStore();
    _requireAdminUnlocked(store);
    final remote = await _fetchRemote();
    if (remote == null) throw StateError(tr('云端还没有同步数据'));
    await _applyRemote(store, remote.envelope);
    _pendingConflict = null;
    _setStatus(tr('已从云端恢复'));
    return SyncOutcome.downloaded;
  });

  /// 冲突裁决：用云端覆盖本机（恢复失败回滚），或保留本机上传。
  Future<SyncOutcome> resolveConflict({required bool useRemote}) =>
      useRemote ? forceDownload() : forceUpload();

  Future<SyncOutcome> _syncOnce({
    required bool manual,
    bool uploadOnly = false,
  }) async {
    final store = _requireStore();
    if (!configured) throw StateError(tr('未配置 WebDAV'));
    if (store.locked || !store.profile.admin) {
      _setStatus(tr('当前用户锁定或非管理员，已跳过同步'));
      return SyncOutcome.skipped;
    }
    final preferences = store.preferences;
    final baseUpdatedAt = preferences.getInt(_baseUpdatedAtKey) ?? 0;
    final baseHash = preferences.getString(_baseHashKey) ?? '';
    // 旧版只有 baseHash（本机导出指纹）：本机是否改过先拿
    // 它比，下次成功同步起两个指纹分开记。
    final baseLocalHash = preferences.getString(_baseLocalHashKey) ?? baseHash;
    final payload = await store.exportBackup(modules: await _modules());
    final localHash = syncPayloadHash(payload);
    final localChanged = baseLocalHash.isEmpty
        ? !backupPayloadIsEmpty(payload)
        : localHash != baseLocalHash;
    if (uploadOnly && !localChanged && baseUpdatedAt > 0) {
      return SyncOutcome.upToDate;
    }
    final fetched = await _fetchRemote();
    final remote = fetched?.envelope;
    final decision = decideSync(
      baseUpdatedAt: baseUpdatedAt,
      localChanged: localChanged,
      remote: remote,
      baseHash: baseHash,
      localHash: localHash,
    );
    switch (decision) {
      case SyncDecision.upToDate:
        // 内容已一致但基准没记全（旧版/并发同内容）：补记，
        // 下次同时间戳异指纹才判得出冲突。
        if (remote != null) {
          await _rememberBase(
            store,
            remote.updatedAt,
            localHash: localHash,
            remoteHash: remote.fingerprint,
          );
        }
        _setStatus(tr('已是最新'));
        return SyncOutcome.upToDate;
      case SyncDecision.upload:
        try {
          await _upload(
            store,
            remote: remote,
            payload: payload,
            etag: fetched?.etag,
            remoteKnown: true,
          );
        } on SyncPreconditionFailed {
          // 拉取后、写入前云端被别的设备改了（ETag 条件写
          // 拦下覆盖）：重新拉一份自动合并再回传，不覆盖。
          final latest = await _fetchRemote();
          if (latest == null) rethrow;
          DiaryService.add('[同步] 条件写被拒（云端已更新），自动合并');
          return _mergeRemoteAndUpload(
            store,
            latest.envelope,
            etag: latest.etag,
          );
        }
        _pendingConflict = null;
        _setStatus(tr('已上传到云端'));
        return SyncOutcome.uploaded;
      case SyncDecision.download:
        if (uploadOnly) {
          // 切后台不恢复数据（用户可能正用着），下次启动拉取。
          _setStatus(tr('云端有新数据，下次启动自动恢复'));
          return SyncOutcome.skipped;
        }
        await _applyRemote(store, remote!);
        _pendingConflict = null;
        _setStatus(tr('已从云端恢复（{0}）', [remote.deviceName]));
        return SyncOutcome.downloaded;
      case SyncDecision.conflict:
        // 两边都改过：自动按剧合并管理员记录并回传，
        // 不再让用户选边丢一份。合并/回传失败才留冲突入口。
        DiaryService.add('[同步] 两边都改过，自动合并');
        return _mergeRemoteAndUpload(store, remote!, etag: fetched?.etag);
    }
  }

  Future<List<String>> _modules() async {
    try {
      return await _moduleIds?.call() ?? const [];
    } catch (error) {
      // 模块清单读不到就明确报错停同步：静默空清单会让其他
      // 设备恢复后以为没有模块要补装，清单被空覆盖丢失。
      throw StateError(tr('无法读取已安装模块清单，已停止同步（避免空清单覆盖云端）：{0}', [error]));
    }
  }

  Future<SyncTransport> _transport([Uri? fileUri]) async {
    final password = await _passwordStore.read();
    if (password == null || password.isEmpty) {
      throw StateError(tr('WebDAV 密码未保存，请重新填写'));
    }
    return _transportFactory(
      fileUri ?? WebDavSyncTransport.resolveFileUri(_url),
      _username,
      password,
    );
  }

  Future<({SyncEnvelope envelope, String? etag})?> _fetchRemote() async {
    final data = await (await _transport()).fetch(
      cancelSignal: _cancelSignal?.future,
    );
    if (data == null) {
      _remoteCorrupt = false;
      return null;
    }
    try {
      final envelope = SyncEnvelope.decode(data.content);
      _remoteCorrupt = false;
      return (envelope: envelope, etag: data.etag);
    } on FormatException {
      // 云端文件损坏：标记出来，界面给覆盖上传自救入口；
      // 错误照抛，自动同步不盲目覆盖。
      _remoteCorrupt = true;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> _upload(
    LocalStore store, {
    required SyncEnvelope? remote,
    String? payload,
    String? etag,
    bool remoteKnown = false,
    bool conditional = true,
  }) async {
    final content =
        payload ?? await store.exportBackup(modules: await _modules());
    final now = DateTime.now().millisecondsSinceEpoch;
    final base = store.preferences.getInt(_baseUpdatedAtKey) ?? 0;
    final updatedAt = [now, base + 1, (remote?.updatedAt ?? 0) + 1].reduce(max);
    final envelope = SyncEnvelope(
      updatedAt: updatedAt,
      deviceId: _deviceId,
      deviceName: _deviceName,
      payload: content,
    );
    await (await _transport()).store(
      envelope.encode(),
      // 条件写：云端在拉取后被改过就 412 拒绝覆盖；
      // 服务器不支持 ETag 时 etag 为空，退化为指纹裁决。
      ifMatch: conditional ? etag : null,
      createOnly: conditional && remoteKnown && remote == null,
      cancelSignal: _cancelSignal?.future,
    );
    final hash = syncPayloadHash(content);
    await _rememberBase(store, updatedAt, localHash: hash, remoteHash: hash);
  }

  /// 冲突自动合并：云端管理员记录与本机按剧合并后回传。
  /// 回传仍带 ETag 条件写；回传瞬间云端又被改（412）或
  /// 合并失败时，退回旧冲突入口（云端副本落盘、用户选边），
  /// 不盲目覆盖、也不丢数据。
  Future<SyncOutcome> _mergeRemoteAndUpload(
    LocalStore store,
    SyncEnvelope remote, {
    String? etag,
  }) async {
    try {
      store.validateBackup(remote.payload);
      await store.importBackup(
        remote.payload,
        preserveDisplayMode: true,
        mode: RecordImportMode.merge,
      );
      await _upload(store, remote: remote, etag: etag, remoteKnown: true);
    } catch (error) {
      _pendingConflict = remote;
      await _saveConflictCopy(store, remote);
      _setStatus(
        tr('同步冲突：本机与云端（{0}）都改过，自动合并未完成，已保留本机，请在设置里选择', [remote.deviceName]),
      );
      DiaryService.add('[同步] 自动合并未完成，保留冲突入口：$error');
      return SyncOutcome.conflict;
    }
    _pendingConflict = null;
    _setStatus(tr('已自动合并本机与云端（{0}）记录并上传', [remote.deviceName]));
    return SyncOutcome.merged;
  }

  Future<void> _applyRemote(LocalStore store, SyncEnvelope remote) async {
    // validateBackup 在 importBackup 内先行，安装失败自动回滚。
    store.validateBackup(remote.payload);
    // 云同步跨设备：保留本机显示形态，手机备份不能把电视切成手机版。
    await store.importBackup(remote.payload, preserveDisplayMode: true);
    // 恢复后本机导出指纹可能与云端载荷不完全一致（归一化、
    // 本机专有键保留）：本机基准记实际导出，云端基准记
    // 信封指纹，两个分开，下次才不会误判改过/冲突。
    String localHash;
    try {
      localHash = syncPayloadHash(
        await store.exportBackup(modules: await _modules()),
      );
    } catch (_) {
      localHash = syncPayloadHash(remote.payload);
    }
    await _rememberBase(
      store,
      remote.updatedAt,
      localHash: localHash,
      remoteHash: remote.fingerprint,
    );
  }

  Future<void> _rememberBase(
    LocalStore store,
    int updatedAt, {
    required String localHash,
    required String remoteHash,
  }) async {
    // 配置在同步途中被清/换（代次变了）：基准属于旧配置，
    // 不回写，免得新配置拿旧基准裁决。
    if (_activeGeneration != _configGeneration) return;
    await store.preferences.setInt(_baseUpdatedAtKey, updatedAt);
    await store.preferences.setString(_baseHashKey, remoteHash);
    await store.preferences.setString(_baseLocalHashKey, localHash);
    await store.preferences.setInt(
      _lastSyncAtKey,
      DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// 冲突时把云端副本落盘留底（support 目录，store 旁），
  /// 用户选"用云端"前数据不丢；落盘失败不挡冲突提示。
  Future<void> _saveConflictCopy(LocalStore store, SyncEnvelope remote) async {
    try {
      if (!store.files.root.isAbsolute) return;
      final directory = store.files.root.parent;
      final file = File(
        '${directory.path}/sync-conflict-${remote.updatedAt}.json',
      );
      await file.writeAsString(remote.encode(), flush: true);
      // 只留最新一份冲突副本，旧的清掉防堆积。
      await for (final entity in directory.list()) {
        if (entity is File &&
            entity.path != file.path &&
            entity.path.contains('/sync-conflict-') &&
            entity.path.endsWith('.json')) {
          await entity.delete().catchError((Object _) => entity);
        }
      }
    } catch (error) {
      DiaryService.add('[同步] 冲突副本落盘失败：$error');
    }
  }

  Future<SyncOutcome> _guarded(Future<SyncOutcome> Function() work) async {
    if (_busy) return SyncOutcome.skipped;
    _busy = true;
    _activeGeneration = _configGeneration;
    _cancelSignal = Completer<void>();
    notifyListeners();
    try {
      return await work();
    } on SyncCancelled {
      _setStatus(tr('同步已取消'));
      return SyncOutcome.skipped;
    } catch (error) {
      // 失败不阻塞：只记状态。error 里不含密码（客户端不拼凭据）。
      _setStatus(
        _remoteCorrupt
            ? tr('云端同步文件损坏，可在设置里用「云端文件损坏时覆盖上传」自救')
            : tr('同步失败：{0}', [error]),
      );
      DiaryService.add('[同步] 失败：$error');
      return SyncOutcome.failed;
    } finally {
      _busy = false;
      _cancelSignal = null;
      notifyListeners();
    }
  }

  void _setStatus(String status) {
    _status = status;
    notifyListeners();
  }

  LocalStore _requireStore() {
    final store = _store;
    if (store == null) throw StateError(tr('同步服务尚未就绪'));
    return store;
  }

  void _requireAdminUnlocked(LocalStore store) {
    if (store.locked || !store.profile.admin) {
      throw StateError(tr('需要管理员且未锁定才能同步'));
    }
  }
}
