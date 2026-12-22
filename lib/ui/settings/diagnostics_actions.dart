import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../crash_reporter.dart';
import '../../diagnostics_report.dart';
import '../../diary_service.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../python_spider_host.dart';
import '../app_scope.dart';

/// 诊断报告共用动作：诊断页、播放失败浮层、报错 SnackBar
/// 共用同一条脱敏报告生成路径，不各拼一份。报告只带源名字
/// 与代理模式，地址/token/账号全脱敏（见 diagnostics_report）。

Future<String> _proxyStatusText(BuildContext context) async {
  final repository = AppScope.of(context).repository;
  try {
    final settings = await repository.resourceSettings();
    var mihomoRunning = false;
    if (settings.proxyMode == 'mihomo') {
      mihomoRunning = await repository
          .mihomoStatus()
          .then((status) => status.running)
          .catchError((Object _) => false);
    }
    return proxyStatusText(settings.proxyMode, mihomoRunning: mihomoRunning);
  } catch (_) {
    return proxyStatusText('');
  }
}

/// 现读现拼：原生日志与崩溃证据可能刚落盘，不能用旧快照。
Future<String> buildCurrentDiagnosticsReport(
  BuildContext context,
  LocalStore store, {
  String? proxyStatus,
}) async {
  final version = AppScope.of(context).version;
  final proxy = proxyStatus == null || proxyStatus.isEmpty
      ? await _proxyStatusText(context)
      : proxyStatus;
  await DiaryService.refreshNativeLogs();
  final crashes = await CrashReporter.recentCrashes();
  // 308 导出含 Python 段：先读回落盘的最近退出（重启后
  // 本会话还没拉起过 worker 时内存里没有），桌面端才有段。
  String? pythonStatus;
  if (isDesktopPlatform) {
    await DesktopPythonSpiderHost.loadPersistedLastExit();
    pythonStatus = pythonRuntimeStatusText(
      DesktopPythonSpiderHost.diagnostics(),
    );
  }
  final sourceId = store.source;
  return buildDiagnosticsReport(
    version: version.isEmpty ? tr('版本未知') : version,
    platform: '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
    sourceName: sourceId.isEmpty ? '' : SourceSite.byId(sourceId).name,
    proxyStatus: proxy,
    entries: DiaryService.entries,
    crashes: crashes,
    pythonStatus: pythonStatus,
  );
}

/// 复制脱敏诊断报告并给非阻塞提示。播放失败时用户一键复制，
/// 直接粘贴发给维护者，不用自己去设置里翻诊断页。
Future<void> copyDiagnosticsReport(
  BuildContext context,
  LocalStore store,
) async {
  final messenger = ScaffoldMessenger.of(context);
  final report = await buildCurrentDiagnosticsReport(context, store);
  await Clipboard.setData(ClipboardData(text: report));
  messenger.showSnackBar(SnackBar(content: Text(tr('诊断报告已复制（已脱敏）'))));
}

/// 系统分享脱敏诊断报告：安卓走原生分享面板；其他平台没有
/// 统一分享入口时退回复制并如实提示，不假装分享成功。
Future<void> shareDiagnosticsReport(
  BuildContext context,
  LocalStore store,
) async {
  final messenger = ScaffoldMessenger.of(context);
  final report = await buildCurrentDiagnosticsReport(context, store);
  if (Platform.isAndroid) {
    try {
      await const MethodChannel('duanju/updater').invokeMethod<void>(
        'shareText',
        {'title': tr('糖果诊断报告（已脱敏）'), 'text': report},
      );
      return;
    } catch (_) {
      // 分享面板打不开就退回复制，下面统一提示。
    }
  }
  await Clipboard.setData(ClipboardData(text: report));
  messenger.showSnackBar(
    SnackBar(content: Text(tr('当前平台不支持直接分享，诊断报告已复制（已脱敏）'))),
  );
}

/// 报错 SnackBar 统一带「复制诊断」动作：用户看到报错时
/// 一键拿到脱敏报告，不用记路径去设置里找。
SnackBar diagnosticsSnackBar(
  BuildContext context,
  LocalStore store,
  String message,
) => SnackBar(
  persist: false,
  content: Text(message),
  action: SnackBarAction(
    label: tr('复制诊断'),
    onPressed: () => copyDiagnosticsReport(context, store),
  ),
);
