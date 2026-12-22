import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'app_language.dart';
import 'diary_service.dart';

/// PC Python 爬虫子进程宿主。
///
/// PC（Windows/macOS/Linux）：内置离线 Python 包随 App 分发
/// （scripts/build_python_runtime.py 生成，Windows/Linux 为
/// python-runtime/，macOS universal 包双架构各一份
/// python-runtime-arm64/ 与 python-runtime-x64/，含解释器、
/// bs4/Crypto/pyquery/lxml/requests/json5 依赖与 host/ 共享源码），
/// Dart 起子进程跑 desktop_host.py，stdin/stdout JSON-lines 通信，
/// 与安卓 Chaquopy 同一份 spider_runner/base.spider 协议。
/// iOS/iPad 无 Python 运行时，Python 站点在本机明确标注跳过。
///
/// 安全：.py 是任意代码，PC 子进程以当前用户权限运行。

/// 失败分型：UI 明示与重试判定都按型走，不再一律
/// 「Python 运行时已退出，请重试」让用户猜。
enum PythonHostFailureKind {
  /// 一般失败（脚本抛错、超时、熔断、队列满等）。
  generic,

  /// 运行时损坏：启动即退、握手/ping 失败、关键文件缺失。
  /// 给重装引导，读操作重试一次仍失败才报此型。
  runtimeBroken,

  /// 执行中进程退出：脚本崩溃（os._exit/段错误等），带站名。
  scriptCrash,
}

class PythonSpiderHostFailure implements Exception {
  const PythonSpiderHostFailure(
    this.message, {
    this.kind = PythonHostFailureKind.generic,
    this.exitCode,
    this.processExited = false,
  });
  final String message;
  final PythonHostFailureKind kind;

  /// 进程退出码（进程退出类失败才有；被信号杀为负数）。
  final int? exitCode;

  /// 失败原因是 worker 进程退出：幂等读操作可自动重拉重试一次。
  final bool processExited;
  @override
  String toString() => message;
}

/// 内置运行时定位结果：解释器 + 宿主脚本。
class PythonRuntimeLocation {
  const PythonRuntimeLocation(
    this.executable,
    this.hostScript,
    this.bundled, {
    this.root = '',
  });
  final String executable;
  final String hostScript;

  /// true=随包内置离线运行时；false=系统 Python（开发兜底）。
  final bool bundled;

  /// 运行时根目录（python-runtime/），完整性校验用；
  /// 开发兜底为空，不校验。
  final String root;
}

bool get isDesktopPlatform =>
    Platform.isWindows || Platform.isMacOS || Platform.isLinux;

/// macOS 进程架构对应的运行时目录后缀：universal 包双架构各带
/// 一份运行时，按当前进程实际运行的切片选（Rosetta 下跑 x64
/// 切片就选 x64）；非 macOS 返回 null，走无后缀 python-runtime。
String? pythonRuntimeArchSuffix(Abi abi) => switch (abi) {
  Abi.macosArm64 => 'arm64',
  Abi.macosX64 => 'x64',
  _ => null,
};

/// 候选运行时根目录：环境变量覆盖（开发）→ 本架构目录
/// （macOS：python-runtime-arm64/x64，可执行文件旁与 .app
/// Resources 各一）→ 无后缀 python-runtime（Windows/Linux
/// 正式包与旧 macOS 包兜底）。运行时随包内置，不再单独下载/后装。
List<String> pythonRuntimeCandidates({String? exeDir, Abi? abi}) {
  final dir = exeDir ?? File(Platform.resolvedExecutable).parent.path;
  final suffix = pythonRuntimeArchSuffix(abi ?? Abi.current());
  return [
    if ((Platform.environment['CANDY_PYTHON_RUNTIME'] ?? '').isNotEmpty)
      Platform.environment['CANDY_PYTHON_RUNTIME']!,
    if (suffix != null) ...[
      '$dir/python-runtime-$suffix',
      '$dir/../Resources/python-runtime-$suffix',
    ],
    '$dir/python-runtime',
    '$dir/../Resources/python-runtime',
  ];
}

PythonRuntimeLocation? locatePythonRuntime({List<String>? candidates}) {
  PythonRuntimeLocation? firstFound;
  for (final root in candidates ?? pythonRuntimeCandidates()) {
    final host = File('$root/host/desktop_host.py');
    if (!host.existsSync()) continue;
    for (final exe in [
      '$root/python.exe',
      '$root/bin/python3',
      '$root/python3',
      '$root/python',
    ]) {
      if (File(exe).existsSync()) {
        final location = PythonRuntimeLocation(
          exe,
          host.path,
          true,
          root: root,
        );
        // 升级混版/锁文件可能让先命中的一份残缺（如 exe 旁旧
        // 目录），完整的一份优先；全残缺时返回第一份，让诊断
        // 与报错能指出缺什么，而不是假装没装运行时。
        if (pythonRuntimeMissingFiles(location).isEmpty) return location;
        firstFound ??= location;
        break;
      }
    }
  }
  if (firstFound != null) return firstFound;
  // 开发兜底：系统 Python + 仓库共享源码（CANDY_PYTHON_HOST 指定
  // desktop_host.py 路径）。正式包不应走到这里，缺内置运行时
  // 应明确报错重装，而不是悄悄用系统环境（依赖版本不可控）。
  final devHost = Platform.environment['CANDY_PYTHON_HOST'] ?? '';
  if (devHost.isNotEmpty && File(devHost).existsSync()) {
    return PythonRuntimeLocation(
      Platform.isWindows ? 'python' : 'python3',
      devHost,
      false,
    );
  }
  return null;
}

/// 运行时关键文件完整性校验：升级混版（旧进程锁文件致新文件
/// 没覆盖上）时解释器在、dll/标准库/依赖残缺，进程启动即退，
/// 此前无任何校验只报「已退出」。清单以
/// scripts/build_python_runtime.py 实际产物结构为准
/// （PBS install_only：Windows python.exe+python3xx.dll+Lib/，
/// Unix bin/python3+lib/libpython+lib/python3.x/，共同
/// host/ 共享源码+runtime-manifest.json+预装依赖）。
/// 返回缺失/过小的相对路径清单，空=完整。开发兜底
/// （非 bundled）不校验。
List<String> pythonRuntimeMissingFiles(PythonRuntimeLocation location) {
  if (!location.bundled || location.root.isEmpty) return const [];
  final root = location.root;
  final missing = <String>[];
  void check(String relative, int minBytes) {
    try {
      final file = File('$root/$relative');
      if (!file.existsSync() || file.lengthSync() < minBytes) {
        missing.add(relative);
      }
    } catch (_) {
      missing.add(relative);
    }
  }

  bool anyFile(String dir, bool Function(String name) match, int minBytes) {
    try {
      for (final entry in Directory('$root/$dir').listSync()) {
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last;
        if (match(name) && entry.lengthSync() >= minBytes) return true;
      }
    } catch (_) {}
    return false;
  }

  // 宿主共享源码与清单（三平台共同）。308 补垫片与
  // base/__init__.py：此前 copy_host 漏拷 cachetools/ujson/
  // base/htmlParser 且校验清单也没有，PC 包缺文件却报完整，
  // 社区脚本 import 即挂还查不出。
  check('host/desktop_host.py', 100);
  check('host/spider_runner.py', 100);
  check('host/jsonpath.py', 100);
  check('host/cachetools.py', 100);
  check('host/ujson.py', 100);
  check('host/base/spider.py', 100);
  check('host/base/htmlParser.py', 100);
  check('host/base/__init__.py', 0);
  check('runtime-manifest.json', 10);
  final deps = ['requests', 'bs4', 'Crypto', 'pyquery', 'lxml', 'json5'];
  if (location.executable.toLowerCase().endsWith('.exe')) {
    // Windows：解释器本体小、真身在 python3xx.dll（数 MB）。
    check('python.exe', 10 * 1024);
    if (!anyFile(
      '',
      (name) =>
          RegExp(r'^python3\d+\.dll$', caseSensitive: false).hasMatch(name),
      1024 * 1024,
    )) {
      missing.add('python3xx.dll');
    }
    check('Lib/os.py', 100);
    // 308: slim 曾在 Windows 大小写不敏感下误删此文件，
    // host 首行 import threading 即退（退出码 1 根因）。
    check('Lib/threading.py', 100);
    check('Lib/encodings/__init__.py', 10);
    for (final dep in deps) {
      check('Lib/site-packages/$dep/__init__.py', 10);
    }
  } else {
    // Unix：bin/python3 可能是软链，lengthSync 跟随到真身。
    try {
      final exe = File(location.executable);
      if (!exe.existsSync() || exe.lengthSync() < 10 * 1024) {
        missing.add('bin/python3');
      }
    } catch (_) {
      missing.add('bin/python3');
    }
    if (!anyFile('lib', (name) => name.startsWith('libpython3'), 1024 * 1024)) {
      missing.add('lib/libpython3.*');
    }
    // 标准库目录名随 Python 小版本（python3.12），动态找。
    String? stdlib;
    try {
      for (final entry in Directory('$root/lib').listSync()) {
        if (entry is! Directory) continue;
        final name = entry.uri.pathSegments
            .where((segment) => segment.isNotEmpty)
            .last;
        if (RegExp(r'^python3\.\d+$').hasMatch(name)) {
          stdlib = name;
          break;
        }
      }
    } catch (_) {}
    if (stdlib == null) {
      missing.add('lib/python3.x/');
    } else {
      check('lib/$stdlib/os.py', 100);
      check('lib/$stdlib/encodings/__init__.py', 10);
      for (final dep in deps) {
        check('lib/$stdlib/site-packages/$dep/__init__.py', 10);
      }
    }
  }
  return missing;
}

/// 最近一次 worker 进程退出记录（诊断页用）：退出码、阶段、
/// 站名、stderr 尾巴。stderr 只留尾巴并限长，展示/导出前
/// 由诊断层脱敏。
class PythonWorkerExitRecord {
  const PythonWorkerExitRecord({
    required this.exitCode,
    required this.phase,
    required this.siteName,
    required this.stderrTail,
    required this.at,
  });

  /// 退出码；未知（stdout 先断且等不到退出码）为 null。
  final int? exitCode;

  /// startup=启动即退（运行时损坏嫌疑）；running=执行中退
  /// （脚本崩溃）；idle=空闲时退；killed=我方主动杀
  /// （超时/dispose，不算崩溃）。
  final String phase;
  final String siteName;
  final String stderrTail;
  final DateTime at;

  /// 落盘格式（308）：退出记录只存内存时，用户重启应用后
  /// 诊断页一片空白，维护者拿不到上次启动即退的退出码与
  /// stderr。落盘到应用支持目录，重启后诊断/导出可查。
  Map<String, Object?> toJson() => {
    'exitCode': exitCode,
    'phase': phase,
    'siteName': siteName,
    'stderrTail': stderrTail,
    'at': at.toIso8601String(),
  };

  static PythonWorkerExitRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final at = DateTime.tryParse(raw['at']?.toString() ?? '');
    if (at == null) return null;
    final code = raw['exitCode'];
    return PythonWorkerExitRecord(
      exitCode: code is num ? code.toInt() : null,
      phase: raw['phase']?.toString() ?? 'idle',
      siteName: raw['siteName']?.toString() ?? '',
      stderrTail: raw['stderrTail']?.toString() ?? '',
      at: at,
    );
  }
}

/// 诊断页 Python 运行时状态快照。
class PythonRuntimeDiagnostics {
  const PythonRuntimeDiagnostics({
    required this.found,
    required this.bundled,
    required this.missingFiles,
    required this.runningWorkers,
    required this.lastExit,
  });

  /// 是否定位到运行时（内置或开发兜底）。
  final bool found;
  final bool bundled;

  /// 关键文件缺失清单，空=完整。
  final List<String> missingFiles;

  /// 当前活着的 worker 进程数（0=未启动/已全部退出）。
  final int runningWorkers;
  final PythonWorkerExitRecord? lastExit;

  bool get intact => found && missingFiles.isEmpty;
}

/// 子进程环境净化（308）：用户机器上若装过系统 Python 并设了
/// PYTHONHOME/PYTHONPATH/PYTHONSTARTUP/PYTHONEXECUTABLE，
/// 内置解释器会被带偏到系统标准库/用户脚本，启动即退且
/// 覆盖重装也修不好（环境变量不在安装目录里）。拉起 worker
/// 前剔除这四项（Windows 环境变量名大小写不敏感，按大写比），
/// 并 PYTHONNOUSERSITE=1 不读用户 site-packages，配合
/// `python -s` 双保险。PYTHONUTF8 保留（不用 -I 隔离模式，
/// -I 隐含 -E 会把 PYTHONUTF8 一并忽略，协议中文乱码）。
Map<String, String> pythonWorkerEnvironment(Map<String, String> base) {
  const banned = {
    'PYTHONHOME',
    'PYTHONPATH',
    'PYTHONSTARTUP',
    'PYTHONEXECUTABLE',
  };
  return {
    for (final entry in base.entries)
      if (!banned.contains(entry.key.toUpperCase())) entry.key: entry.value,
    'PYTHONUTF8': '1',
    'PYTHONDONTWRITEBYTECODE': '1',
    'PYTHONNOUSERSITE': '1',
  };
}

/// 诊断页自检结果：真拉起 worker 走 ping 往返，不是只看
/// 文件在不在。message 已分型（缺文件/文件完整但启动失败/
/// 正常），UI 直接展示。
class PythonSelfTestResult {
  const PythonSelfTestResult({required this.ok, required this.message});
  final bool ok;
  final String message;
}

/// 同站连续超时熔断状态机（与安卓 SpiderCircuitBreaker 同口径）：
/// 连续 [threshold] 次超时后打开 [cooldown]，期间快速失败；
/// 冷却到期只放一个探针，探针成功关闭、超时/失败重新打开。
/// 非超时失败不计数；成功清零。clock 可注入便于测试。
class SpiderCircuitBreaker {
  SpiderCircuitBreaker({
    this.threshold = 3,
    this.cooldown = const Duration(seconds: 60),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final int threshold;
  final Duration cooldown;
  final DateTime Function() _clock;
  final _states = <String, _BreakerState>{};

  bool tryAcquire(String key) {
    final state = _states[key];
    if (state == null) return true;
    final now = _clock();
    if (state.openUntil != null && state.openUntil!.isAfter(now)) {
      return false;
    }
    if (state.openUntil != null) {
      if (state.probeInFlight) return false;
      state.probeInFlight = true;
    }
    return true;
  }

  void recordSuccess(String key) => _states.remove(key);

  void recordTimeout(String key) {
    final state = _states.putIfAbsent(key, _BreakerState.new);
    state.probeInFlight = false;
    state.consecutiveTimeouts++;
    if (state.consecutiveTimeouts >= threshold) {
      state.openUntil = _clock().add(cooldown);
    }
  }

  /// 非超时失败：普通状态不计数；探针失败重新打开熔断。
  void recordFailure(String key) {
    final state = _states[key];
    if (state != null && state.probeInFlight) {
      state.probeInFlight = false;
      state.openUntil = _clock().add(cooldown);
    }
  }

  /// 已放行但未真正执行（队列满/排队过期）时释放探针名额。
  void release(String key) {
    _states[key]?.probeInFlight = false;
  }

  Duration cooldownRemaining(String key) {
    final openUntil = _states[key]?.openUntil;
    if (openUntil == null) return Duration.zero;
    final remaining = openUntil.difference(_clock());
    return remaining.isNegative ? Duration.zero : remaining;
  }
}

class _BreakerState {
  var consecutiveTimeouts = 0;
  DateTime? openUntil;
  var probeInFlight = false;
}

/// 有界等待队列门：等待数到顶后新请求快速失败，不无限排队
/// 等满超时。leave 与成功的 tryEnter 一一对应。
class SpiderQueueGate {
  SpiderQueueGate(this.capacity);

  final int capacity;
  var _waiting = 0;

  int get waiting => _waiting;

  bool tryEnter() {
    if (_waiting >= capacity) return false;
    _waiting++;
    return true;
  }

  void leave() {
    if (_waiting > 0) _waiting--;
  }
}

/// 站点亲和槽位：同一站点恒定落同一 worker 进程，保住进程内
/// 实例状态（登录 token/缓存）；FNV-1a 稳定哈希，不依赖
/// String.hashCode 的运行期实现。
int spiderAffinitySlot(String key, int workerCount) {
  var hash = 0x811c9dc5;
  for (final unit in key.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash % workerCount;
}

class _PendingRequest {
  _PendingRequest({
    required this.id,
    required this.slot,
    required this.breakerKey,
    required this.payload,
    required this.op,
    required this.method,
    required this.siteName,
  });

  final int id;
  final int slot;
  final String breakerKey;
  final Map<String, Object?> payload;
  final String op;
  final String method;
  final String siteName;
  final completer = Completer<Object?>();
  Timer? timer;
  var dispatched = false;

  /// 幂等读：进程退出时可自动重拉进程重试一次。播放取链
  /// （playerContent）与未知方法不盲重试，避免重复副作用/
  /// 掩盖脚本状态问题。
  bool get idempotentRead =>
      op == 'validate' ||
      op == 'ping' ||
      const {
        'homeContent',
        'homeVideoContent',
        'categoryContent',
        'detailContent',
        'searchContent',
      }.contains(method);
}

class _PythonWorker {
  Process? process;
  StreamSubscription<String>? stdoutSub;
  StreamSubscription<String>? stderrSub;
  Completer<void>? ready;
  Completer<void>? ping;
  Future<void>? starting;
  _PendingRequest? current;

  /// stderr 环形缓冲（限长）：爬虫 print/堆栈只留尾巴供
  /// 诊断，此前整段丢弃，进程退出无任何线索。
  var stderrTail = '';

  /// 我方主动杀（超时/dispose/握手超时）：退出不算崩溃，
  /// 不覆盖诊断里的最近崩溃记录。
  var intentionalKill = false;

  bool get busy => current != null;

  void appendStderr(String chunk) {
    stderrTail += chunk;
    const cap = 8192;
    if (stderrTail.length > cap) {
      stderrTail = stderrTail.substring(stderrTail.length - cap);
    }
  }
}

/// PC 子进程宿主客户端：多进程池隔离（默认 3 个 worker），
/// 同站亲和同一进程保实例状态；单次调用超时只杀所在进程，
/// 其他站的在飞/排队请求不受连坐（此前单进程串行：一站
/// 死循环，排队请求全部等满 60 秒后随杀进程一起失败）。
/// 等待队列有界快速失败，同站连续超时熔断。
class DesktopPythonSpiderHost {
  DesktopPythonSpiderHost({
    PythonRuntimeLocation? location,
    int workerCount = 3,
    int queueCapacity = 32,
    SpiderCircuitBreaker? circuitBreaker,
  }) : _location = location,
       _workers = List.generate(
         workerCount < 1 ? 1 : workerCount,
         (_) => _PythonWorker(),
       ),
       _gate = SpiderQueueGate(queueCapacity),
       _breaker = circuitBreaker ?? SpiderCircuitBreaker() {
    _liveHosts.add(this);
  }

  /// 活着的宿主实例注册表：升级退出前统一优雅关闭子进程
  /// （exit 硬退出曾留孤儿进程锁 python-runtime 文件，
  /// 覆盖安装混版），诊断页数运行中 worker 也靠它。
  static final _liveHosts = <DesktopPythonSpiderHost>{};
  static PythonWorkerExitRecord? _lastExit;

  /// 测试注入的退出记录文件（生产走应用支持目录）。
  static File? exitRecordFileOverride;

  static Future<File?> _exitRecordFile() async {
    if (exitRecordFileOverride case final file?) return file;
    try {
      final support = await getApplicationSupportDirectory();
      return File('${support.path}/python-last-exit.json');
    } catch (_) {
      return null;
    }
  }

  /// 退出记录落盘（308）：fire-and-forget，写失败不影响
  /// 业务；stderr 尾巴限长后存，展示/导出层再脱敏。
  static void _persistLastExit(PythonWorkerExitRecord record) {
    unawaited(() async {
      try {
        final file = await _exitRecordFile();
        if (file == null) return;
        await file.parent.create(recursive: true);
        await file.writeAsString(jsonEncode(record.toJson()), flush: true);
      } catch (_) {}
    }());
  }

  /// 读回上次会话的退出记录（重启后诊断可查）。本会话已有
  /// 更新的记录时不覆盖。文件不存在/损坏返回现有值。
  static Future<PythonWorkerExitRecord?> loadPersistedLastExit() async {
    if (_lastExit != null) return _lastExit;
    try {
      final file = await _exitRecordFile();
      if (file == null || !await file.exists()) return null;
      final record = PythonWorkerExitRecord.fromJson(
        jsonDecode(await file.readAsString()),
      );
      if (record != null) _lastExit ??= record;
      return _lastExit;
    } catch (_) {
      return null;
    }
  }

  /// 诊断页自检（308）：真 ping——复用活着的宿主，没有就
  /// 临时拉一个 worker 走 ping 往返后关掉。结果文案分型：
  /// 缺文件明示缺什么；文件完整但 ping 失败明示不是缺文件
  /// （杀毒隔离/系统环境嫌疑），不再一律「运行时损坏」。
  static Future<PythonSelfTestResult> selfTest() async {
    await loadPersistedLastExit();
    final diag = diagnostics();
    if (!diag.found) {
      return PythonSelfTestResult(
        ok: false,
        message: tr('自检失败：未找到内置 Python 运行时，请重装应用恢复'),
      );
    }
    if (diag.missingFiles.isNotEmpty) {
      return PythonSelfTestResult(
        ok: false,
        message: tr('自检失败：运行时文件缺失（缺 {0}），请重装应用恢复', [
          diag.missingFiles.take(5).join(tr('、')),
        ]),
      );
    }
    // 始终临时宿主真测启动：复用活宿主时 ping 会排在长脚本
    // 后面，队列超时误报「启动失败」。临时进程与业务 worker
    // 互不干扰，测完即关。
    // 定位沿用活宿主的（开发兜底注入时 diagnostics 认它），
    // 没有活宿主则临时宿主自行 locate 内置运行时。
    final temporary = DesktopPythonSpiderHost(
      location: _liveHosts.isEmpty ? null : _liveHosts.first._location,
      workerCount: 1,
    );
    final host = temporary;
    try {
      await host.request('ping', timeout: const Duration(seconds: 30));
      return PythonSelfTestResult(
        ok: true,
        message: tr('自检通过：Python 运行时可正常启动并响应'),
      );
    } on PythonSpiderHostFailure catch (_) {
      final exit = diagnostics().lastExit;
      return PythonSelfTestResult(
        ok: false,
        message: tr(
          '自检失败：运行时文件完整但启动失败{0}，可能是杀毒软件隔离了运行时文件或系统环境问题，请把诊断报告发给维护者，或干净重装（卸载时不勾清数据，删残留安装文件夹后重装）',
          [
            exit?.exitCode == null ? '' : tr('（退出码 {0}）', [exit!.exitCode]),
          ],
        ),
      );
    } catch (_) {
      return PythonSelfTestResult(
        ok: false,
        message: tr('自检失败：运行时文件完整但启动失败，请导出诊断报告发给维护者'),
      );
    } finally {
      await temporary.dispose();
    }
  }

  /// 升级/退出前优雅关闭全部 Python worker（关 stdin 等
  /// 进程自己退，超时强杀），不留孤儿锁文件。
  static Future<void> disposeAll() async {
    final hosts = _liveHosts.toList();
    await Future.wait([for (final host in hosts) host.dispose()]);
  }

  /// 诊断快照：运行时定位+完整性+运行中 worker+最近退出。
  /// 不拉起进程（未启动就如实报未启动）。
  static PythonRuntimeDiagnostics diagnostics() {
    PythonRuntimeLocation? location;
    for (final host in _liveHosts) {
      location = host._location;
      if (location != null) break;
    }
    location ??= locatePythonRuntime();
    var running = 0;
    for (final host in _liveHosts) {
      running += host._workers.where((w) => w.process != null).length;
    }
    return PythonRuntimeDiagnostics(
      found: location != null,
      bundled: location?.bundled ?? false,
      missingFiles: location == null
          ? const []
          : pythonRuntimeMissingFiles(location),
      runningWorkers: running,
      lastExit: _lastExit,
    );
  }

  PythonRuntimeLocation? _location;
  final List<_PythonWorker> _workers;
  final SpiderQueueGate _gate;
  final SpiderCircuitBreaker _breaker;
  final _queue = <_PendingRequest>[];
  var _nextId = 1;
  var _disposed = false;

  bool get available => (_location ??= locatePythonRuntime()) != null;
  bool get bundled => _location?.bundled ?? false;

  Future<void> _ensureStarted(_PythonWorker worker) {
    if (worker.process != null) return Future.value();
    return worker.starting ??= _start(
      worker,
    ).whenComplete(() => worker.starting = null);
  }

  Future<void> _start(_PythonWorker worker) async {
    final location = _location ??= locatePythonRuntime();
    if (location == null) {
      throw PythonSpiderHostFailure(
        tr('本机缺少内置 Python 运行时，请重装应用后重试'),
        kind: PythonHostFailureKind.runtimeBroken,
        processExited: true,
      );
    }
    // 拉起前完整性预检：混版残缺直接明示缺什么+重装引导，
    // 不等进程启动即退再让用户猜。processExited=true 让
    // 读操作走统一重试路径（重试仍缺则报此错）。
    final missing = pythonRuntimeMissingFiles(location);
    if (missing.isNotEmpty) {
      DiaryService.add('[Python] 运行时关键文件缺失：${missing.join(', ')}');
      throw PythonSpiderHostFailure(
        tr('内置 Python 运行时损坏（缺 {0}），请重装应用后重试', [missing.take(3).join(tr('、'))]),
        kind: PythonHostFailureKind.runtimeBroken,
        processExited: true,
      );
    }
    final Process process;
    try {
      // 308 环境净化 + cwd 固定运行时根：系统 PYTHONHOME/
      // PYTHONPATH 等不再带偏内置解释器；脚本相对路径读写
      // 不再随 App 启动目录漂移。-s 不读用户 site-packages
      // （与 PYTHONNOUSERSITE 双保险），不用 -I（会忽略
      // PYTHONUTF8）。开发兜底无运行时根，cwd 落宿主目录。
      process = await Process.start(
        location.executable,
        ['-s', '-u', location.hostScript],
        environment: pythonWorkerEnvironment(Platform.environment),
        workingDirectory: location.root.isNotEmpty
            ? location.root
            : File(location.hostScript).parent.path,
      );
    } catch (_) {
      throw PythonSpiderHostFailure(
        tr('内置 Python 运行时文件完整但启动失败，可能是杀毒软件隔离了运行时文件，请查看设置诊断后重装应用'),
        kind: PythonHostFailureKind.runtimeBroken,
        processExited: true,
      );
    }
    worker.process = process;
    worker.intentionalKill = false;
    worker.stderrTail = '';
    final ready = Completer<void>();
    worker.ready = ready;
    worker.stdoutSub = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            final decoded = _tryJson(line);
            if (decoded is! Map) return;
            final id = decoded['id'];
            if (id == 0) {
              if (!ready.isCompleted) ready.complete();
              return;
            }
            if (id == -1) {
              final ping = worker.ping;
              if (ping != null && !ping.isCompleted) {
                if (decoded['ok'] == true) {
                  ping.complete();
                } else {
                  ping.completeError(
                    PythonSpiderHostFailure(
                      tr('内置 Python 运行时文件完整但自检失败，可能是杀毒软件隔离了运行时文件，请查看设置诊断后重装应用'),
                      kind: PythonHostFailureKind.runtimeBroken,
                      processExited: true,
                    ),
                  );
                }
              }
              return;
            }
            final pending = worker.current;
            if (pending == null || pending.id != id) return;
            worker.current = null;
            pending.timer?.cancel();
            if (decoded['ok'] == true) {
              _breaker.recordSuccess(pending.breakerKey);
              if (!pending.completer.isCompleted) {
                pending.completer.complete(decoded['result']);
              }
            } else {
              _breaker.recordFailure(pending.breakerKey);
              if (!pending.completer.isCompleted) {
                pending.completer.completeError(
                  PythonSpiderHostFailure(
                    decoded['error']?.toString() ?? tr('Python 爬虫执行失败'),
                  ),
                );
              }
            }
            _pump(worker);
          },
          onDone: () => _onStdoutClosed(worker, process),
          onError: (_) => _onStdoutClosed(worker, process),
        );
    // 爬虫 print 与堆栈走 stderr：环形缓冲留尾巴供诊断，
    // 不进 UI 原文（诊断页展示前脱敏）。
    worker.stderrSub = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(worker.appendStderr, onError: (_) {});
    unawaited(
      process.exitCode.then(
        (code) => _onProcessGone(worker, process, exitCode: code),
      ),
    );
    try {
      await ready.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () {
          _kill(worker, process);
          throw PythonSpiderHostFailure(
            tr('内置 Python 运行时文件完整但启动超时，可能是杀毒软件隔离了运行时文件，请查看设置诊断后重装应用'),
            kind: PythonHostFailureKind.runtimeBroken,
            processExited: true,
          );
        },
      );
      // 启动 ping 自检：ready 只证明宿主 import 完，ping
      // 往返证明协议通道真通（混版 host/spider_runner
      // 不匹配时在此暴露，而不是第一站请求才挂）。
      final ping = Completer<void>();
      worker.ping = ping;
      process.stdin.writeln(jsonEncode({'id': -1, 'op': 'ping'}));
      await process.stdin.flush();
      await ping.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          _kill(worker, process);
          throw PythonSpiderHostFailure(
            tr('内置 Python 运行时文件完整但自检超时，可能是杀毒软件隔离了运行时文件，请查看设置诊断后重装应用'),
            kind: PythonHostFailureKind.runtimeBroken,
            processExited: true,
          );
        },
      );
    } finally {
      worker.ping = null;
      if (identical(worker.ready, ready)) worker.ready = null;
    }
  }

  /// stdout 先断（进程多半正在退）：短等退出码再结算，
  /// 诊断能记到真退出码；等不到按未知退出码结算并强杀
  /// 防挂死进程占槽。
  void _onStdoutClosed(_PythonWorker worker, Process process) {
    if (!identical(worker.process, process)) return;
    unawaited(() async {
      int? code;
      try {
        code = await process.exitCode.timeout(const Duration(seconds: 2));
      } catch (_) {
        try {
          process.kill(ProcessSignal.sigkill);
        } catch (_) {}
      }
      _onProcessGone(worker, process, exitCode: code);
    }());
  }

  void _onProcessGone(_PythonWorker worker, Process process, {int? exitCode}) {
    if (!identical(worker.process, process)) return;
    worker.process = null;
    unawaited(worker.stdoutSub?.cancel());
    worker.stdoutSub = null;
    unawaited(worker.stderrSub?.cancel());
    worker.stderrSub = null;
    final intentional = worker.intentionalKill;
    worker.intentionalKill = false;
    final ready = worker.ready;
    worker.ready = null;
    final ping = worker.ping;
    worker.ping = null;
    final pending = worker.current;
    worker.current = null;
    final starting =
        (ready != null && !ready.isCompleted) ||
        (ping != null && !ping.isCompleted);
    // 退出记录+诊断日志：阶段分型（启动即退=运行时损坏
    // 嫌疑，执行中退=脚本崩溃），我方主动杀不覆盖崩溃
    // 记录。stderr 尾巴只进诊断记录，日志行不带原文
    // （可能含地址/凭据），展示层脱敏。
    if (!intentional) {
      final phase = starting
          ? 'startup'
          : pending != null
          ? 'running'
          : 'idle';
      _lastExit = PythonWorkerExitRecord(
        exitCode: exitCode,
        phase: phase,
        siteName: pending?.siteName ?? '',
        stderrTail: worker.stderrTail,
        at: DateTime.now(),
      );
      // 308 落盘：重启后诊断/导出仍能查到这次退出。
      _persistLastExit(_lastExit!);
      DiaryService.add(
        '[Python] worker 退出 phase=$phase exitCode=${exitCode ?? '?'}'
        '${pending != null && pending.siteName.isNotEmpty ? ' site=${pending.siteName}' : ''}'
        ' stderrBytes=${worker.stderrTail.length}',
      );
    }
    if (ready != null && !ready.isCompleted) {
      ready.completeError(
        PythonSpiderHostFailure(
          tr('内置 Python 运行时文件完整但启动即退出（退出码 {0}），可能是杀毒软件隔离了运行时文件，请查看设置诊断后重装应用', [
            exitCode ?? '?',
          ]),
          kind: PythonHostFailureKind.runtimeBroken,
          exitCode: exitCode,
          processExited: true,
        ),
      );
    }
    if (ping != null && !ping.isCompleted) {
      ping.completeError(
        PythonSpiderHostFailure(
          tr('内置 Python 运行时文件完整但启动即退出（退出码 {0}），可能是杀毒软件隔离了运行时文件，请查看设置诊断后重装应用', [
            exitCode ?? '?',
          ]),
          kind: PythonHostFailureKind.runtimeBroken,
          exitCode: exitCode,
          processExited: true,
        ),
      );
    }
    if (pending != null && !pending.completer.isCompleted) {
      pending.timer?.cancel();
      _breaker.recordFailure(pending.breakerKey);
      // 启动阶段退（请求还没真正执行）按运行时损坏；
      // 执行中退按脚本崩溃带站名。读操作上层会自动
      // 重拉重试一次，仍失败才把此错给 UI。
      pending.completer.completeError(
        starting
            ? PythonSpiderHostFailure(
                tr(
                  '内置 Python 运行时文件完整但启动即退出（退出码 {0}），可能是杀毒软件隔离了运行时文件，请查看设置诊断后重装应用',
                  [exitCode ?? '?'],
                ),
                kind: PythonHostFailureKind.runtimeBroken,
                exitCode: exitCode,
                processExited: true,
              )
            : PythonSpiderHostFailure(
                pending.siteName.isEmpty
                    ? tr('Python 脚本执行中崩溃（退出码 {0}），请重试', [exitCode ?? '?'])
                    : tr('站点「{0}」Python 脚本执行中崩溃（退出码 {1}），请重试', [
                        pending.siteName,
                        exitCode ?? '?',
                      ]),
                kind: PythonHostFailureKind.scriptCrash,
                exitCode: exitCode,
                processExited: true,
              ),
      );
    }
    _pump(worker);
  }

  void _kill(_PythonWorker worker, Process process) {
    worker.intentionalKill = true;
    try {
      process.kill(ProcessSignal.sigkill);
    } catch (_) {}
    _onProcessGone(worker, process);
  }

  /// 把本槽位队列头派给空闲 worker；其他槽位的请求不抢占，
  /// 保同站实例亲和。worker 忙或队列无本槽请求时无操作。
  void _pump(_PythonWorker worker) {
    if (_disposed || worker.busy) return;
    final slot = _workers.indexOf(worker);
    final index = _queue.indexWhere((pending) => pending.slot == slot);
    if (index < 0) return;
    final pending = _queue.removeAt(index);
    _gate.leave();
    pending.dispatched = true;
    worker.current = pending;
    unawaited(_dispatch(worker, pending));
  }

  Future<void> _dispatch(_PythonWorker worker, _PendingRequest pending) async {
    try {
      await _ensureStarted(worker);
    } catch (failure) {
      if (identical(worker.current, pending)) worker.current = null;
      pending.timer?.cancel();
      // 进程退出时 _onProcessGone 已结算 pending 并记账，
      // 这里只补未结算的（完整性预检/启动异常）。
      if (!pending.completer.isCompleted) {
        _breaker.recordFailure(pending.breakerKey);
        pending.completer.completeError(
          failure is PythonSpiderHostFailure
              ? failure
              : PythonSpiderHostFailure(
                  tr('内置 Python 运行时文件完整但启动失败，可能是杀毒软件隔离了运行时文件，请查看设置诊断后重装应用'),
                  kind: PythonHostFailureKind.runtimeBroken,
                  processExited: true,
                ),
        );
      }
      _pump(worker);
      return;
    }
    // 启动期间已超时被摘除/杀进程：不再往死进程写请求。
    if (!identical(worker.current, pending) || pending.completer.isCompleted) {
      return;
    }
    final process = worker.process;
    if (process == null) {
      worker.current = null;
      pending.timer?.cancel();
      _breaker.recordFailure(pending.breakerKey);
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(
          PythonSpiderHostFailure(
            tr('内置 Python 运行时文件完整但启动即退出，可能是杀毒软件隔离了运行时文件，请查看设置诊断后重装应用'),
            kind: PythonHostFailureKind.runtimeBroken,
            processExited: true,
          ),
        );
      }
      _pump(worker);
      return;
    }
    try {
      process.stdin.writeln(jsonEncode(pending.payload));
      await process.stdin.flush();
    } catch (_) {
      // 写 stdin 失败=进程已退且请求未送达，脚本没跑过，
      // 读操作重试安全；分型按运行时损坏。
      if (identical(worker.current, pending)) worker.current = null;
      pending.timer?.cancel();
      _breaker.recordFailure(pending.breakerKey);
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(
          PythonSpiderHostFailure(
            tr('内置 Python 运行时文件完整但启动即退出，可能是杀毒软件隔离了运行时文件，请查看设置诊断后重装应用'),
            kind: PythonHostFailureKind.runtimeBroken,
            processExited: true,
          ),
        );
      }
      _kill(worker, process);
    }
  }

  void _onTimeout(_PendingRequest pending) {
    if (pending.completer.isCompleted) return;
    if (!pending.dispatched) {
      // 还在排队就过期是池子忙，不记站点的超时账。
      _queue.remove(pending);
      _gate.leave();
      _breaker.release(pending.breakerKey);
      pending.completer.completeError(
        PythonSpiderHostFailure(tr('Python 爬虫排队超时，已跳过该站点')),
      );
      return;
    }
    final worker = _workers[pending.slot];
    if (identical(worker.current, pending)) worker.current = null;
    _breaker.recordTimeout(pending.breakerKey);
    pending.completer.completeError(
      PythonSpiderHostFailure(tr('Python 爬虫执行超时，已跳过该站点')),
    );
    // 超时多半是爬虫死循环/长网络等待：只杀所在进程，
    // 同槽后续请求在新进程继续，其他槽完全不受影响。
    final process = worker.process;
    if (process != null) {
      _kill(worker, process);
    } else {
      _pump(worker);
    }
  }

  Future<Object?> request(
    String op, {
    String scriptPath = '',
    String ext = '',
    String method = '',
    List<Object?> args = const [],
    String siteKey = '',
    String siteName = '',
    Duration timeout = const Duration(seconds: 60),
  }) {
    return _guarded(
      _requestWithRetry(
        op,
        scriptPath: scriptPath,
        ext: ext,
        method: method,
        args: args,
        siteKey: siteKey,
        siteName: siteName,
        timeout: timeout,
      ),
    );
  }

  Future<Object?> _requestWithRetry(
    String op, {
    String scriptPath = '',
    String ext = '',
    String method = '',
    List<Object?> args = const [],
    String siteKey = '',
    String siteName = '',
    Duration timeout = const Duration(seconds: 60),
  }) async {
    try {
      return await _requestOnce(
        op,
        scriptPath: scriptPath,
        ext: ext,
        method: method,
        args: args,
        siteKey: siteKey,
        siteName: siteName,
        timeout: timeout,
      );
    } on PythonSpiderHostFailure catch (failure) {
      // 进程退出自动恢复：幂等读（home/category/detail/
      // search/validate）重拉进程重试一次，孤儿进程/混版
      // 一次性故障自愈，不再把「已退出」直接甩给用户；
      // 播放取链等非幂等不盲重试。重试仍失败才报错。
      // 串行口径不破：重试经同一队列/亲和槽重新入队。
      final probe = _PendingRequest(
        id: 0,
        slot: 0,
        breakerKey: '',
        payload: const {},
        op: op,
        method: method,
        siteName: siteName,
      );
      if (!failure.processExited || !probe.idempotentRead || _disposed) {
        rethrow;
      }
      DiaryService.add(
        '[Python] 进程退出后自动重试一次 op=$op method=$method'
        '${siteName.isNotEmpty ? ' site=$siteName' : ''}',
      );
      return _requestOnce(
        op,
        scriptPath: scriptPath,
        ext: ext,
        method: method,
        args: args,
        siteKey: siteKey,
        siteName: siteName,
        timeout: timeout,
        isRetry: true,
      );
    }
  }

  Future<Object?> _requestOnce(
    String op, {
    String scriptPath = '',
    String ext = '',
    String method = '',
    List<Object?> args = const [],
    String siteKey = '',
    String siteName = '',
    Duration timeout = const Duration(seconds: 60),
    bool isRetry = false,
  }) {
    if (_disposed) {
      return _guarded(
        Future.error(PythonSpiderHostFailure(tr('Python 运行时已退出，请重试'))),
      );
    }
    // validate 与正式调用分开熔断计数，同安卓口径。
    final affinityKey = siteKey.isEmpty ? scriptPath : '$siteKey|$scriptPath';
    final breakerKey = op == 'validate'
        ? 'validate|$scriptPath'
        : 'call|$affinityKey';
    // 重试不重新过熔断门：首次失败可能已把探针重开，
    // 再拦会把运行时损坏明示换成熔断话术；重试结果照常
    // 记账（成功清零、失败维持）。
    if (!isRetry && !_breaker.tryAcquire(breakerKey)) {
      final waitSeconds =
          (_breaker.cooldownRemaining(breakerKey).inMilliseconds + 999) ~/ 1000;
      return _guarded(
        Future.error(
          PythonSpiderHostFailure(
            tr('该站点连续超时已暂时熔断，约 {0} 秒后自动重试', [waitSeconds]),
          ),
        ),
      );
    }
    if (!_gate.tryEnter()) {
      _breaker.release(breakerKey);
      return _guarded(
        Future.error(PythonSpiderHostFailure(tr('Python 爬虫执行队列已满，请稍后重试'))),
      );
    }
    final id = _nextId++;
    final pending = _PendingRequest(
      id: id,
      slot: spiderAffinitySlot(affinityKey, _workers.length),
      breakerKey: breakerKey,
      op: op,
      method: method,
      siteName: siteName,
      payload: {
        'id': id,
        'op': op,
        'scriptPath': scriptPath,
        'ext': ext,
        'method': method,
        'args': args,
        'siteKey': siteKey,
      },
    );
    // 超时从入队起算（含排队）：排队过期快速失败不执行，
    // 执行超时只杀所在 worker 进程。
    pending.timer = Timer(timeout, () => _onTimeout(pending));
    _queue.add(pending);
    _pump(_workers[pending.slot]);
    return _guarded(pending.completer.future);
  }

  /// 调用方可能先并发等别的请求、之后才 await 本次结果（慢站与
  /// 快站并行是常态）：超时/熔断错误若在挂监听前就完成，zone 会
  /// 把它报成未处理异步错误。ignore() 只免除未处理报告，后挂的
  /// await 仍照常收到同一个错误，不吞错。
  Future<Object?> _guarded(Future<Object?> future) {
    future.ignore();
    return future;
  }

  Future<void> validate(String scriptPath, {String siteName = ''}) async {
    await request('validate', scriptPath: scriptPath, siteName: siteName);
  }

  /// 返回爬虫原始 JSON 字符串（与安卓通道 call 同契约）。
  Future<String> call(
    String scriptPath, {
    required String ext,
    required String method,
    required List<Object?> args,
    String siteKey = '',
    String siteName = '',
  }) async {
    final result = await request(
      'call',
      scriptPath: scriptPath,
      ext: ext,
      method: method,
      args: args,
      siteKey: siteKey,
      siteName: siteName,
    );
    return result?.toString() ?? '';
  }

  /// 优雅关闭：结算在飞/排队请求，关 stdin 让宿主进程
  /// 自己退出（desktop_host 读到 EOF 结束），2 秒不退
  /// 再强杀。升级 exit 前必须走这里，不留孤儿进程锁
  /// python-runtime 文件致覆盖安装混版。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _liveHosts.remove(this);
    for (final pending in _queue) {
      pending.timer?.cancel();
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(
          PythonSpiderHostFailure(tr('Python 运行时已退出，请重试')),
        );
      }
    }
    _queue.clear();
    final waits = <Future<void>>[];
    for (final worker in _workers) {
      final pending = worker.current;
      worker.current = null;
      pending?.timer?.cancel();
      if (pending != null && !pending.completer.isCompleted) {
        pending.completer.completeError(
          PythonSpiderHostFailure(tr('Python 运行时已退出，请重试')),
        );
      }
      final process = worker.process;
      if (process == null) continue;
      worker.intentionalKill = true;
      waits.add(() async {
        try {
          await process.stdin.close();
        } catch (_) {}
        try {
          await process.exitCode.timeout(const Duration(seconds: 2));
        } catch (_) {
          try {
            process.kill(ProcessSignal.sigkill);
          } catch (_) {}
        }
        _onProcessGone(worker, process);
      }());
    }
    await Future.wait(waits);
  }
}

Object? _tryJson(String text) {
  try {
    return jsonDecode(text);
  } catch (_) {
    return null;
  }
}
