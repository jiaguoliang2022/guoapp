import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'app_language.dart';
import 'image_cache_budget.dart';
import 'models.dart';
import 'danmaku_models.dart';
import 'detail_cache.dart';
import 'review_models.dart';
import 'background_downloads.dart';
import 'local_loopback.dart';
import 'local_store.dart';
import 'ranking_models.dart';
import 'cover_decoder.dart';
import 'catalog_updates.dart';
import 'download_collections.dart';
import 'mihomo.dart';
import 'resource_settings.dart';
import 'diary_service.dart';
import 'android_spiders.dart';
import 'app_update.dart';
import 'source_account.dart';
import 'slider_captcha_solver.dart';
import 'source_modules.dart';
import 'tmdb.dart';

typedef _NativeRequest = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _DartRequest = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _NativeFree = Void Function(Pointer<Utf8>);
typedef _DartFree = void Function(Pointer<Utf8>);
typedef _NativeSymbols = ({
  DynamicLibrary library,
  _DartRequest request,
  _DartFree free,
});

final _hex32Pattern = RegExp(r'^[0-9a-f]{32}$');

_NativeSymbols? _nativeSymbols;

DynamicLibrary _openNativeLibrary() {
  if (Platform.isAndroid) {
    return DynamicLibrary.open('libduanju_core.so');
  }
  if (Platform.isLinux) {
    final bundled = path.join(
      path.dirname(Platform.resolvedExecutable),
      'lib',
      'libduanju_core.so',
    );
    return DynamicLibrary.open(
      File(bundled).existsSync() ? bundled : 'libduanju_core.so',
    );
  }
  if (Platform.isWindows) {
    return DynamicLibrary.open(
      path.join(path.dirname(Platform.resolvedExecutable), 'duanju_core.dll'),
    );
  }
  if (Platform.isIOS || Platform.isMacOS) {
    return DynamicLibrary.process();
  }
  throw UnsupportedError(tr('当前支持 Android、iOS、Windows、macOS 和 Linux'));
}

_NativeSymbols _resolveNativeSymbols() {
  final cached = _nativeSymbols;
  if (cached != null) return cached;
  final library = _openNativeLibrary();
  final request = library.lookupFunction<_NativeRequest, _DartRequest>(
    'DuanjuRequest',
  );
  final free = library.lookupFunction<_NativeFree, _DartFree>(
    'DuanjuFree',
    isLeaf: true,
  );
  return _nativeSymbols = (library: library, request: request, free: free);
}

String _nativeRequest(String body) {
  final symbols = _resolveNativeSymbols();
  final input = body.toNativeUtf8();
  Pointer<Utf8> output = nullptr;
  try {
    output = symbols.request(input);
    if (output == nullptr) {
      throw StateError(tr('本地核心没有返回结果'));
    }
    return output.toDartString();
  } finally {
    malloc.free(input);
    if (output != nullptr) {
      symbols.free(output);
    }
  }
}

Map<String, dynamic> _stringMap(Object? value) => value is Map<String, dynamic>
    ? value
    : Map<String, dynamic>.from(value as Map);

abstract final class _NativeWorkers {
  static const _maxIdle = 8;

  /// worker 总量封顶：此前并发请求多少就 spawn 多少
  /// isolate，卡死在 FFI 里的 worker 不回收、调用方超时
  /// 后新请求继续 spawn，低内存设备上叠加到被杀。超限
  /// 排队等空闲 worker，调用方超时口径不变。
  static const _maxWorkers = 16;
  static final _idle = <SendPort>[];
  static final _waiters = <Completer<SendPort>>[];
  static var _total = 0;
  static final _pending = <int, (Completer<Map<String, dynamic>>, SendPort)>{};
  static ReceivePort? _inbox;
  static var _nextId = 0;

  static SendPort _ensureInbox() {
    final existing = _inbox;
    if (existing != null) return existing.sendPort;
    final port = _inbox = ReceivePort();
    port.listen((message) {
      final (id, result, error, stack) =
          message as (int, Map<String, dynamic>?, Object?, StackTrace?);
      final entry = _pending.remove(id);
      if (entry == null) return;
      final (completer, worker) = entry;
      if (_waiters.isNotEmpty) {
        _waiters.removeAt(0).complete(worker);
      } else if (_idle.length < _maxIdle) {
        _idle.add(worker);
      } else {
        _total--;
        worker.send(null);
      }
      if (error != null) {
        completer.completeError(error, stack);
      } else {
        completer.complete(result!);
      }
    });
    return port.sendPort;
  }

  static Future<SendPort> _acquire() async {
    if (_idle.isNotEmpty) return _idle.removeLast();
    if (_total < _maxWorkers) {
      _total++;
      try {
        return await _spawn();
      } catch (_) {
        _total--;
        rethrow;
      }
    }
    // 等待队列封顶+超时摘除：慢站占满 worker 时不无限排队假死。
    if (_waiters.length >= 64) {
      throw AppFailure(tr('站源忙，请稍后再试'));
    }
    final waiter = Completer<SendPort>();
    _waiters.add(waiter);
    return waiter.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () {
        _waiters.remove(waiter);
        throw AppFailure(tr('站源忙，请稍后再试'));
      },
    );
  }

  static Future<Map<String, dynamic>> request(String body) async {
    final inbox = _ensureInbox();
    final worker = await _acquire();
    final id = ++_nextId;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = (completer, worker);
    worker.send((id, body, inbox));
    return completer.future;
  }

  static Future<SendPort> _spawn() async {
    final ready = ReceivePort();
    await Isolate.spawn(_serve, ready.sendPort);
    return await ready.first as SendPort;
  }

  static void _serve(SendPort ready) {
    final requests = ReceivePort();
    ready.send(requests.sendPort);
    requests.listen((message) {
      if (message == null) return requests.close();
      final (id, body, reply) = message as (int, String, SendPort);
      try {
        reply.send((
          id,
          jsonDecode(_nativeRequest(body)) as Map<String, dynamic>,
          null,
          null,
        ));
      } catch (error, stack) {
        try {
          reply.send((id, null, error, stack));
        } catch (_) {
          reply.send((id, null, RemoteError('$error', '$stack'), stack));
        }
      }
    });
  }
}

class AppFailure implements Exception {
  AppFailure(this.message, {this.code = '', this.retryAt});

  factory AppFailure.fromNative(Map<String, dynamic> response) {
    final retryAt = response['retryAt'];
    return AppFailure(
      response['error'] as String? ?? tr('读取失败，请重试'),
      code: response['code'] as String? ?? '',
      retryAt: retryAt is String ? DateTime.tryParse(retryAt) : null,
    );
  }

  final DateTime? retryAt;
  final String message;
  final String code;
  @override
  String toString() => message;
}

class CoverAsset {
  const CoverAsset.file(this.path) : bytes = null;
  const CoverAsset.memory(this.bytes) : path = null;
  final String? path;
  final Uint8List? bytes;
}

/// TMDB 封面响应上限：海报正常几百 KB，8MB 足够；
/// 超限按封面不可用处理，不把异常大响应整包读进内存。
const tmdbCoverMaxBytes = 8 * 1024 * 1024;

/// 带上限收集响应字节：累计超 [maxBytes] 立即抛
/// [AppFailure]（与封面不可用同口径），不继续读。
@visibleForTesting
Future<List<int>> collectCoverBytesLimited(
  Stream<List<int>> stream, {
  int maxBytes = tmdbCoverMaxBytes,
}) async {
  final bytes = <int>[];
  await for (final chunk in stream) {
    if (bytes.length + chunk.length > maxBytes) {
      throw AppFailure(tr('海报暂不可用'));
    }
    bytes.addAll(chunk);
  }
  return bytes;
}

/// 内置模块（红果）热更新检查结论。310 前只回版本号/空串，
/// 手动检查分不清「已最新」与「检查失败」；现在状态、当前/
/// 通道版本、失败原因、上次检查时间一并回，设置页直接展示。
enum BundledModuleUpdateStatus {
  updated,
  latest,
  failed,
  rolledBack,
  skipped,
  never,
}

class BundledModuleUpdateResult {
  const BundledModuleUpdateResult({
    this.status = BundledModuleUpdateStatus.never,
    this.currentVersion = '',
    this.latestVersion = '',
    this.message = '',
    this.checkedAt,
  });

  factory BundledModuleUpdateResult.fromJson(Map<String, dynamic> json) {
    final status = switch (json['status'] as String? ?? '') {
      'updated' => BundledModuleUpdateStatus.updated,
      'latest' => BundledModuleUpdateStatus.latest,
      'failed' => BundledModuleUpdateStatus.failed,
      'rolled_back' => BundledModuleUpdateStatus.rolledBack,
      'skipped' => BundledModuleUpdateStatus.skipped,
      _ =>
        json['updated'] == true
            ? BundledModuleUpdateStatus.updated
            : BundledModuleUpdateStatus.never,
    };
    final checkedAt = json['checkedAt'] as String? ?? '';
    return BundledModuleUpdateResult(
      status: status,
      currentVersion:
          json['currentVersion'] as String? ?? json['version'] as String? ?? '',
      latestVersion: json['latestVersion'] as String? ?? '',
      message: json['message'] as String? ?? '',
      checkedAt: checkedAt.isEmpty
          ? null
          : DateTime.tryParse(checkedAt)?.toLocal(),
    );
  }

  final BundledModuleUpdateStatus status;
  final String currentVersion;
  final String latestVersion;
  final String message;
  final DateTime? checkedAt;

  bool get failed =>
      status == BundledModuleUpdateStatus.failed ||
      status == BundledModuleUpdateStatus.rolledBack;
}

abstract class AppRepository {
  Future<void> syncIncognito(String mode, {bool clear = false}) async {}
  Future<void> resetNetwork() async {}

  Future<void> recordVideoDiagnostic(
    String message, {
    String source = '',
  }) async {
    DiaryService.add('[Video] $message');
  }

  Future<ResourceSettings> resourceSettings() async => const ResourceSettings();
  Future<ResourceSettings> saveResourceSettings(
    ResourceSettings settings,
  ) async => throw AppFailure(tr('当前环境不支持资源设置'));

  Future<MihomoStatus> mihomoStatus() async => const MihomoStatus();
  Future<MihomoStatus> mihomoAction(
    String action, {
    Map<String, dynamic> input = const {},
  }) async => throw AppFailure(tr('当前环境不支持代理内核'));
  Future<List<MihomoGroup>> mihomoGroups() async => const [];
  Future<String> mihomoLocalConfig() async => '';
  Future<String> mihomoSubscriptionUrl() async => '';
  final catalogUpdates = CatalogUpdates();
  final _downloadListeners = <VoidCallback>[];
  void addDownloadListener(VoidCallback listener) =>
      _downloadListeners.add(listener);
  void removeDownloadListener(VoidCallback listener) =>
      _downloadListeners.remove(listener);
  void notifyDownloadsChanged() {
    for (final listener in List.of(_downloadListeners)) {
      listener();
    }
  }

  /// 是否 Python 爬虫站源：调用按需串行、预载只备下一集
  /// （对齐 FongMi 单实例调用方式），模块/红果不受影响。
  bool isPythonSpiderSource(String source) => false;

  Future<void> cancelPreload() async {}
  Future<PlaybackPlan?> preload(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool online = false,
    int distance = 1,
  }) async => null;
  Future<List<CastDevice>> castDevices() async =>
      throw AppFailure(tr('当前环境不支持投屏'));
  Future<void> castPlay(
    CastDevice device,
    Drama drama,
    Episode episode, {
    int quality = 0,
    double position = 0,
  }) async => throw AppFailure(tr('当前环境不支持投屏'));
  Future<CastStatus> castStatus() async => throw AppFailure(tr('当前环境不支持投屏'));
  Future<void> castControl(String command, {double position = 0}) async {}
  Future<void> cancelDanmaku() async {}
  Future<DanmakuPage> danmaku(
    PlaybackPlan plan, {
    required int startMs,
    required int durationMs,
  }) async => throw AppFailure(tr('当前环境不支持弹幕'));

  /// 整剧剧评（游标分页）；无评论能力的站源如实报错，
  /// 详情页据 SourceSite.reviews 隐藏入口，不挂空白页。
  Future<DramaReviewPage> reviews(Drama drama, {String cursor = ''}) async =>
      throw AppFailure(tr('当前片源没有提供评论数据'));
  Future<void> cancelCatalog() async {}
  Future<void> cancelSuggestions() async {}
  Future<void> cancelRecommendations() async {}
  Future<Drama?> supplementMetadata(Drama drama) async => null;
  Future<List<DramaSeason>> seasons(Drama drama) async => const [];
  Future<Drama> followCheck(Drama drama, {bool force = false}) async =>
      (await detail(drama)).drama;
  Future<List<DramaSeason>> followSeasons(
    Drama drama, {
    bool force = false,
  }) async => seasons(drama);
  Future<CatalogPage> recommendations(
    String source,
    String genre, {
    bool more = false,
    bool force = false,
  }) async => throw AppFailure(tr('当前环境不支持推荐'));
  Future<List<RankingBoard>> rankingBoards() async => const [];
  Future<RankingPage> rankings(
    RankingBoard board, {
    int page = 1,
    bool force = false,
  }) async => throw AppFailure(tr('当前环境不支持榜单'));
  Future<List<CatalogCategory>> categories(
    String source, {
    bool force = false,
  }) async => [CatalogCategory.all];
  bool get supportsSourceManagement => false;
  Future<List<SourceModule>> modules() async => const [];
  Future<ModuleStore> moduleIndex({String url = ''}) async =>
      throw AppFailure(tr('当前环境不支持模块商店'));
  Future<SourceModule> prepareModule({
    String file = '',
    String url = '',
    String indexed = '',
    bool bundled = false,
  }) async => throw AppFailure(tr('当前环境不支持安装模块'));
  Future<List<CatvodSite>> catvodSites({
    String url = '',
    String text = '',
  }) async => throw AppFailure(tr('当前环境不支持载入影视接口'));
  Future<SourceModule> prepareCatvod(CatvodSite site) async =>
      throw AppFailure(tr('当前环境不支持载入影视接口'));

  /// 检查已装爬虫更新（订阅配置+代码哈希）；force 跳过 24 小时节流。
  Future<List<Map<String, dynamic>>> catvodRefresh({
    String id = '',
    bool force = false,
  }) async => const [];

  /// 落雪音源脚本：初始化并返回 {id, info, sources}。
  Future<Map<String, dynamic>> lxInit(String script) async =>
      throw AppFailure(tr('当前环境不支持落雪音源'));

  /// 调用音源脚本解析 musicUrl/lyric/pic，返回脚本原始结果。
  Future<Object?> lxRequest({
    required String scriptId,
    String script = '',
    required String source,
    required String action,
    required Map<String, Object?> info,
  }) async => throw AppFailure(tr('当前环境不支持落雪音源'));
  Future<String> installModule(String token) async =>
      throw AppFailure(tr('当前环境不支持安装模块'));
  Future<void> uninstallModule(String id) async =>
      throw AppFailure(tr('当前环境不支持卸载模块'));
  Future<BundledModuleUpdateResult> updateBundledModules() async =>
      BundledModuleUpdateResult(
        status: BundledModuleUpdateStatus.skipped,
        message: tr('当前环境不支持检查红果模块更新'),
      );
  Future<BundledModuleUpdateResult> bundledModuleUpdateStatus() async =>
      const BundledModuleUpdateResult();
  Future<ModuleCode> moduleCode(String id) async =>
      throw AppFailure(tr('当前环境不支持导出模块'));
  Future<List<int>> modulePackageBytes(String token) async =>
      throw AppFailure(tr('当前环境不支持下载模块'));
  Map<String, int> missingSourceDownloads() => const {};
  Future<List<String>> suggestions(String source, String query) async =>
      const [];
  Future<Map<String, dynamic>> storage() async => {};
  Future<String> downloadDirectory() async =>
      (await storage())['directory'] as String? ?? '';
  Future<({String path, String reason})> moveDownloads(
    String directory,
  ) async => throw AppFailure(tr('当前环境不支持迁移'));
  Future<int> workLease(String id, String command) async => 0;
  Future<int> cacheBytes() async => 0;
  Future<void> clearCache() async => throw AppFailure(tr('当前环境不支持清理缓存'));
  Future<List<String>> deleteAllData() async =>
      throw AppFailure(tr('当前环境不支持删除数据'));
  bool get supportsDownloads => false;
  Future<List<DownloadJob>> downloads() async => [];
  Future<int> enqueueDownloads(
    DramaDetail detail,
    List<Episode> episodes, {
    int quality = 0,
  }) async => throw AppFailure(tr('当前环境不支持下载'));
  Future<void> controlDownloads(String command, {String id = ''}) async {}
  Future<DownloadConversion> beginConversion(String id) async =>
      throw AppFailure(tr('当前环境不支持处理下载'));
  Future<void> finishConversion(
    String id,
    String result, {
    int durationMs = 0,
    int quality = 0,
  }) async {}
  Future<int> cacheDownloadDanmaku(String id, {int durationMs = 0}) async =>
      throw AppFailure(tr('当前环境不支持缓存弹幕'));
  Future<DownloadBatchResult> controlDownloadBatch(
    String command,
    List<String> ids,
  ) async {
    final completed = <String>[], failures = <String, String>{};
    for (final id in ids.toSet()) {
      try {
        await controlDownloads(command, id: id);
        completed.add(id);
      } catch (error) {
        failures[id] = error.toString();
      }
    }
    return DownloadBatchResult(completed: completed, failures: failures);
  }

  Future<int> updateDownloadCollection(
    DramaDetail detail,
    List<Episode> episodes, {
    int quality = 0,
  }) => enqueueDownloads(detail, episodes, quality: quality);
  Future<PlaybackPlan?> localPlayback(Drama drama, Episode episode) async =>
      null;
  Future<PlaybackPlan> resolveOnline(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) => resolve(drama, episode, quality: quality);
  Future<AppUpdate?> checkUpdate(String version) async => null;
  Future<String> resolveUpdateDownload(String url) async => url;
  Future<bool> sourceDevices(String source, {bool register = false}) async =>
      true;
  Future<SourceAccount> sourceAccount(String source) async =>
      const SourceAccount();
  Future<SliderCaptcha> sourceAccountCaptcha(String source) async =>
      throw AppFailure(tr('当前版本不支持登录此站源'));
  Future<SourceAccount> sourceAccountLogin(
    String source,
    Map<String, Object?> payload,
  ) async => throw AppFailure(tr('当前版本不支持登录此站源'));
  Future<SourceAccount> sourceAccountLogout(String source) async =>
      const SourceAccount();

  Future<String> installId() async => '';
  Future<SourceAccount> ensureGuestSourceAccount(String source) async =>
      sourceAccount(source);
  Future<void> initialize();
  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
    String lane = '',
    bool force = false,
  });
  Future<CatalogPage> cached(String source, {String category = ''});
  Future<CoverAsset> cover(Drama drama, {bool force = false});
  bool coverCached(Drama drama) => false;
  String? knownCover(Drama drama) => null;
  CoverAsset? cachedCover(Drama drama) => null;
  void forgetCover(Drama drama) {}
  Future<DramaDetail> detail(Drama drama);

  /// 后台详情（继续观看预取/SWR 刷新）：不抢 resolve。
  /// Python 站降为 backgroundKeep 串行优先级；Go 站源
  /// （含 PC）串行限流 1 路且前台 resolve 在途时让路。
  /// 默认实现走前台详情，替身仓储不用改。
  Future<DramaDetail> detailBackground(Drama drama) => detail(drama);
  Future<PlaybackPlan> resolve(Drama drama, Episode episode, {int quality = 0});
  Future<PlaybackPlan> fallback(PlaybackPlan current);
  Future<void> cancelPlayback();
  Future<void> release(String session);
}

class NativeRepository extends AppRepository {
  static final _coverDecoder = CoverDecoder();
  static final _coverPaths = <String, String>{};
  static final _memoryCovers = <String, Uint8List>{};

  /// 内存封面预算：按设备总内存分档（见 image_cache_budget），
  /// 默认历史高档，启动探到内存后 applyImageCacheBudget 收紧/
  /// 放宽并立即淘汰超额。单张超限不驻留（照常返回）。
  static var _memoryCoverBudget = ImageCacheBudget.high.memoryCoverBytes;
  static var _memoryCoverEntries = ImageCacheBudget.high.memoryCoverEntries;
  static var _memoryCoverBytes = 0;

  static void applyImageCacheBudget(ImageCacheBudget budget) {
    _memoryCoverBudget = budget.memoryCoverBytes;
    _memoryCoverEntries = budget.memoryCoverEntries;
    while (_memoryCovers.length > _memoryCoverEntries ||
        _memoryCoverBytes > _memoryCoverBudget) {
      final oldest = _memoryCovers.remove(_memoryCovers.keys.first);
      if (oldest == null) break;
      _memoryCoverBytes -= oldest.length;
    }
  }

  static void _clearMemoryCovers() {
    _memoryCovers.clear();
    _memoryCoverBytes = 0;
  }

  static final _coverInflight = <String, Future<CoverAsset>>{};
  NativeRepository({this.background = false, this.nativeRequest}) {
    _androidSpiders.proxyUrlResolver = _sniffProxyUrl;
    _androidSpiders.isolatedProcessProvider = () =>
        access?.spiderIsolatedProcess ?? false;
  }
  final bool background;
  @visibleForTesting
  final Future<Map<String, dynamic>> Function(String body)? nativeRequest;
  LocalStore? access;

  /// Python 爬虫站点（安卓/PC 内置引擎，iOS 明确报错跳过）。
  final _androidSpiders = AndroidSpiderService();

  List<SourceSite> _nativeSources = const [];
  List<SourceSite> _moduleSources = const [];
  final _readOwner = DateTime.now().microsecondsSinceEpoch.toString();
  int _readSequence = 0;
  final _activeReads = <String, int>{};
  final _inflightReads =
      <String, ({String input, Future<Map<String, dynamic>> future})>{};
  bool _initialized = false;

  void _adminPermission() {
    if (access != null && (access!.locked || !access!.profile.admin)) {
      throw AppFailure(tr('仅管理员可修改本机资源设置'));
    }
  }

  @override
  Future<ResourceSettings> resourceSettings() async {
    _adminPermission();
    return ResourceSettings.fromJson(
      await _call({'action': 'resourceSettings'}),
    );
  }

  @override
  Future<ResourceSettings> saveResourceSettings(
    ResourceSettings settings,
  ) async {
    _adminPermission();
    return ResourceSettings.fromJson(
      await _call({
        'action': 'saveResourceSettings',
        'settings': settings.toJson(),
      }),
    );
  }

  @override
  Future<MihomoStatus> mihomoStatus() async {
    _adminPermission();
    return MihomoStatus.fromJson(await _call({'action': 'mihomoStatus'}));
  }

  @override
  Future<MihomoStatus> mihomoAction(
    String action, {
    Map<String, dynamic> input = const {},
  }) async {
    _adminPermission();
    return MihomoStatus.fromJson(await _call({'action': action, ...input}));
  }

  @override
  Future<List<MihomoGroup>> mihomoGroups() async {
    _adminPermission();
    final data = await _call({'action': 'mihomoGroups'});
    return [
      for (final item in data['items'] as List? ?? const [])
        if (item is Map) MihomoGroup.fromJson(Map<String, dynamic>.from(item)),
    ];
  }

  @override
  Future<String> mihomoLocalConfig() async {
    _adminPermission();
    final data = await _call({'action': 'mihomoLocalConfig'});
    return data['text'] as String? ?? '';
  }

  /// 订阅地址完整值只给管理员编辑弹窗预填（状态只回主机名）：
  /// 弹窗恒空时打开直接保存会覆盖清空已有订阅。
  @override
  Future<String> mihomoSubscriptionUrl() async {
    _adminPermission();
    final data = await _call({'action': 'mihomoSubscriptionUrl'});
    return data['text'] as String? ?? '';
  }

  /// scope 哈希：分类/查询/genre 可能是中文或超长文本，session 只允许
  /// ASCII 且总长 ≤128（Go validNativeRead），拼哈希区分不同请求，
  /// 同站不同页/分类/查询不再互相取消；完全相同的请求仍同 scope，
  /// 后发取消先发（去重/超车语义不变）。FNV-1a 32 位 + 长度前缀。
  static String _scopeHash(String value) {
    var hash = 0x811c9dc5;
    for (final unit in value.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return '${value.length}-${hash.toRadixString(16).padLeft(8, '0')}';
  }

  Future<Map<String, dynamic>> _read(String scope, Map<String, dynamic> input) {
    // 换站源时首页/预取/板块常并发发完全相同的目录请求：
    // 以前同 scope 后发在原生层取消先发，先发拿到
    // context canceled 显示空态要点重试。相同请求改为
    // 共享同一在途结果；参数不同的同 scope 仍后发超车。
    final key = jsonEncode(input);
    final inflight = _inflightReads[scope];
    if (inflight != null && inflight.input == key) return inflight.future;
    final sequence = ++_readSequence;
    _activeReads[scope] = sequence;
    late final Future<Map<String, dynamic>> future;
    future = () async {
      try {
        return await _call({
          ...input,
          'session': '$_readOwner:$scope',
          'sequence': sequence,
        });
      } finally {
        if (_activeReads[scope] == sequence) _activeReads.remove(scope);
        if (_inflightReads[scope]?.future == future) {
          _inflightReads.remove(scope);
        }
      }
    }();
    _inflightReads[scope] = (input: key, future: future);
    return future;
  }

  Future<void> _cancelReads(String prefix) async {
    final reads = _activeReads.entries
        .where((entry) => entry.key.startsWith(prefix))
        .toList();
    await Future.wait(
      reads.map((entry) async {
        try {
          await _call({
            'action': 'cancelRead',
            'session': '$_readOwner:${entry.key}',
            'sequence': entry.value,
          });
        } catch (_) {}
      }),
    );
  }

  @override
  Future<void> cancelDanmaku() => _cancelReads('danmaku');

  @override
  bool isPythonSpiderSource(String source) =>
      _androidSpiders.isAndroidSource(source);

  @override
  Future<void> cancelPreload() async {
    // Python 站排队中的预载取链一并取消：切集时旧集预载
    // 不占同实例串行队列堵新集解析（正在跑的不强杀）。
    _androidSpiders.cancelQueuedPreload();
    await _cancelReads('preload');
  }

  @override
  Future<PlaybackPlan?> preload(
    Drama drama,
    Episode episode, {
    int quality = 0,
    bool online = false,
    int distance = 1,
  }) async {
    if (_androidSpiders.isAndroidSource(drama.source)) {
      // Python 站预载只备下一集（distance=1）：远集逐集取链
      // 会让同一爬虫实例在播放头几秒内连续跑 playerContent
      // 并叠多路预取，真机闪退。会话层已封顶深度，这里再
      // 兜底拦截任何远集预载请求，不进爬虫实例。
      if (distance > 1) return null;
      _authorize(drama.source);
      return _proxySpiderPlan(
        drama,
        await _androidSpiders.resolve(drama, episode, preload: true),
        distance: distance,
      );
    }
    return PlaybackPlan.fromJson(
      await _read('preload', {
        'action': 'preload',
        'drama': drama.toJson(),
        'chapter': episode.raw,
        'index': episode.number,
        'quality': quality,
        // 距当前集距离：Go 预取按距离分预算（近深远浅）。
        'distance': distance,
        'force': online || access?.canDownload == false,
      }),
    );
  }

  @override
  Future<DanmakuPage> danmaku(
    PlaybackPlan plan, {
    required int startMs,
    required int durationMs,
  }) async {
    if (!plan.hasDanmaku) {
      throw AppFailure(tr('本集暂不支持弹幕'));
    }
    return DanmakuPage.fromJson(
      await _read('danmaku', {
        'action': 'danmaku',
        'playbackSession': plan.session,
        'startMs': startMs,
        'durationMs': durationMs,
      }),
      episodeId: plan.danmakuId,
      startMs: startMs,
      durationMs: durationMs,
    );
  }

  @override
  Future<DramaReviewPage> reviews(Drama drama, {String cursor = ''}) async {
    _authorize(drama.source, browse: true);
    if (_androidSpiders.isAndroidSource(drama.source)) {
      throw AppFailure(tr('当前片源没有提供评论数据'));
    }
    final result = await _read('reviews-${_scopeHash(drama.id)}', {
      'action': 'reviews',
      'drama': drama.toJson(),
      'cursor': cursor,
    });
    return DramaReviewPage.fromJson(result);
  }

  @override
  Future<List<CastDevice>> castDevices() async {
    final result = await _call({'action': 'cast', 'command': 'discover'});
    return [
      for (final row in (result['items'] as List? ?? []).whereType<Map>())
        (id: row['id'] as String? ?? '', name: row['name'] as String? ?? ''),
    ];
  }

  @override
  Future<void> castPlay(
    CastDevice device,
    Drama drama,
    Episode episode, {
    int quality = 0,
    double position = 0,
  }) async {
    if (_androidSpiders.isAndroidSource(drama.source)) {
      throw AppFailure(tr('爬虫站源内容暂不支持投屏'));
    }
    await _call({
      'action': 'cast',
      'command': 'play',
      'device': device.id,
      'drama': drama.toJson(),
      'chapter': episode.raw,
      'index': episode.number,
      'quality': quality,
      'startMs': (position * 1000).round(),
    });
  }

  @override
  Future<CastStatus> castStatus() async {
    final result = await _call({'action': 'cast', 'command': 'status'});
    return (
      state: result['state'] as String? ?? 'stopped',
      position: intValue(result['positionMs']) / 1000,
      duration: intValue(result['durationMs']) / 1000,
    );
  }

  @override
  Future<void> castControl(String command, {double position = 0}) async {
    await _call({
      'action': 'cast',
      'command': command,
      'startMs': (position * 1000).round(),
    });
  }

  @override
  Future<void> cancelCatalog() => _cancelReads('catalog-');
  @override
  Future<void> cancelSuggestions() => _cancelReads('suggestions');
  @override
  Future<void> cancelRecommendations() => _cancelReads('recommendations-');

  @override
  Future<CatalogPage> recommendations(
    String source,
    String genre, {
    bool more = false,
    bool force = false,
  }) async {
    _authorize(source, browse: true);
    if (_androidSpiders.isAndroidSource(source)) {
      return _androidSpiders.recommendations(source, more: more, force: force);
    }
    // first/more 分开：刷一刷续批与首页推荐首批同站同 genre 并发时
    // 不互相取消；同类重复请求仍同 scope 超车。
    final result = await _read(
      'recommendations-$source-${_scopeHash(genre)}-${more ? 'more' : 'first'}',
      {
        'action': 'recommendations',
        'source': source,
        'category': genre,
        'command': more ? 'more' : '',
        'force': force,
      },
    );
    _ingestCoverPaths(result['coverPaths']);
    return CatalogPage.fromJson(result);
  }

  @override
  Future<Drama?> supplementMetadata(Drama drama) async {
    if (!SourceSite.byId(drama.source).metadata) return null;
    final result = await _read('metadata', {
      'action': 'metadata',
      'drama': drama.toJson(),
    });
    return Drama.fromJson(Map<String, dynamic>.from(result['drama'] as Map));
  }

  @override
  Future<Drama> followCheck(Drama drama, {bool force = false}) async {
    _authorize(drama.source);
    if (_androidSpiders.isAndroidSource(drama.source)) {
      return (await _androidSpiders.detail(drama)).drama;
    }
    final result = await _call({
      'action': 'followCheck',
      'drama': drama.toJson(),
      if (force) 'force': true,
    });
    return Drama.fromJson(Map<String, dynamic>.from(result['drama'] as Map));
  }

  @override
  Future<List<DramaSeason>> followSeasons(
    Drama drama, {
    bool force = false,
  }) async {
    _authorize(drama.source);
    if (_androidSpiders.isAndroidSource(drama.source)) return const [];
    final result = await _call({
      'action': 'followSeasons',
      'drama': drama.toJson(),
      if (force) 'force': true,
    });
    return [
      for (final row in result['items'] as List? ?? const [])
        DramaSeason.fromJson(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  bool get supportsSourceManagement => true;

  @override
  Future<List<RankingBoard>> rankingBoards() async {
    if (access != null && !access!.locked && !access!.canBrowse) {
      return const [];
    }
    final result = await _call({'action': 'rankingBoards'});
    return [
          for (final row in result['items'] as List? ?? [])
            RankingBoard.fromJson(Map<String, dynamic>.from(row as Map)),
        ]
        .where(
          (board) =>
              SourceSite.isAvailable(board.source) &&
              (access?.allowsSource(board.source) ?? true),
        )
        .toList();
  }

  @override
  Future<RankingPage> rankings(
    RankingBoard board, {
    int page = 1,
    bool force = false,
  }) async {
    _authorize(board.source, browse: true);
    final result = await _call({
      'action': 'rankings',
      'board': board.id,
      'page': page,
      'force': force,
    });
    _ingestCoverPaths(result['coverPaths']);
    return RankingPage.fromJson(result);
  }

  void _authorize(String source, {bool download = false, bool browse = false}) {
    // code=source_guard 标记守卫类别：播放 catch 的需登录
    // 下线提示不得改写守卫错误（口径以守卫为准）。
    if (!SourceSite.isAvailable(source)) {
      throw AppFailure(tr('当前版本不包含此站源'), code: 'source_guard');
    }
    if (access == null) return;
    if (access!.locked ||
        !access!.allowsSource(source) ||
        download && !access!.canDownload ||
        browse && !access!.canBrowse) {
      throw AppFailure(tr('当前用户没有此操作权限'), code: 'source_guard');
    }
  }

  void _downloadPermission() {
    if (access != null && (access!.locked || !access!.canDownload)) {
      throw AppFailure(tr('当前用户仅支持在线观看'));
    }
  }

  @override
  Future<List<String>> suggestions(String source, String query) async {
    _authorize(source, browse: true);
    final List<String> items;
    if (_androidSpiders.isAndroidSource(source)) {
      items = await _androidSpiders.suggestions(source, query);
    } else {
      final result = await _read('suggestions', {
        'action': 'suggestions',
        'source': source,
        'query': query,
      });
      items = (result['items'] as List? ?? []).whereType<String>().toList();
    }
    // 联想统一去空去重限 10，两条路一致。
    final seen = <String>{};
    return [
      for (final item in items)
        if (item.trim().isNotEmpty && seen.add(item.trim())) item.trim(),
    ].take(10).toList();
  }

  @override
  Future<String> downloadDirectory() async {
    _downloadPermission();
    return (await _call({'action': 'downloadDirectory'}))['directory']
            as String? ??
        '';
  }

  @override
  Future<Map<String, dynamic>> storage() async {
    _downloadPermission();
    return _call({'action': 'storage'});
  }

  @override
  Future<({String path, String reason})> moveDownloads(String directory) async {
    _downloadPermission();
    if (access != null && !access!.profile.admin) {
      throw AppFailure(tr('仅管理员可更改下载目录'));
    }
    await BackgroundDownloads.ensureStarted();
    await workLease('storage', 'start');
    try {
      final result = await _call({
        'action': 'moveDownloads',
        'directory': directory,
      });
      notifyDownloadsChanged();
      return (
        path: result['leftover'] as String? ?? '',
        reason: result['leftoverReason'] as String? ?? '',
      );
    } finally {
      await workLease('storage', 'end');
    }
  }

  @override
  Future<int> workLease(String id, String command) async => intValue(
    (await _call({
      'action': 'workLease',
      'jobId': id,
      'command': command,
    }))['count'],
  );

  @override
  Future<int> cacheBytes() async =>
      intValue((await _call({'action': 'cache'}))['bytes']);

  @override
  Future<void> clearCache() async {
    // 顺序（305 P2-7）：先清详情缓存（本机文件、可靠），
    // 再清原生缓存目录；此前原生先抛错时详情缓存没清，
    // 用户以为清完继续观看仍秒开旧选集。
    final store = access;
    if (store != null) {
      await DetailCacheStore.clearAll(store.files, [
        for (final profile in store.profiles) profile.id,
      ]);
    }
    await _call({'action': 'clearCache'});
    _coverPaths.clear();
    _clearMemoryCovers();
  }

  /// 系统低内存告警时释放封面内存缓存（磁盘缓存保留，
  /// 重新显示时走磁盘不重下），先于 LMK 杀进程自救。
  static void releaseMemoryCovers() => _clearMemoryCovers();

  @override
  Future<void> syncIncognito(String mode, {bool clear = false}) async {
    if (clear) _clearMemoryCovers();
    await _call({'action': 'setIncognito', 'incognito': mode, 'clear': clear});
  }

  @override
  Future<void> resetNetwork() async {
    if (!_initialized) return;
    await _call({'action': 'resetNetwork'});
  }

  @override
  Future<List<String>> deleteAllData() async {
    if (access != null && !access!.profile.admin) {
      throw AppFailure(tr('仅管理员可删除全部数据'));
    }
    await workLease('storage', 'start');
    try {
      final result = await _call({'action': 'deleteAllData'});
      await _androidSpiders.clear();
      _publishSources();
      notifyDownloadsChanged();
      return [
        for (final item in result['leftover'] as List? ?? const []) '$item',
      ];
    } catch (_) {
      await workLease('storage', 'end');
      rethrow;
    }
  }

  int _playbackSequence = DateTime.now().microsecondsSinceEpoch;
  (String, List<DownloadJob>) _downloadCache = ('', const []);
  List<DownloadJob> _visibleDownloads = const [];

  @override
  Future<AppUpdate?> checkUpdate(String version) async {
    final result = await _call({'action': 'checkUpdate', 'version': version});
    // notes/publishedAt 等新字段宽容解析，旧核心/旧清单缺失不崩。
    return result['available'] == true ? AppUpdate.fromJson(result) : null;
  }

  @override
  Future<String> resolveUpdateDownload(String url) async {
    final result = await _call({'action': 'resolveUpdateDownload', 'url': url});
    return result['url'] as String;
  }

  @override
  @override
  Future<bool> sourceDevices(String source, {bool register = false}) async =>
      (await _call({
        'action': 'sourceDevices',
        'source': source,
        if (register) 'command': 'register',
      }))['ready'] ==
      true;

  void _sourceAccountPermission() {
    if (access != null && (access!.locked || !access!.profile.admin)) {
      throw AppFailure(tr('仅管理员可登录或退出站源账号'));
    }
  }

  @override
  Future<SourceAccount> sourceAccount(String source) async =>
      SourceAccount.fromJson(
        await _call({'action': 'sourceAccount', 'source': source}),
      );

  @override
  Future<SliderCaptcha> sourceAccountCaptcha(String source) async {
    _sourceAccountPermission();
    return SliderCaptcha.fromJson(
      await _call({
        'action': 'sourceAccount',
        'source': source,
        'command': 'captcha',
      }),
    );
  }

  @override
  Future<SourceAccount> sourceAccountLogin(
    String source,
    Map<String, Object?> payload,
  ) async {
    _sourceAccountPermission();
    return SourceAccount.fromJson(
      await _call({
        'action': 'sourceAccount',
        'source': source,
        'command': 'login',
        'account': payload,
      }),
    );
  }

  @override
  Future<SourceAccount> sourceAccountLogout(String source) async {
    _sourceAccountPermission();
    return SourceAccount.fromJson(
      await _call({
        'action': 'sourceAccount',
        'source': source,
        'command': 'logout',
      }),
    );
  }

  @override
  Future<String> installId() async =>
      (await _call({'action': 'installId'}))['id'] as String? ?? '';

  final _guestLogins = <String, Future<SourceAccount>>{};

  @override
  Future<SourceAccount> ensureGuestSourceAccount(String source) async {
    _sourceAccountPermission();
    final pending = _guestLogins[source];
    if (pending != null) return pending;
    late final Future<SourceAccount> future;
    future = _ensureGuestSourceAccount(source).whenComplete(() {
      if (identical(_guestLogins[source], future)) {
        _guestLogins.remove(source);
      }
    });
    _guestLogins[source] = future;
    return future;
  }

  Future<SourceAccount> _ensureGuestSourceAccount(String source) async {
    final current = await sourceAccount(source);
    if (current.loggedIn || !current.guest) return current;
    final id = (await installId()).trim();
    if (!_hex32Pattern.hasMatch(id)) {
      throw AppFailure(tr('设备号无效'));
    }
    final sliderCaptcha = current.usesSliderCaptcha;
    try {
      final registered = await _guestAccount(
        source,
        'register',
        id,
        sliderCaptcha: sliderCaptcha,
      );
      if (registered.loggedIn) return registered;
    } catch (failure) {
      if (!_guestAccountExists(failure)) rethrow;
    }
    return _guestAccount(source, 'login', id, sliderCaptcha: sliderCaptcha);
  }

  Future<SourceAccount> _guestAccount(
    String source,
    String command,
    String id, {
    required bool sliderCaptcha,
  }) async {
    if (!sliderCaptcha) {
      return SourceAccount.fromJson(
        await _call({
          'action': 'sourceAccount',
          'source': source,
          'command': command,
          'account': {'identifier': id, 'password': id},
        }),
      );
    }
    final scene = command == 'register' ? 'register' : 'login';
    for (var attempt = 0; attempt < 3; attempt++) {
      final captcha = await _guestCaptcha(source, scene);
      final track = await solveSliderCaptcha(captcha);
      try {
        return SourceAccount.fromJson(
          await _call({
            'action': 'sourceAccount',
            'source': source,
            'command': command,
            'account': {
              'identifier': id,
              'password': id,
              'captchaId': captcha.id,
              'track': track.toJson(),
            },
          }),
        );
      } catch (failure) {
        if (attempt == 2 || !_guestCaptchaFailure(failure)) rethrow;
      }
    }
    throw AppFailure(tr('安全验证失败'));
  }

  Future<SliderCaptcha> _guestCaptcha(String source, String scene) async =>
      SliderCaptcha.fromJson(
        await _call({
          'action': 'sourceAccount',
          'source': source,
          'command': 'captcha',
          'account': {'scene': scene},
        }),
      );

  bool _guestCaptchaFailure(Object failure) {
    final message = '$failure';
    return message.contains('安全验证') || message.contains('验证码');
  }

  bool _guestAccountExists(Object failure) {
    final message = '$failure';
    return message.contains('已存在') ||
        message.contains('已注册') ||
        message.contains('重复') ||
        message.contains('占用');
  }

  bool _inputIncognito(Map<String, dynamic> input) {
    final store = access;
    if (store == null || store.locked) return false;
    if (store.incognitoBrowse == 'all') return true;
    final direct = input['source'];
    if (direct is String && direct.isNotEmpty) return store.isIncognito(direct);
    final drama = input['drama'];
    if (drama is Map && drama['source'] is String) {
      return store.isIncognito(drama['source'] as String);
    }
    return false;
  }

  static const _unrestrictedActions = {
    'initialize',
    'release',
    'cancelPlayback',
    'cancelRead',
    'updateSystemProxy',
    'resetNetwork',
    'recordVideoDiagnostic',
    'setIncognito',
  };
  static const _unrestrictedCastCommands = {'stop', 'active'};
  static const _unrestrictedLanCommands = {
    'stop',
    'respond',
    'cancel',
    'disconnect',
  };
  static const _browseActions = {
    'catalog',
    'cached',
    'categories',
    'recommendations',
    'cachedRecommendations',
    'suggestions',
  };
  static const _dramaActions = {
    'cover',
    'prepareCover',
    'detail',
    'seasons',
    'reviews',
    'metadata',
    'resolve',
    'preload',
    'enqueueDownloads',
    'localPlayback',
  };
  static const _downloadActions = {
    'downloads',
    'controlDownloads',
    'controlDownloadBatch',
    'beginConversion',
    'cacheDownloadDanmaku',
    'storage',
    'downloadDirectory',
    'moveDownloads',
    'workLease',
  };
  static const _cancellableReadActions = {
    'catalog',
    'categories',
    'suggestions',
    'recommendations',
    'metadata',
    'danmaku',
    'reviews',
    'preload',
  };
  static const _sourceTimeoutActions = {
    'catalog',
    'categories',
    'suggestions',
    'recommendations',
    'rankings',
    'rankingBoards',
    'metadata',
    'danmaku',
    'preload',
    'detail',
    'seasons',
    'reviews',
    'followCheck',
    'followSeasons',
    'resolve',
    'fallback',
  };

  void _ingestCoverPaths(Object? raw) {
    if (raw is! Map || raw.isEmpty) return;
    for (final entry in raw.entries) {
      final key = entry.key;
      final file = entry.value;
      if (key is String && file is String && file.isNotEmpty) {
        _rememberCover(key, file);
      }
    }
  }

  Future<Map<String, dynamic>> _call(Map<String, dynamic> input) async {
    try {
      final action = input['action'] as String;
      final unrestricted =
          _unrestrictedActions.contains(action) ||
          action == 'workLease' && input['command'] == 'end' ||
          action == 'finishConversion' ||
          action == 'cast' &&
              _unrestrictedCastCommands.contains(input['command']) ||
          action == 'lan' &&
              _unrestrictedLanCommands.contains(input['command']);
      final epoch = access?.profileEpoch;
      if (!unrestricted && access?.locked == true) {
        throw AppFailure(tr('请先解锁当前用户'));
      }
      if (_browseActions.contains(action)) {
        _authorize(input['source'] as String, browse: true);
      }
      if (_dramaActions.contains(action) ||
          action == 'cast' && input['command'] == 'play') {
        _authorize(
          (input['drama'] as Map)['source'] as String,
          download: action == 'enqueueDownloads' || action == 'localPlayback',
        );
      }
      if (!unrestricted && _downloadActions.contains(action)) {
        _downloadPermission();
      }
      if (action == 'resolve' && access != null && !access!.canDownload) {
        input['force'] = true;
      }
      if (!input.containsKey('incognito') && access != null) {
        input['incognito'] = access!.locked ? 'off' : access!.incognitoBrowse;
      }
      final body = jsonEncode(input);
      final response = await (nativeRequest ?? _NativeWorkers.request)(body)
          .timeout(
            Duration(
              seconds: action == 'moveDownloads' || action == 'deleteAllData'
                  ? 620
                  : action == 'cacheDownloadDanmaku'
                  ? 130
                  : action == 'danmaku'
                  ? 15
                  : action == 'preload'
                  ? 20
                  : 70,
            ),
          );
      if (response['ok'] != true) {
        throw AppFailure.fromNative(response);
      }
      final data = response['data'];
      if (!unrestricted && epoch != access?.profileEpoch) {
        if (data is Map && data['session'] is String) {
          await release(data['session'] as String);
        }
        if (action == 'workLease' && input['command'] == 'start') {
          await workLease(input['jobId'] as String, 'end');
        }
        throw AppFailure(tr('用户已切换，请重新操作'));
      }
      return data is Map ? _stringMap(data) : {};
    } on AppFailure {
      rethrow;
    } on TimeoutException {
      if (input['session'] is String &&
          input['sequence'] is int &&
          _cancellableReadActions.contains(input['action'])) {
        unawaited(
          _call({
            'action': 'cancelRead',
            'session': input['session'],
            'sequence': input['sequence'],
          }).catchError((Object _) => <String, dynamic>{}),
        );
      }
      if (!_inputIncognito(input)) {
        DiaryService.add('[Core] ${input['action']} 超时');
      }
      throw AppFailure(
        _sourceTimeoutActions.contains(input['action'])
            ? tr('站源响应超时，请重试')
            : tr('操作超时，请重试'),
      );
    } catch (error) {
      if (!_inputIncognito(input)) {
        DiaryService.add('[Core] ${input['action']} 调用异常：$error');
      }
      final text = '$error';
      throw AppFailure(
        error is UnsupportedError ||
                text.contains('Failed to load dynamic library') ||
                text.contains('Failed to lookup symbol')
            ? tr('本地核心加载失败，请使用完整安装包重新安装')
            : tr('应用内部出错，请重试；反复出现时请带上日记反馈'),
      );
    }
  }

  void _installSources(Object? rows) {
    _nativeSources = [
      for (final row in rows as List? ?? const [])
        SourceSite.fromJson(Map<String, dynamic>.from(row as Map)),
    ];
    _publishSources();
  }

  void _publishSources() {
    // 合并去重：同 id 时 Dart 侧站源（安卓爬虫）优先，
    // 避免与 Go 同名模块（如站点形态切换残留）重复出现。
    final byId = <String, SourceSite>{};
    for (final site in [
      ..._moduleSources,
      ..._nativeSources,
      ..._androidSpiders.sites,
    ]) {
      byId[site.id] = site;
    }
    SourceSite.install(byId.values);
    access?.sourcesChanged();
  }

  /// 统一站源列表：影视配置的接口站点也进全部站源。
  /// 原生源表/安卓爬虫表漏掉的已装接口站（JS/type4/Python）
  /// 从模块列表补发布，同 id 时完整站源优先覆盖此兜底。
  void _publishModuleSources(List<SourceModule> modules) {
    final sites = [
      for (final module in modules) ?catvodModuleSourceSite(module),
    ];
    // 每次都发布：此前「未变化就跳过」会让站源表在被其它路径
    // 覆盖/过期后一直缺接口站（本地 py 不进全部站源弹窗），
    // 发布本身只是合并小列表，代价可忽略。
    _moduleSources = sites;
    _publishSources();
  }

  @override
  Future<List<SourceModule>> modules() async {
    _adminPermission();
    final result = await _call({'action': 'modules'});
    final native = [
      for (final row in result['items'] as List? ?? const [])
        SourceModule.fromJson(Map<String, dynamic>.from(row as Map)),
    ];
    final androidIds = {
      for (final module in _androidSpiders.modules) module.id,
    };
    final merged = [
      for (final module in native)
        if (!androidIds.contains(module.id)) module,
      ..._androidSpiders.modules,
    ];
    // 模块列表与站源同序：配置导入时已把站序写进 sourceOrder，
    // JS（Go）与 Python（安卓）两路合并后按它排，
    // 未在顺序表里的保持原相对顺序排在其后（带下标保证稳定）。
    final orderIndex = <String, int>{
      for (var i = 0; i < SourceSite.order.length; i++) SourceSite.order[i]: i,
    };
    _publishModuleSources(merged);
    if (orderIndex.isEmpty) return merged;
    final indexed = [for (var i = 0; i < merged.length; i++) (i, merged[i])]
      ..sort((a, b) {
        final rankA = orderIndex[a.$2.id] ?? orderIndex.length + a.$1;
        final rankB = orderIndex[b.$2.id] ?? orderIndex.length + b.$1;
        return rankA.compareTo(rankB);
      });
    return [for (final entry in indexed) entry.$2];
  }

  @override
  Future<ModuleStore> moduleIndex({String url = ''}) async {
    _adminPermission();
    final result = await _call({'action': 'moduleIndex', 'url': url});
    return ModuleStore(
      [
        for (final row in result['items'] as List? ?? const [])
          ModuleIndexEntry.fromJson(Map<String, dynamic>.from(row as Map)),
      ],
      warning: result['warning'] as String? ?? '',
      indexSignature: result['indexSignature'] as String? ?? '',
    );
  }

  @override
  Future<SourceModule> prepareModule({
    String file = '',
    String url = '',
    String indexed = '',
    bool bundled = false,
  }) async {
    _adminPermission();
    return SourceModule.fromJson(
      await _call({
        'action': 'prepareModule',
        'file': file,
        'url': url,
        'source': indexed,
        'bundled': bundled,
      }),
    );
  }

  @override
  Future<List<CatvodSite>> catvodSites({
    String url = '',
    String text = '',
  }) async {
    _adminPermission();
    // 粘贴/历史里的旧回环本地资源地址带旧进程令牌（或无
    // 令牌）：先确保服务在跑并改写成当前端口+令牌再拉
    // config，否则重启后载入恒 403。
    final healedUrl = await freshLocalResourceUrlEnsured(url);
    final result = await _call({
      'action': 'catvodSites',
      'url': healedUrl,
      'message': text,
    });
    return [
      for (final row in result['sites'] as List? ?? const [])
        CatvodSite.fromJson(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  Future<SourceModule> prepareCatvod(CatvodSite site) async {
    _adminPermission();
    // Python 爬虫走内置引擎通道（安卓 Chaquopy / PC 离线包，
    // iOS 在服务内明确报错）；Java（csp_）已不支持，同样分流
    // 到服务内明确报错。JS/type4 走 Go 核心内置引擎，全端不变。
    // 站点 raw 里的回环 api/configUrl 同样先改写成当前
    // 端口+令牌（JS 走 Go 下载脚本，旧令牌会 403 未载入）；
    // 复制一份不改调用方的 raw。
    final raw = Map<String, dynamic>.from(site.raw);
    for (final key in ['api', 'configUrl']) {
      final value = raw[key];
      if (value is String && value.isNotEmpty) {
        raw[key] = await freshLocalResourceUrlEnsured(value);
      }
    }
    // ext 里若有回环本地资源地址（旧分类结果残留）同样改写；
    // 加密串/token 等非地址字符串不匹配口径、原样透传。
    Object? healExt(Object? value) => switch (value) {
      String text => freshLocalResourceUrl(text),
      Map map => {
        for (final entry in map.entries) entry.key: healExt(entry.value),
      },
      List list => [for (final item in list) healExt(item)],
      _ => value,
    };
    if (raw.containsKey('ext')) raw['ext'] = healExt(raw['ext']);
    if (isAndroidSpiderSite(raw)) {
      return _androidSpiders.prepare(raw);
    }
    return SourceModule.fromJson(
      await _call({'action': 'prepareCatvod', 'account': raw}),
    );
  }

  @override
  Future<List<Map<String, dynamic>>> catvodRefresh({
    String id = '',
    bool force = false,
  }) async {
    _adminPermission();
    // 指定单个安卓爬虫时只刷它；全量刷新合并 Go 与安卓两路结果。
    if (id.isNotEmpty && _androidSpiders.isAndroidSource(id)) {
      final items = await _androidSpiders.refresh(force: force);
      _publishSources();
      return [
        for (final item in items)
          if (item['id'] == id) item,
      ];
    }
    // Go 侧已装 JS 站点的 manifest 里存着旧回环 configUrl/
    // api（旧令牌）：把本进程当前回环 config 地址传过去，
    // Go 刷新时改写旧地址自愈，不再拉订阅配置恒 403。
    // 先确保服务在跑，端口才是实际监听端口。
    try {
      await localLoopbackEnsureStarted?.call();
    } catch (_) {}
    final result = await _call({
      'action': 'catvodRefresh',
      'source': id,
      'force': force,
      'url': currentLocalConfigUrl,
    });
    _installSources(result['sources']);
    final items = [
      for (final row in result['items'] as List? ?? const [])
        if (row is Map) Map<String, dynamic>.from(row),
    ];
    if (id.isEmpty) {
      items.addAll(await _androidSpiders.refresh(force: force));
      _publishSources();
    }
    return items;
  }

  @override
  Future<Map<String, dynamic>> lxInit(String script) async {
    _adminPermission();
    return _call({
      'action': 'lxInit',
      'music': {'script': script},
    });
  }

  @override
  Future<Object?> lxRequest({
    required String scriptId,
    String script = '',
    required String source,
    required String action,
    required Map<String, Object?> info,
  }) async {
    final result = await _call({
      'action': 'lxRequest',
      'music': {
        'scriptId': scriptId,
        'script': script,
        'source': source,
        'action': action,
        'info': info,
      },
    });
    return result['result'];
  }

  @override
  Future<String> installModule(String token) async {
    _adminPermission();
    if (token.startsWith(androidSpiderTokenPrefix)) {
      final id = await _androidSpiders.install(token);
      _publishSources();
      return id;
    }
    final result = await _call({'action': 'installModule', 'token': token});
    _installSources(result['sources']);
    return result['source'] as String;
  }

  @override
  Future<void> uninstallModule(String id) async {
    _adminPermission();
    // 内置红果原版由 native 拒绝删除；同名替换版卸载恢复原版。
    if (_androidSpiders.isAndroidSource(id)) {
      await _androidSpiders.uninstall(id);
      _publishSources();
      return;
    }
    final result = await _call({'action': 'uninstallModule', 'source': id});
    _installSources(result['sources']);
  }

  @override
  Future<ModuleCode> moduleCode(String id) async {
    _adminPermission();
    if (_androidSpiders.isAndroidSource(id)) {
      throw AppFailure(tr('安卓爬虫站源不支持导出，请在新设备重新导入配置'));
    }
    return ModuleCode.fromJson(
      await _call({'action': 'exportModule', 'source': id}),
    );
  }

  @override
  Future<List<int>> modulePackageBytes(String token) async {
    _adminPermission();
    final result = await _call({
      'action': 'exportModulePackage',
      'token': token,
    });
    return base64Decode(result['name'] as String? ?? '');
  }

  @override
  /// 检查内置模块（红果）远程新版并热更新。结论区分已更新/
  /// 已最新/失败原因/探活回滚，不再用空串混报（310）。
  Future<BundledModuleUpdateResult> updateBundledModules() async {
    final result = await _call({'action': 'updateBundledModules'});
    if (result['updated'] == true) {
      _installSources(result['sources']);
    }
    return BundledModuleUpdateResult.fromJson(result);
  }

  @override
  /// 上次检查结论与当前模块版本（不触发网络检查），
  /// 设置页回显「当前版本 · 上次检查」。
  Future<BundledModuleUpdateResult> bundledModuleUpdateStatus() async =>
      BundledModuleUpdateResult.fromJson(
        await _call({'action': 'bundledModuleUpdateStatus'}),
      );

  @override
  Map<String, int> missingSourceDownloads() {
    final counts = <String, int>{};
    for (final job in _downloadCache.$2) {
      final source = job.drama.source;
      if (!SourceSite.isAvailable(source)) {
        counts[source] = (counts[source] ?? 0) + 1;
      }
    }
    return counts;
  }

  @override
  Future<void> recordVideoDiagnostic(
    String message, {
    String source = '',
  }) async {
    final store = access;
    if (store != null &&
        !store.locked &&
        (source.isNotEmpty
            ? store.isIncognito(source)
            : store.incognitoBrowse == 'all')) {
      return;
    }
    debugPrint('[Diary] [Video] $message');
    try {
      await _call({
        'action': 'recordVideoDiagnostic',
        'message': message,
        if (source.isNotEmpty) 'source': source,
      });
    } catch (_) {
      DiaryService.add('[Video] $message');
      DiaryService.add('[Video] 写入诊断文件失败');
    }
  }

  @override
  Future<void> initialize({
    Directory? supportDirectory,
    Directory? cacheDirectory,
    Directory? externalDirectory,
    ImageCacheBudget? imageCacheBudget,
  }) async {
    final (directory, cache, external) = await (
      supportDirectory != null
          ? Future.value(supportDirectory)
          : getApplicationSupportDirectory(),
      cacheDirectory != null
          ? Future.value(cacheDirectory)
          : getApplicationCacheDirectory(),
      externalDirectory != null
          ? Future<Directory?>.value(externalDirectory)
          : Platform.isAndroid
          ? getExternalStorageDirectory()
          // PC 路径语义：默认下载目录系统 Downloads/Candy（完整磁盘
          // 路径），旧 support/downloads 有任务时核心自动保留旧址。
          // 个别平台无系统下载目录时回退核心默认，不挡启动。
          : getDownloadsDirectory().catchError((Object _) => null),
    ).wait;
    if (!background) {
      DiaryService.nativeLogPath = path.join(directory.path, 'logs', 'app.log');
    }
    final build = await _call({
      'action': 'initialize',
      'directory': directory.path,
      'cache': cache.path,
      if (external != null)
        'downloads': path.join(
          external.path,
          Platform.isAndroid ? 'downloads' : 'Candy',
        ),
    });
    _initialized = true;
    if (imageCacheBudget != null) {
      applyImageCacheBudget(imageCacheBudget);
      // Go 磁盘/内存封面同档；失败不挡启动（保持默认档）。
      await _call({
        'action': 'imageCacheBudget',
        ...imageCacheBudget.toNativeJson(),
      }).catchError((Object _) => <String, dynamic>{});
    }
    // 已移除的媒体库站源存量配置（含登录令牌）不再读取，启动时清掉；
    // 其历史/追剧记录按未安装站源安全忽略，不崩。
    try {
      await for (final entry in directory.list()) {
        final name = path.basename(entry.path);
        if (entry is File &&
            (name.endsWith('-servers.json') ||
                name.endsWith('-servers.json.tmp'))) {
          await entry.delete();
        }
      }
    } catch (_) {}
    await _androidSpiders.load(directory);
    _installSources(build['sources']);
    if (!background) {
      unawaited(BackgroundDownloads.prepare());
      SystemProxyMonitor.start((value) async {
        await _call({'action': 'updateSystemProxy', 'systemProxy': value});
      });
    }
  }

  @override
  Future<List<CatalogCategory>> categories(
    String source, {
    bool force = false,
  }) async {
    if (_androidSpiders.isAndroidSource(source)) {
      _authorize(source, browse: true);
      return _androidSpiders.categories(source);
    }
    final result = await _read('categories-$source', {
      'action': 'categories',
      'source': source,
      'force': force,
    });
    return [
      for (final row in result['items'] as List? ?? const [])
        CatalogCategory.fromJson(_stringMap(row)),
    ];
  }

  @override
  Future<CatalogPage> catalog(
    String source, {
    int page = 1,
    String query = '',
    String category = '',
    String lane = '',
    bool force = false,
  }) async {
    if (_androidSpiders.isAndroidSource(source)) {
      _authorize(source, browse: true);
      return _androidSpiders.catalog(
        source,
        page: page,
        query: query,
        category: category,
      );
    }
    // scope 拼页码 + lane/分类/查询哈希：日历多页多分类、刷一刷
    // 三分类续页、首页预取与搜索同站并发时互不取消；参数完全
    // 相同的重复请求仍同 scope，后发超车先发。
    final result = await _read(
      'catalog-$source-p$page-'
      '${_scopeHash('$lane\u0000$category\u0000$query')}',
      {
        'action': 'catalog',
        'source': source,
        'page': page,
        'query': query,
        'category': category,
        'force': force,
      },
    );
    _ingestCoverPaths(result['coverPaths']);
    return CatalogPage.fromJson(result);
  }

  @override
  Future<CatalogPage> cached(String source, {String category = ''}) async {
    if (_androidSpiders.isAndroidSource(source)) {
      return CatalogPage(const []);
    }
    final result = await _call({
      'action': 'cached',
      'source': source,
      'category': category,
    });
    _ingestCoverPaths(result['coverPaths']);
    return CatalogPage.fromJson(result);
  }

  bool _isCoverIncognito(Drama drama) =>
      access != null && !access!.locked && access!.isIncognito(drama.source);

  @override
  bool coverCached(Drama drama) {
    final key = '${drama.id}\u0000${drama.cover}';
    return _isCoverIncognito(drama)
        ? _memoryCovers.containsKey(key)
        : _coverPaths.containsKey(key);
  }

  @override
  String? knownCover(Drama drama) => _isCoverIncognito(drama)
      ? null
      : _coverPaths['${drama.id}\u0000${drama.cover}'];

  @override
  CoverAsset? cachedCover(Drama drama) {
    final key = '${drama.id}\u0000${drama.cover}';
    if (_isCoverIncognito(drama)) {
      return switch (_memoryCovers[key]) {
        final bytes? => CoverAsset.memory(bytes),
        null => null,
      };
    }
    return switch (_coverPaths[key]) {
      final file? => CoverAsset.file(file),
      null => null,
    };
  }

  @override
  void forgetCover(Drama drama) {
    final key = '${drama.id}\u0000${drama.cover}';
    if (_isCoverIncognito(drama)) {
      final removed = _memoryCovers.remove(key);
      if (removed != null) _memoryCoverBytes -= removed.length;
    } else {
      _coverPaths.remove(key);
    }
  }

  @override
  Future<CoverAsset> cover(Drama drama, {bool force = false}) {
    final key = '${drama.id}\u0000${drama.cover}';
    // force 用独立 inflight key 去重：多处同时重试只发一轮，
    // 且不与普通请求串结果（普通在途可能是旧缓存路径，
    // force 必须真重取；force 在途也不能让普通请求搭车
    // 拿到绕过缓存的结果语义）。两路各自完成、各自记账。
    final inflightKey = force ? '$key\u0000force' : key;
    final pending = _coverInflight[inflightKey];
    if (pending != null) return pending;
    final future = _loadCover(drama, key, force: force);
    _coverInflight[inflightKey] = future;
    future.whenComplete(() {
      if (identical(_coverInflight[inflightKey], future)) {
        _coverInflight.remove(inflightKey);
      }
    }).ignore();
    return future;
  }

  Future<CoverAsset> _loadCover(
    Drama drama,
    String key, {
    bool force = false,
  }) async {
    final incognito = _isCoverIncognito(drama);
    if (incognito) {
      final known = force ? null : _memoryCovers[key];
      if (known != null) {
        _authorize(drama.source);
        return CoverAsset.memory(known);
      }
    } else {
      final known = force ? null : _coverPaths[key];
      if (known != null) {
        _authorize(drama.source);
        return CoverAsset.file(known);
      }
    }
    final epoch = access?.profileEpoch;
    if (drama.source == tmdbSourceId) {
      // TMDB 趋势海报是公开直链，不经站源校验；只放行官方图片域名。
      final uri = Uri.tryParse(drama.cover);
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.host != 'image.tmdb.org') {
        throw AppFailure(tr('海报暂不可用'));
      }
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 10);
      try {
        final request = await client.getUrl(uri);
        final response = await request.close().timeout(
          const Duration(seconds: 15),
        );
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw AppFailure(tr('海报暂不可用'));
        }
        if (response.contentLength > tmdbCoverMaxBytes) {
          throw AppFailure(tr('海报暂不可用'));
        }
        final bytes = await collectCoverBytesLimited(response);
        if (epoch != access?.profileEpoch) {
          throw AppFailure(tr('用户已切换，请重新操作'));
        }
        return CoverAsset.memory(
          _rememberMemoryCover(key, Uint8List.fromList(bytes)),
        );
      } finally {
        client.close(force: true);
      }
    }
    if (_androidSpiders.isAndroidSource(drama.source)) {
      _authorize(drama.source);
      // 封面先经 Go 核心（模块代理/mihomo 生效），失败再直连兜底。
      try {
        final result = await _call({
          'action': 'cover',
          'drama': drama.toJson(),
          'force': force,
        });
        if (result['bytes'] case final String encoded when encoded.isNotEmpty) {
          if (epoch != access?.profileEpoch) {
            throw AppFailure(tr('用户已切换，请重新操作'));
          }
          return CoverAsset.memory(
            _rememberMemoryCover(key, base64Decode(encoded)),
          );
        }
        final file = result['path'] as String? ?? '';
        if (file.isNotEmpty && result['heic'] != true) {
          return CoverAsset.file(_rememberCover(key, file));
        }
      } catch (_) {}
      final bytes = await _androidSpiders.coverBytes(drama);
      if (epoch != access?.profileEpoch) {
        throw AppFailure(tr('用户已切换，请重新操作'));
      }
      return CoverAsset.memory(
        _rememberMemoryCover(key, Uint8List.fromList(bytes)),
      );
    }
    final result = await _call({
      'action': 'cover',
      'drama': drama.toJson(),
      'force': force,
    });
    if (result['bytes'] case final String encoded when encoded.isNotEmpty) {
      return CoverAsset.memory(
        _rememberMemoryCover(key, base64Decode(encoded)),
      );
    }
    if (result['memory'] == true && result['heic'] == true) {
      final bytes = await _coverDecoder.convertToBytes(
        () => _call({'action': 'prepareCover', 'drama': drama.toJson()}),
      );
      _authorize(drama.source);
      if (epoch != access?.profileEpoch) throw AppFailure(tr('用户已切换，请重新操作'));
      return CoverAsset.memory(_rememberMemoryCover(key, bytes));
    }
    final file = result['path'] as String? ?? '';
    if (file.isEmpty) throw AppFailure(tr('海报暂不可用'));
    if (result['heic'] != true) {
      return CoverAsset.file(_rememberCover(key, file));
    }
    final converted = await _coverDecoder.convert(
      file,
      () => _call({'action': 'prepareCover', 'drama': drama.toJson()}),
      force: force,
    );
    _authorize(drama.source);
    if (epoch != access?.profileEpoch) throw AppFailure(tr('用户已切换，请重新操作'));
    return CoverAsset.file(_rememberCover(key, converted));
  }

  String _rememberCover(String key, String path) {
    _coverPaths.remove(key);
    _coverPaths[key] = path;
    if (_coverPaths.length > 2000) _coverPaths.remove(_coverPaths.keys.first);
    return path;
  }

  Uint8List _rememberMemoryCover(String key, Uint8List bytes) {
    final replaced = _memoryCovers.remove(key);
    if (replaced != null) _memoryCoverBytes -= replaced.length;
    // 单张超预算不驻留内存（返回照常，下次走磁盘/重取）。
    if (bytes.length > _memoryCoverBudget) return bytes;
    _memoryCovers[key] = bytes;
    _memoryCoverBytes += bytes.length;
    while (_memoryCovers.length > _memoryCoverEntries ||
        _memoryCoverBytes > _memoryCoverBudget) {
      final oldest = _memoryCovers.remove(_memoryCovers.keys.first);
      if (oldest == null) break;
      _memoryCoverBytes -= oldest.length;
    }
    return bytes;
  }

  /// 站源有效代理（与 Go proxyRouter 同口径：站源组设置优先，
  /// 爬虫站归 catvod-android 组，历史 key 兜底；无设置跟随全局）。
  /// 直接读核心设置不走 resourceSettings() 的管理员门——播放/
  /// 嗅探对普通用户也要按代理设置走。读不到按 auto 处理。
  Future<({String mode, String url})> _effectiveProxy(String source) async {
    try {
      final settings = ResourceSettings.fromJson(
        await _call({'action': 'resourceSettings'}),
      );
      var mode = settings.proxyMode;
      var url = settings.proxyUrl;
      final keys = [
        if (source.startsWith('catvod-')) 'catvod-android',
        SourceSite.byId(source).groupId,
        source,
        if (source.startsWith('catvod-')) ...['catvod', 'catvod-android'],
      ];
      for (final key in keys) {
        final route = settings.sourceProxies[key];
        if (route != null && route.mode != 'follow') {
          mode = route.mode;
          url = route.url;
          break;
        }
      }
      return (mode: mode, url: url);
    } catch (_) {
      return (mode: 'auto', url: '');
    }
  }

  /// 嗅探代理地址：显式手动/mihomo 才强制走代理（auto/direct
  /// 返回 null 按系统/直连）；mihomo 未运行或手动地址不可用时
  /// 抛错提示，不让嗅探静默直连绕过用户代理设置。
  Future<String?> _sniffProxyUrl(String source) async {
    final proxy = await _effectiveProxy(source);
    switch (proxy.mode) {
      case 'manual':
        if (proxy.url.isEmpty) {
          throw AppFailure(tr('已设置手动代理但代理地址为空，请检查代理设置'));
        }
        return proxy.url;
      case 'mihomo':
        final status = MihomoStatus.fromJson(
          await _call({'action': 'mihomoStatus'}),
        );
        if (!status.running || status.mixedPort <= 0) {
          throw AppFailure(tr('已设置 mihomo 代理但内核未运行，请先开启代理内核'));
        }
        return 'http://127.0.0.1:${status.mixedPort}';
      default:
        return null;
    }
  }

  /// Python 爬虫播放地址经 Go 流代理：模块代理/mihomo、
  /// 播放头与提前预取统一生效。注册失败时：用户显式设了
  /// 手动/mihomo 代理的必须抛错，绝不静默直连绕过代理；
  /// auto/direct 才回退直链不挡播放（direct 本就是直连）。
  ///
  /// [distance] 为预载目标距当前集的集数（>=1 才后台预取首段）；
  /// 当前集 resolve 传 0：播放器自己在拉流，再叠一路同集预取
  /// 是双路拉流抢带宽/内存。resolve 与 preload 必须同走代理：
  /// 此前只有 preload 经代理、当前集直链给 ExoPlayer，短剧
  /// 开播数秒后 Exo 整集预缓存与播放共用同一 SimpleCache
  /// 双路拉同一直链，真机播放数秒闪退回桌面（Go 源/红果走
  /// 回环代理地址、预缓存被跳过，故只 Python 站中招）。
  Future<PlaybackPlan> _proxySpiderPlan(
    Drama drama,
    PlaybackPlan plan, {
    int distance = 0,
  }) async {
    if (plan.local || plan.url.isEmpty || plan.session.isNotEmpty) return plan;
    final uri = Uri.tryParse(plan.url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return plan;
    }
    Object? failure;
    try {
      final proxied = PlaybackPlan.fromJson(
        await _call({
          'action': 'openProxyStream',
          'source': drama.source,
          'url': plan.url,
          'headers': plan.headers,
          'key': plan.decryptionKey,
          'distance': distance,
        }),
      );
      if (proxied.url.isNotEmpty) return proxied;
      failure = AppFailure(tr('代理通道未返回播放地址'));
    } catch (error) {
      failure = error;
    }
    final proxy = await _effectiveProxy(drama.source);
    if (proxy.mode == 'manual' || proxy.mode == 'mihomo') {
      throw AppFailure(
        tr('已设置{0}代理，但代理播放通道建立失败，已停止直连播放，请检查代理设置后重试：{1}', [
          proxy.mode == 'mihomo' ? ' mihomo ' : tr('手动'),
          failure is AppFailure ? failure.message : '$failure',
        ]),
      );
    }
    return plan;
  }

  @override
  Future<DramaDetail> detail(Drama drama) async {
    if (_androidSpiders.isAndroidSource(drama.source)) {
      _authorize(drama.source);
      return _androidSpiders.detail(drama);
    }
    return DramaDetail.fromJson(
      await _call({'action': 'detail', 'drama': drama.toJson()}),
    );
  }

  // 前台 resolve 在途计数与后台详情串行尾：Go 站源没有
  // 爬虫串行队列的优先级（PC 尤其），此前 detailBackground
  // 与前台 detail 同路、预取并发 2 直接与起播 resolve 抢
  // 站源/worker。现后台详情串行 1 路，且 resolve 在途时
  // 不准入、等它结束再跑（已准入的不强杀，至多 1 路
  // 在途）；resolve 恒在 finally 递减，不会把后台饿死。
  var _foregroundResolves = 0;
  Completer<void>? _resolveIdle;
  Future<void> _backgroundDetailTail = Future<void>.value();

  Future<T> _foregroundResolve<T>(Future<T> Function() run) async {
    _foregroundResolves++;
    try {
      return await run();
    } finally {
      if (--_foregroundResolves == 0) {
        _resolveIdle?.complete();
        _resolveIdle = null;
      }
    }
  }

  @override
  Future<DramaDetail> detailBackground(Drama drama) {
    if (_androidSpiders.isAndroidSource(drama.source)) {
      _authorize(drama.source);
      return _androidSpiders.detail(drama, background: true);
    }
    final run = _backgroundDetailTail.then((_) async {
      while (_foregroundResolves > 0) {
        await (_resolveIdle ??= Completer<void>()).future;
      }
      return detail(drama);
    });
    _backgroundDetailTail = run.then((_) {}, onError: (_) {});
    return run;
  }

  @override
  Future<List<DramaSeason>> seasons(Drama drama) async {
    if (_androidSpiders.isAndroidSource(drama.source)) {
      _authorize(drama.source);
      return const [];
    }
    final result = await _call({'action': 'seasons', 'drama': drama.toJson()});
    return [
      for (final row in result['items'] as List? ?? const [])
        DramaSeason.fromJson(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  Future<PlaybackPlan> resolve(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) => _foregroundResolve(() => _resolveForeground(drama, episode, quality));

  Future<PlaybackPlan> _resolveForeground(
    Drama drama,
    Episode episode,
    int quality,
  ) async {
    // 版本/权限守卫对所有源在 try 外先行（Jordan 2026-12-15
    // 拍板口径）：「当前版本不包含此站源」/权限错误类别为准，
    // catch 里的需登录下线提示不得改写守卫错误。
    _authorize(drama.source);
    try {
      if (_androidSpiders.isAndroidSource(drama.source)) {
        // 与 preload 同走 Go 流代理（distance=0 不叠同集预取）：
        // 直链给播放器会绕过模块代理/mihomo 与播放头统一处理，
        // 且触发 Exo 整集预缓存双路拉流闪退，见 _proxySpiderPlan。
        return await _proxySpiderPlan(
          drama,
          await _androidSpiders.resolve(drama, episode),
        );
      }
      return PlaybackPlan.fromJson(
        await _call({
          'action': 'resolve',
          'drama': drama.toJson(),
          'chapter': episode.raw,
          'index': episode.number,
          'quality': quality,
          'sequence': ++_playbackSequence,
        }),
      );
    } catch (error) {
      if (error is AppFailure && error.code == 'source_guard') rethrow;
      // 已安装的需登录模块已下线：失败别静默成普通播放失败。
      if (await _isLoginSource(drama.source)) {
        throw AppFailure(loginModuleOfflineHint);
      }
      rethrow;
    }
  }

  Future<bool> _isLoginSource(String source) async {
    if (isLoginModuleId(source)) return true;
    try {
      return (await modules()).any(
        (module) => module.id == source && module.loginRequired,
      );
    } catch (_) {
      return false;
    }
  }

  @override
  Future<PlaybackPlan> fallback(PlaybackPlan current) =>
      _foregroundResolve(() => _fallbackForeground(current));

  Future<PlaybackPlan> _fallbackForeground(PlaybackPlan current) async {
    if (current.session.isEmpty) {
      throw AppFailure(tr('播放失败，请重试或切换线路'));
    }
    return PlaybackPlan.fromJson(
      await _call({
        'action': 'fallback',
        'session': current.session,
        'sequence': ++_playbackSequence,
      }),
    );
  }

  @override
  Future<void> cancelPlayback() async {
    await _call({'action': 'cancelPlayback', 'sequence': ++_playbackSequence});
  }

  @override
  bool get supportsDownloads => access?.canDownload ?? true;

  @override
  Future<List<DownloadJob>> downloads() async {
    final result = await _call({
      'action': 'downloads',
      'since': _downloadCache.$1,
    });
    if (result['jobs'] case final List jobs) {
      _downloadCache = (
        result['fingerprint'] as String? ?? '',
        jobs
            .whereType<Map>()
            .map(
              (value) => DownloadJob.fromJson(Map<String, dynamic>.from(value)),
            )
            .toList(),
      );
    }
    final visible = _downloadCache.$2
        .where(
          (job) =>
              SourceSite.isAvailable(job.drama.source) &&
              (access == null || access!.allowsSource(job.drama.source)),
        )
        .toList();
    final previous = _visibleDownloads;
    if (visible.length == previous.length &&
        visible.indexed.every(
          (entry) => identical(entry.$2, previous[entry.$1]),
        )) {
      return previous;
    }
    return _visibleDownloads = List.unmodifiable(visible);
  }

  @override
  Future<int> enqueueDownloads(
    DramaDetail detail,
    List<Episode> episodes, {
    int quality = 0,
  }) async {
    if (_androidSpiders.isAndroidSource(detail.drama.source)) {
      throw AppFailure(tr('爬虫站源内容暂不支持下载'));
    }
    _authorize(detail.drama.source, download: true);
    final epoch = access?.profileEpoch;
    await BackgroundDownloads.ensureStarted();
    if (epoch != access?.profileEpoch) throw AppFailure(tr('用户已切换，请重新操作'));
    final result = await _call({
      'action': 'enqueueDownloads',
      'drama': detail.drama.toJson(),
      'quality': quality,
      'entries': episodes
          .map((episode) => {'chapter': episode.raw, 'index': episode.number})
          .toList(),
    });
    notifyDownloadsChanged();
    return intValue(result['added']);
  }

  @override
  Future<int> updateDownloadCollection(
    DramaDetail detail,
    List<Episode> episodes, {
    int quality = 0,
  }) async {
    if (_androidSpiders.isAndroidSource(detail.drama.source)) {
      throw AppFailure(tr('爬虫站源内容暂不支持下载'));
    }
    _authorize(detail.drama.source, download: true);
    final epoch = access?.profileEpoch;
    await BackgroundDownloads.ensureStarted();
    if (epoch != access?.profileEpoch) throw AppFailure(tr('用户已切换，请重新操作'));
    final result = await _call({
      'action': 'enqueueDownloads',
      'force': true,
      'drama': detail.drama.toJson(),
      'quality': quality,
      'entries': episodes
          .map((episode) => {'chapter': episode.raw, 'index': episode.number})
          .toList(),
    });
    notifyDownloadsChanged();
    return intValue(result['added']);
  }

  @override
  Future<DownloadBatchResult> controlDownloadBatch(
    String command,
    List<String> ids,
  ) async {
    _downloadPermission();
    final epoch = access?.profileEpoch;
    if (ids.isEmpty || ids.length > 500) {
      throw AppFailure(tr('每批请选择 1 至 500 个任务'));
    }
    final visible = (await downloads()).map((job) => job.id).toSet();
    if (ids.any((id) => !visible.contains(id))) {
      throw AppFailure(tr('部分任务已删除或当前用户无权操作，请刷新'));
    }
    if (command == 'resume') await BackgroundDownloads.ensureStarted();
    if (epoch != access?.profileEpoch) throw AppFailure(tr('用户已切换，请重新操作'));
    final result = DownloadBatchResult.fromJson(
      await _call({
        'action': 'controlDownloadBatch',
        'command': command,
        'jobIds': ids,
      }),
    );
    notifyDownloadsChanged();
    return result;
  }

  @override
  Future<void> controlDownloads(String command, {String id = ''}) async {
    _downloadPermission();
    if (command == 'resume' || command == 'resumeAll') {
      await BackgroundDownloads.ensureStarted();
    }
    if (access != null && !access!.profile.admin) {
      final visible = await downloads();
      if (command == 'pauseAll' || command == 'resumeAll') {
        var changed = false;
        try {
          for (final job in visible.where(
            (job) => command == 'pauseAll' ? job.active : job.resumable,
          )) {
            await _call({
              'action': 'controlDownloads',
              'command': command == 'pauseAll' ? 'pause' : 'resume',
              'jobId': job.id,
            });
            changed = true;
          }
        } finally {
          if (changed) notifyDownloadsChanged();
        }
        return;
      }
      if (!visible.any((job) => job.id == id)) {
        throw AppFailure(tr('当前用户没有此下载任务权限'));
      }
    }
    await _call({
      'action': 'controlDownloads',
      'command': command,
      'jobId': id,
    });
    notifyDownloadsChanged();
  }

  @override
  Future<DownloadConversion> beginConversion(String id) async {
    final result = await _call({'action': 'beginConversion', 'jobId': id});
    return (
      input: result['input'] as String? ?? '',
      key: result['key'] as String? ?? '',
      output: result['output'] as String? ?? '',
    );
  }

  @override
  Future<void> finishConversion(
    String id,
    String result, {
    int durationMs = 0,
    int quality = 0,
  }) async {
    await _call({
      'action': 'finishConversion',
      'jobId': id,
      'command': result,
      if (durationMs > 0) 'durationMs': durationMs,
      if (quality > 0) 'quality': quality,
    });
    notifyDownloadsChanged();
  }

  @override
  Future<int> cacheDownloadDanmaku(String id, {int durationMs = 0}) async {
    final result = await _call({
      'action': 'cacheDownloadDanmaku',
      'jobId': id,
      if (durationMs > 0) 'durationMs': durationMs,
    });
    notifyDownloadsChanged();
    return intValue(result['count']);
  }

  @override
  Future<PlaybackPlan?> localPlayback(Drama drama, Episode episode) async {
    if (_androidSpiders.isAndroidSource(drama.source)) return null;
    final result = await _call({
      'action': 'localPlayback',
      'drama': drama.toJson(),
      'index': episode.number,
    });
    if ((result['url'] as String? ?? '').isEmpty) return null;
    return PlaybackPlan.fromJson(result);
  }

  @override
  Future<PlaybackPlan> resolveOnline(
    Drama drama,
    Episode episode, {
    int quality = 0,
  }) => _foregroundResolve(
    () => _resolveOnlineForeground(drama, episode, quality),
  );

  Future<PlaybackPlan> _resolveOnlineForeground(
    Drama drama,
    Episode episode,
    int quality,
  ) async {
    // 同 resolve：守卫对所有源在 try 外，类别为准不改写。
    _authorize(drama.source);
    try {
      if (_androidSpiders.isAndroidSource(drama.source)) {
        // 同 resolve：经 Go 流代理，不直链给播放器。
        return await _proxySpiderPlan(
          drama,
          await _androidSpiders.resolve(drama, episode),
        );
      }
      return PlaybackPlan.fromJson(
        await _call({
          'action': 'resolve',
          'drama': drama.toJson(),
          'chapter': episode.raw,
          'index': episode.number,
          'quality': quality,
          'force': true,
          'sequence': ++_playbackSequence,
        }),
      );
    } catch (error) {
      if (error is AppFailure && error.code == 'source_guard') rethrow;
      if (await _isLoginSource(drama.source)) {
        throw AppFailure(loginModuleOfflineHint);
      }
      rethrow;
    }
  }

  @override
  Future<void> release(String session) async {
    if (session.isEmpty) {
      return;
    }
    try {
      await _call({'action': 'release', 'session': session});
    } catch (_) {}
  }
}
