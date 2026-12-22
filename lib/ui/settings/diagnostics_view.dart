import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../app_updater.dart';
import '../../crash_evidence.dart';
import '../../crash_reporter.dart';
import '../../diagnostics_report.dart';
import '../../diary_service.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../python_spider_host.dart';
import '../app_scope.dart';
import '../widgets/focus_ring.dart';
import '../widgets/group_card.dart';
import 'diagnostics_actions.dart';
import 'diary_view.dart';
import 'settings_rows.dart';

/// 诊断（原版设置最后一项）：版本/平台、当前源、代理出口、最近错误、
/// 日志、播放诊断、引擎状态、崩溃记录。复制出去的报告先脱敏，
/// 摘要只带源名字与代理模式，不带任何地址。
class DiagnosticsView extends StatefulWidget {
  const DiagnosticsView({super.key, required this.store});

  final LocalStore store;

  @override
  State<DiagnosticsView> createState() => _DiagnosticsViewState();
}

class _DiagnosticsViewState extends State<DiagnosticsView> {
  String _proxyStatus = '';
  bool _loaded = false;
  List<CrashRecordSummary> _crashes = const [];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loaded) return;
    _loaded = true;
    _loadProxyStatus();
    _loadCrashes();
    DiaryService.refreshNativeLogs();
    // 308 读回落盘的 Python 最近退出，重启后诊断页可查。
    if (isDesktopPlatform) {
      DesktopPythonSpiderHost.loadPersistedLastExit().then((_) {
        if (mounted) setState(() {});
      });
    }
  }

  Future<void> _loadCrashes() async {
    final crashes = await CrashReporter.recentCrashes();
    if (mounted) setState(() => _crashes = crashes);
  }

  Future<String> _fetchProxyStatus() async {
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

  Future<void> _loadProxyStatus() async {
    final status = await _fetchProxyStatus();
    if (mounted) setState(() => _proxyStatus = status);
  }

  String get _sourceName {
    final id = widget.store.source;
    if (id.isEmpty) return '';
    return SourceSite.byId(id).name;
  }

  // 复制/分享共用 diagnostics_actions 的现读脱敏报告，
  // 与播放失败浮层的「复制诊断」同一份，不各拼一份。
  Future<void> _copyReport() async {
    await copyDiagnosticsReport(context, widget.store);
    final crashes = await CrashReporter.recentCrashes();
    if (mounted) setState(() => _crashes = crashes);
  }

  Future<void> _shareReport() async {
    await shareDiagnosticsReport(context, widget.store);
    final crashes = await CrashReporter.recentCrashes();
    if (mounted) setState(() => _crashes = crashes);
  }

  /// 导出 Windows 升级日志（复制脱敏）：升级循环排查不用再去
  /// %TEMP% 翻文件，诊断页一键复制发维护者。
  Future<void> _copyUpdateLog() async {
    final messenger = ScaffoldMessenger.of(context);
    final String log;
    try {
      log = await (await UpdateStateStore.open()).readLog();
    } catch (_) {
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text(tr('暂无升级日志'))));
      }
      return;
    }
    if (!mounted) return;
    if (log.trim().isEmpty) {
      messenger.showSnackBar(SnackBar(content: Text(tr('暂无升级日志'))));
      return;
    }
    await Clipboard.setData(ClipboardData(text: redactSensitiveText(log)));
    if (mounted) {
      messenger.showSnackBar(SnackBar(content: Text(tr('升级日志已复制（已脱敏）'))));
    }
  }

  /// PC Python 运行时状态：与导出报告共用同一份分型文案
  /// （diagnostics_report.pythonRuntimeStatusText）。
  String _pythonRuntimeStatus() =>
      pythonRuntimeStatusText(DesktopPythonSpiderHost.diagnostics());

  String _pythonSelfTest = '';
  bool _pythonSelfTesting = false;

  /// 自检按钮真 ping（308）：拉起 worker 往返，不只看文件。
  Future<void> _runPythonSelfTest() async {
    if (_pythonSelfTesting) return;
    setState(() {
      _pythonSelfTesting = true;
      _pythonSelfTest = tr('自检中…');
    });
    final result = await DesktopPythonSpiderHost.selfTest();
    if (!mounted) return;
    setState(() {
      _pythonSelfTesting = false;
      _pythonSelfTest = result.message;
    });
  }

  @override
  Widget build(BuildContext context) {
    final version = AppScope.of(context).version;
    return ValueListenableBuilder(
      valueListenable: DiaryService.revision,
      builder: (context, _, _) {
        final entries = DiaryService.entries;
        final video = entries.where((e) => e.contains('[Video]')).toList();
        final diaryCrashes = entries
            .where(
              (e) =>
                  e.toLowerCase().contains('crash') ||
                  e.toLowerCase().contains('panic') ||
                  e.contains('崩溃') ||
                  e.contains('闪退'),
            )
            .toList();
        final sourceName = _sourceName;
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          children: [
            SettingsCard(
              children: [
                SettingsTile(
                  title: tr('版本'),
                  value: version.isEmpty ? tr('版本未知') : version,
                ),
                SettingsTile(
                  title: tr('平台'),
                  // 桌面平台串很长，放 trailing 会撑爆 ListTile
                  // （trailing 占满整行宽直接布局异常），走副标题。
                  subtitle:
                      '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
                ),
                SettingsTile(
                  title: tr('当前源'),
                  value: sourceName.isEmpty
                      ? tr('未选择')
                      : redactSensitiveText(sourceName),
                ),
                SettingsTile(
                  title: tr('代理出口'),
                  value: _proxyStatus.isEmpty ? tr('读取中…') : _proxyStatus,
                ),
                SettingsTile(
                  title: tr('最近错误'),
                  subtitle: humanizeRecentError(entries),
                ),
                SettingsTile(
                  title: tr('引擎'),
                  subtitle: tr('Python / JS / type4 引擎已内置，状态见模块中心'),
                ),
                if (isDesktopPlatform)
                  SettingsTile(
                    title: tr('Python 运行时'),
                    subtitle: [
                      _pythonRuntimeStatus(),
                      if (_pythonSelfTest.isNotEmpty) _pythonSelfTest,
                    ].join('\n'),
                  ),
                SettingsTile(
                  title: tr('播放诊断'),
                  subtitle: video.isEmpty
                      ? tr('暂无播放记录')
                      : redactSensitiveText(video.last),
                ),
                SettingsTile(
                  title: tr('崩溃记录'),
                  // 结构化崩溃证据（时间/原因/版本）优先；没有时
                  // 退回日记里的崩溃行；再没有才报暂无。Android 10
                  // 及以下系统不提供进程退出原因，如实标注缺口。
                  subtitle: _crashes.isNotEmpty
                      ? _crashes
                            .take(5)
                            .map(
                              (crash) =>
                                  redactSensitiveText(crash.formatLine()),
                            )
                            .join('\n')
                      : diaryCrashes.isNotEmpty
                      ? redactSensitiveText(diaryCrashes.last)
                      : Platform.isAndroid
                      ? tr('暂无崩溃记录（Android 10 及以下系统不提供进程退出原因，此类闪退可能无记录）')
                      : tr('暂无崩溃记录'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FocusRing(
                  radius: 999,
                  child: TextButton.icon(
                    onPressed: _copyReport,
                    icon: const Icon(Icons.copy_rounded),
                    label: Text(tr('导出诊断（复制，已脱敏）')),
                  ),
                ),
                FocusRing(
                  radius: 999,
                  child: TextButton.icon(
                    onPressed: _shareReport,
                    icon: const Icon(Icons.share_rounded),
                    label: Text(tr('分享诊断（已脱敏）')),
                  ),
                ),
                if (isDesktopPlatform)
                  FocusRing(
                    radius: 999,
                    child: TextButton.icon(
                      onPressed: _pythonSelfTesting ? null : _runPythonSelfTest,
                      icon: const Icon(Icons.health_and_safety_outlined),
                      label: Text(tr('Python 运行时自检')),
                    ),
                  ),
                if (Platform.isWindows)
                  FocusRing(
                    radius: 999,
                    child: TextButton.icon(
                      onPressed: _copyUpdateLog,
                      icon: const Icon(Icons.system_update_alt_rounded),
                      label: Text(tr('导出升级日志（复制，已脱敏）')),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            SizedBox(height: 420, child: const DiaryView()),
          ],
        );
      },
    );
  }
}
