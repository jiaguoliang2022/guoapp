import 'app_language.dart';
import 'crash_evidence.dart';
import 'python_spider_host.dart';

/// 诊断报告脱敏与结构化摘要（纯函数，可单测）。
///
/// 复制/分享诊断前统一走这里：接口/订阅地址、token、cookie、账号密码、
/// 本地路径中的敏感段一律替换为占位符，宁可多藏不可漏。摘要只带当前源
/// 名字、代理开/关与模式、最近错误的人话归因，不带任何地址。

String get _hidden => '[${tr('已隐藏')}]';
String get _hiddenAddress => '[${tr('地址已隐藏')}]';
String get _hiddenPath => '[${tr('本地路径已隐藏')}]';
String get _hiddenAccount => '[${tr('账号已隐藏')}]';

// Cookie / Set-Cookie 整行值（含分号分隔的多段）先藏。
final _cookieHeader = RegExp(
  r'\b((?:set-)?cookie\s*[:=])[^\n]*',
  caseSensitive: false,
);
// Authorization: Bearer/Basic xxx。
final _authorization = RegExp(
  r'\b(authorization\s*[:=]\s*)(?:bearer|basic|token)?\s*\S+',
  caseSensitive: false,
);
// 任意 scheme:// 地址（接口、订阅、节点链接、代理、本地回环都算）。
final _url = RegExp(r'''[a-zA-Z][a-zA-Z0-9+.-]*://[^\s<>"'\)）\]】，。；：、]+''');
// 无 scheme 的裸域名/路径（如 sub.example.com/link/xxx）。
final _bareHostPath = RegExp(
  r'''\b(?:[a-zA-Z0-9-]+\.)+(?:com|net|org|cn|io|xyz|top|site|link|me|cc|tv|app|dev|cloud|info|biz|online|store|pro|vip|live|fun|icu|shop|work|world|today|life|one|run|gg|co|us|uk|de|jp|kr|hk|tw|sg)(?::\d+)?/[^\s<>"'\)）\]】，。；：、]*''',
  caseSensitive: false,
);
// 敏感键值对：token=、"password":、密码：、订阅地址= 等。
final _sensitiveKeyValue = RegExp(
  r'''(^|[^\w-])("?(?:[\w-]*(?:token|cookie|password|passwd|secret|credential|session)[\w-]*|api[_-]?key|access[_-]?key|private[_-]?key|auth|authorization|username|account|pwd|sign|signature|subscription|密码|令牌|密钥|账号|账户|订阅地址|接口地址|代理地址|配置地址)"?\s*[:=：]\s*)("[^"]*"|'[^']*'|[^\s,;，；]+)''',
  caseSensitive: false,
);
// 独立出现的 Bearer/Basic 令牌。
final _bearer = RegExp(r'\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]+');
// JWT 与常见令牌前缀。
final _jwt = RegExp(r'\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+');
final _knownToken = RegExp(
  r'\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{16,}|xox[baprs]-[A-Za-z0-9-]{10,})',
);
// 邮箱与手机号（常作账号）。
final _email = RegExp(r'[\w.+-]+@[\w-]+(?:\.[\w-]+)+');
final _phone = RegExp(r'(^|[^\d])1[3-9]\d{9}(?!\d)');
// 本地路径：Windows 盘符/UNC、Unix 敏感根目录、~/ 相对家目录。
final _windowsPath = RegExp(
  r'''[a-zA-Z]:\\[^\s"'<>|，。；）)\]]+|\\\\[^\s"'<>|，。；）)\]]+''',
);
final _unixPath = RegExp(
  r'''/(?:home|Users|root|data|storage|sdcard|private|var/folders|mnt|media|tmp)/[^\s"'<>:,;，。；）)\]]+''',
);
final _homePath = RegExp(r'''(^|\s)~/[^\s"'<>:,;，。；）)\]]+''');
// 裸的长不透明串（疑似令牌/签名）：40+ 位字母数字混合，或 32+ 位十六进制。
final _longOpaque = RegExp(r'\b[A-Za-z0-9_-]{40,}\b');
final _longHex = RegExp(r'\b[0-9a-fA-F]{32,}\b');

bool _mixedAlphanumeric(String value) =>
    RegExp(r'[A-Za-z]').hasMatch(value) && RegExp(r'\d').hasMatch(value);

/// 把任意日志文本脱敏。顺序：先整行/整段（cookie、地址、路径），
/// 再键值对与裸令牌，避免残段漏网。
String redactSensitiveText(String text) {
  var result = text;
  result = result.replaceAllMapped(
    _cookieHeader,
    (match) => '${match[1]} $_hidden',
  );
  result = result.replaceAllMapped(
    _authorization,
    (match) => '${match[1]}$_hidden',
  );
  result = result.replaceAll(_url, _hiddenAddress);
  result = result.replaceAll(_bareHostPath, _hiddenAddress);
  result = result.replaceAllMapped(
    _sensitiveKeyValue,
    (match) => '${match[1]}${match[2]}$_hidden',
  );
  result = result.replaceAllMapped(_bearer, (match) => '${match[1]} $_hidden');
  result = result.replaceAll(_jwt, _hidden);
  result = result.replaceAll(_knownToken, _hidden);
  result = result.replaceAll(_email, _hiddenAccount);
  result = result.replaceAllMapped(
    _phone,
    (match) => '${match[1]}$_hiddenAccount',
  );
  result = result.replaceAll(_windowsPath, _hiddenPath);
  result = result.replaceAll(_unixPath, _hiddenPath);
  result = result.replaceAllMapped(
    _homePath,
    (match) => '${match[1]}$_hiddenPath',
  );
  result = result.replaceAllMapped(
    _longOpaque,
    (match) => _mixedAlphanumeric(match[0]!) ? _hidden : match[0]!,
  );
  result = result.replaceAllMapped(
    _longHex,
    (match) => _mixedAlphanumeric(match[0]!) ? _hidden : match[0]!,
  );
  return result;
}

/// 代理出口状态人话：只报开/关与模式，绝不带订阅/代理地址与节点名。
String proxyStatusText(String mode, {bool mihomoRunning = false}) =>
    switch (mode) {
      'direct' => tr('关（直连）'),
      'manual' => tr('开（手动代理）'),
      'mihomo' => mihomoRunning ? tr('开（mihomo 内核运行中）') : tr('mihomo 内核未运行'),
      'auto' => tr('自动（跟随系统代理，未配置时直连）'),
      _ => tr('未知'),
    };

final _failureMark = RegExp(
  r'失败|异常|错误|崩溃|闪退|超时|error|fail|exception|crash|panic|timeout|timed out|http [45]\d\d',
  caseSensitive: false,
);
final _clockPrefix = RegExp(r'^\[(\d{2}:\d{2}:\d{2}(?:\.\d)?)\]');

/// 最近一次错误的一句人话归因。不回引原文，避免把地址/令牌带进摘要。
String humanizeRecentError(List<String> entries) {
  String? latest;
  for (final entry in entries.reversed) {
    if (_failureMark.hasMatch(entry)) {
      latest = entry;
      break;
    }
  }
  if (latest == null) return tr('最近未发现明显错误');
  final text = latest.toLowerCase();
  final reason = switch (text) {
    _
        when text.contains('崩溃') ||
            text.contains('闪退') ||
            text.contains('crash') ||
            text.contains('panic') =>
      tr('最近一次问题像是应用崩溃，附上日志可定位'),
    _ when text.contains('403') => tr('服务器拒绝了请求（403），多为防盗链、地区限制或登录状态失效'),
    _ when text.contains('404') => tr('请求的内容不存在（404），多为线路或资源已失效'),
    _ when RegExp(r'\b5\d\d\b').hasMatch(text) => tr(
      '服务器暂时出错（5xx），可稍后重试或换一条线路',
    ),
    _
        when text.contains('超时') ||
            text.contains('timeout') ||
            text.contains('timed out') =>
      tr('连接超时，多为网络慢或源站无响应'),
    _
        when text.contains('dns') ||
            text.contains('域名') ||
            text.contains('unknown host') ||
            text.contains('name resolution') =>
      tr('域名解析失败，多为网络或 DNS 问题'),
    _
        when text.contains('证书') ||
            text.contains('certificate') ||
            text.contains('ssl') ||
            text.contains('tls') =>
      tr('安全连接（证书）校验失败，多为系统时间不对或网络被拦截'),
    _
        when text.contains('connection refused') ||
            text.contains('connection reset') ||
            text.contains('连接被拒') ||
            text.contains('连接重置') ||
            text.contains('socket') =>
      tr('连接被中断，多为网络不稳或代理出口问题'),
    _
        when text.contains('代理') ||
            text.contains('proxy') ||
            text.contains('mihomo') =>
      tr('代理出口异常，检查代理模式与内核状态'),
    _
        when text.contains('解析') ||
            text.contains('parse') ||
            text.contains('json') ||
            text.contains('格式') =>
      tr('返回数据解析失败，多为接口格式变化'),
    _
        when text.contains('存储') ||
            text.contains('落盘') ||
            text.contains('磁盘') ||
            text.contains('no space') ||
            text.contains('空间不足') =>
      tr('本地存储写入失败，检查剩余空间'),
    _ when text.contains('权限') || text.contains('permission') => tr(
      '权限不足，检查应用的存储/文件访问权限',
    ),
    _ => tr('最近有一次操作失败，详情见下方日志（已脱敏）'),
  };
  final clock = _clockPrefix.firstMatch(latest)?[1];
  return clock == null ? reason : tr('{0}（{1}）', [reason, clock]);
}

/// Python 运行时状态文案（308）：诊断页与导出报告共用同一份，
/// 分型明示——未找到/缺文件（损坏）/文件完整但启动失败
/// （最近启动即退，杀毒隔离嫌疑）/正常运行/文件完整未启动。
/// 最近退出带时间（落盘记录重启后仍可查）与脱敏 stderr 尾巴。
String pythonRuntimeStatusText(PythonRuntimeDiagnostics diag) {
  final lines = <String>[];
  final exit = diag.lastExit;
  if (!diag.found) {
    lines.add(tr('未找到内置运行时，请重装应用恢复'));
  } else if (diag.missingFiles.isNotEmpty) {
    lines.add(
      tr('运行时损坏，缺 {0}，请重装应用恢复', [diag.missingFiles.take(5).join(tr('、'))]),
    );
  } else if (diag.runningWorkers > 0) {
    lines.add(tr('正常（{0} 个进程运行中）', [diag.runningWorkers]));
  } else if (exit != null && exit.phase == 'startup') {
    lines.add(
      tr('文件完整但启动失败，可能是杀毒软件隔离了运行时文件；可点自检复核，或干净重装（卸载时不勾清数据，删残留安装文件夹后重装）'),
    );
  } else {
    lines.add(tr('文件完整，未启动（打开 Python 站点时自动拉起）'));
  }
  if (exit != null) {
    final phase = switch (exit.phase) {
      'startup' => tr('启动即退'),
      'running' => tr('执行中退出'),
      _ => tr('空闲时退出'),
    };
    String two(int value) => value.toString().padLeft(2, '0');
    final at = exit.at;
    final stamp =
        '${at.year}-${two(at.month)}-${two(at.day)} '
        '${two(at.hour)}:${two(at.minute)}:${two(at.second)}';
    lines.add(
      tr('最近退出：{0}，{1}，退出码 {2}{3}', [
        stamp,
        phase,
        exit.exitCode ?? '?',
        exit.siteName.isEmpty
            ? ''
            : tr('，站点「{0}」', [redactSensitiveText(exit.siteName)]),
      ]),
    );
    final tail = exit.stderrTail.trim();
    if (tail.isNotEmpty) {
      final clipped = tail.length > 500
          ? tail.substring(tail.length - 500)
          : tail;
      lines.add(tr('stderr 尾巴（已脱敏）：{0}', [redactSensitiveText(clipped)]));
    }
  }
  return lines.join('\n');
}

/// 结构化诊断报告：摘要在前（源只名字、代理只模式、错误只归因），
/// 其后是脱敏后的完整日志。所有插值都再过一遍脱敏兜底。
String buildDiagnosticsReport({
  required String version,
  required String platform,
  required String sourceName,
  required String proxyStatus,
  required List<String> entries,
  List<CrashRecordSummary> crashes = const [],

  /// Python 运行时段（308，桌面端传入；手机/TV 无子进程
  /// 运行时传 null 不摆空段）。内容由 pythonRuntimeStatusText
  /// 生成，已脱敏，这里再过一遍兜底。
  String? pythonStatus,
}) {
  final source = sourceName.trim().isEmpty ? tr('未选择') : sourceName.trim();
  final lines = <String>[
    tr('糖果诊断报告（已脱敏）'),
    tr('版本：{0}', [redactSensitiveText(version)]),
    tr('平台：{0}', [redactSensitiveText(platform)]),
    tr('当前源：{0}', [redactSensitiveText(source)]),
    tr('代理出口：{0}', [redactSensitiveText(proxyStatus)]),
    tr('最近错误：{0}', [humanizeRecentError(entries)]),
    if (pythonStatus != null && pythonStatus.trim().isNotEmpty)
      tr('Python 运行时：{0}', [redactSensitiveText(pythonStatus.trim())]),
    // 崩溃证据摘要：时间/原因人话/版本，逐行脱敏，不带堆栈与地址。
    if (crashes.isEmpty)
      tr('最近崩溃：暂无崩溃记录')
    else ...[
      tr('最近崩溃（{0} 条）：', [crashes.length]),
      for (final crash in crashes.take(5))
        '- ${redactSensitiveText(crash.formatLine())}',
    ],
    tr('日志条数：{0}', [entries.length]),
    '——',
    redactSensitiveText(entries.join('\n')),
  ];
  return lines.join('\n');
}
