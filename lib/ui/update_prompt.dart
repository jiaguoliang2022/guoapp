import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../announcement.dart';
import '../app_language.dart';
import '../app_update.dart';
import '../app_updater.dart';
import '../core_bridge.dart';
import '../local_store.dart';
import 'app_scope.dart';
import 'modules/module_update_prompt.dart';
import 'widgets/focus_ring.dart';

var _backgroundStarted = false;
var _checked = false;
const _manualCooldown = Duration(seconds: 30);
DateTime? _lastManualCheck;
AppUpdate? _lastManualUpdate;

/// 更新弹窗只有「稍后 / 立即更新」两个按钮；忽略此版本、不再
/// 提醒收进设置 › 关于，不在弹窗里堆选项。
enum _UpdateChoice { dismiss, download, mirrorDownload, install }

Timer? _hongguoUpdateTimer;

void startBackgroundStartupTasks(BuildContext context, LocalStore store) {
  if (_backgroundStarted) return;
  _backgroundStarted = true;
  final repository = AppScope.of(context).repository;
  // 内置红果模块自动热更新：启动查一次，之后每 6 小时查一次，
  // 有新版静默下载校验并热替换，失败保留旧版。设置里可关闭。
  Future<void> checkHongguo() async {
    if (!store.hongguoAutoUpdate || store.locked) return;
    await repository.updateBundledModules().catchError((_) => '');
  }

  unawaited(checkHongguo());
  _hongguoUpdateTimer ??= Timer.periodic(
    const Duration(hours: 6),
    (_) => unawaited(checkHongguo()),
  );
}

/// 壳子销毁时停掉周期检查：全局 Timer 不取消会跨壳子残留，
/// 重建壳子时旧 timer 还拿着旧 store 继续跑。
void stopBackgroundStartupTasks() {
  _hongguoUpdateTimer?.cancel();
  _hongguoUpdateTimer = null;
  _backgroundStarted = false;
}

Future<void> runStartupChecks(
  BuildContext context,
  LocalStore store, {
  bool checkModules = true,
}) async {
  startBackgroundStartupTasks(context, store);
  // 公告先查：有未读公告弹窗一次，关掉再挂更新横幅，不叠窗。
  await checkAnnouncementAtStartup(context);
  if (!context.mounted) return;
  // 启动检查不再串行弹窗：App 更新只挂非阻塞横幅、站源静默
  // 自动更新，两边并行跑，用户进首页立刻能用，不被弹窗排队挡。
  await Future.wait([
    _checkAppUpdateAtStartup(context, store),
    if (checkModules) checkModuleUpdatesAtStartup(context, store),
  ]);
}

Future<void> _checkAppUpdateAtStartup(
  BuildContext context,
  LocalStore store,
) async {
  if (_checked) return;
  _checked = true;
  final repository = AppScope.of(context).repository;
  final String current;
  final AppUpdate update;
  var failedVersion = '';
  try {
    current = await currentAppVersion();
    // 先结算上次 Windows 升级：没升上去弹窗明示原因+手动下载，
    // 同版本失败过不再自动提示，断更新循环（手动检查可重试）。
    if (Platform.isWindows) {
      try {
        final state = await UpdateStateStore.open();
        final failure = await state.consumePending(current);
        failedVersion = await state.failedVersion();
        if (failure != null && context.mounted) {
          await _showUpdateFailure(context, current, failure);
          if (!context.mounted) return;
        }
      } catch (_) {
        // 结算失败不挡正常更新检查。
      }
    }
    if (!store.checkUpdates) return;
    final latest = await repository.checkUpdate(current);
    if (latest == null) return;
    update = latest;
  } catch (_) {
    return;
  }
  if (update.version == store.ignoredUpdate ||
      update.version == failedVersion ||
      !context.mounted) {
    return;
  }
  // 非阻塞横幅：不抢焦点、不挡操作，用户点「查看更新」才弹
  // 完整更新窗（只有稍后/立即更新，忽略此版本在设置 › 关于）；点「忽略」只
  // 收横幅，下次启动再提醒。横幅挂在壳层 ScaffoldMessenger，
  // 切 tab 不丢，手动检查更新时先收掉避免叠两份。
  final messenger = ScaffoldMessenger.of(context);
  messenger.hideCurrentMaterialBanner();
  messenger.showMaterialBanner(
    MaterialBanner(
      content: Text(tr('发现新版本 {0}，可随时更新', [update.version])),
      actions: [
        TextButton(
          onPressed: messenger.hideCurrentMaterialBanner,
          child: Text(tr('忽略')),
        ),
        TextButton(
          onPressed: () async {
            messenger.hideCurrentMaterialBanner();
            if (!context.mounted) return;
            await _handleStartupUpdateChoice(context, store, current, update);
          },
          child: Text(tr('查看更新')),
        ),
      ],
    ),
  );
}

Future<void> _handleStartupUpdateChoice(
  BuildContext context,
  LocalStore store,
  String current,
  AppUpdate update,
) async {
  final choice = await _askUpdate(context, current, update, manual: false);
  switch (choice) {
    case _UpdateChoice.download:
      if (context.mounted) await _openRelease(context, update.url);
    case _UpdateChoice.mirrorDownload:
      if (context.mounted) await _openMirrorDownload(context, update);
    case _UpdateChoice.install:
      if (context.mounted) await _runInAppUpdate(context, update);
    case _UpdateChoice.dismiss || null:
      return;
  }
}

/// 上次升级没装上：明示原因，给打开日志/手动下载，不静默循环。
Future<void> _showUpdateFailure(
  BuildContext context,
  String current,
  PendingUpdateFailure failure,
) async {
  final choice = await showDialog<String>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(tr('上次升级未完成')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, maxHeight: 420),
        child: SingleChildScrollView(
          child: Text(
            tr('升级到 {0} 没有成功，当前仍是 {1}。原因：{2}\n\n同一版本不会再自动提示更新，可在设置 › 关于手动检查重试，或手动下载安装包覆盖安装（数据不丢）。', [
              failure.targetVersion,
              current,
              failure.reason,
            ]),
          ),
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () => Navigator.pop(dialogContext, 'log'),
            child: Text(tr('复制日志路径')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () => Navigator.pop(dialogContext, 'download'),
            child: Text(tr('手动下载')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(dialogContext, 'ok'),
            child: Text(tr('知道了')),
          ),
        ),
      ],
    ),
  );
  if (!context.mounted) return;
  if (choice == 'log') {
    await Clipboard.setData(ClipboardData(text: failure.logPath));
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('日志路径已复制'))),
      );
    }
  } else if (choice == 'download' && failure.downloadUrl.isNotEmpty) {
    await _openRelease(context, failure.downloadUrl);
  }
}

Future<void> checkUpdateManually(BuildContext context) async {
  final repository = AppScope.of(context).repository;
  final messenger = ScaffoldMessenger.of(context);
  messenger.hideCurrentMaterialBanner();
  final String current;
  final AppUpdate? update;
  try {
    current = await currentAppVersion();
    final last = _lastManualCheck;
    if (last != null && DateTime.now().difference(last) < _manualCooldown) {
      update = _lastManualUpdate;
    } else {
      update = await repository.checkUpdate(current);
      _lastManualCheck = DateTime.now();
      _lastManualUpdate = update;
    }
  } catch (failure) {
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          failure is AppFailure
              ? tr('检查更新失败：{0}', [failure])
              : tr('检查更新失败，请稍后再试'),
        ),
      ),
    );
    return;
  }
  if (update == null) {
    messenger.showSnackBar(
      SnackBar(content: Text(tr('已是最新版本（当前 {0}）', [current]))),
    );
    return;
  }
  if (!context.mounted) return;
  final choice = await _askUpdate(context, current, update, manual: true);
  if (!context.mounted) return;
  if (choice == _UpdateChoice.install) {
    await _runInAppUpdate(context, update);
  } else if (choice == _UpdateChoice.mirrorDownload) {
    await _openMirrorDownload(context, update);
  } else if (choice == _UpdateChoice.download) {
    await _openRelease(context, update.url);
  }
}

Future<_UpdateChoice?> _askUpdate(
  BuildContext context,
  String current,
  AppUpdate update, {
  required bool manual,
}) {
  final hasDirect = update.downloadUrl.isNotEmpty;
  final inApp = AppUpdater.supported && hasDirect;
  return showDialog<_UpdateChoice>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(tr('发现新版本 {0}', [update.version])),
      content: _UpdateDialogContent(
        current: current,
        update: update,
        manual: manual,
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () =>
                Navigator.pop(dialogContext, _UpdateChoice.dismiss),
            child: Text(tr('稍后')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(
              dialogContext,
              inApp
                  ? _UpdateChoice.install
                  : hasDirect
                  ? _UpdateChoice.mirrorDownload
                  : _UpdateChoice.download,
            ),
            child: Text(tr('立即更新')),
          ),
        ),
      ],
    ),
  );
}

/// 更新弹窗正文：当前版本 +（清单真有时）本机包大小、发布时间、
/// 更新说明。旧清单缺字段就不展示对应行，不显示假信息；
/// 说明区限高滚动，长说明不撑爆弹窗（TV/小屏同理）。
class _UpdateDialogContent extends StatelessWidget {
  const _UpdateDialogContent({
    required this.current,
    required this.update,
    required this.manual,
  });
  final String current;
  final AppUpdate update;
  final bool manual;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final size = formatUpdateSize(update.size);
    final publishedAt = formatUpdatePublishedAt(update.publishedAt);
    final meta = [
      if (size.isNotEmpty) tr('安装包 {0}', [size]),
      if (publishedAt.isNotEmpty) tr('发布于 {0}', [publishedAt]),
    ].join(' · ');
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 520, maxHeight: 480),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              manual
                  ? tr('当前版本 {0}。', [current])
                  : tr('当前版本 {0}。不想更新此版本，可在设置 › 关于中忽略。', [current]),
            ),
            if (meta.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(meta, style: theme.textTheme.bodySmall),
            ],
            if (update.notes.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                tr('更新内容'),
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 6),
              for (final note in update.notes)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('• ', style: theme.textTheme.bodyMedium),
                      Expanded(child: Text(note)),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 更新前先把「安装未知应用」权限要到位并说清用途：
/// 没有它，系统不会让糖果自己装新版本，只能每次都跳到浏览器手动装。
/// 用户从设置回来后自动继续，安装包已经下载好的不会重下。
Future<bool> _ensureInstallPermission(BuildContext context) async {
  if (await AppUpdater.canInstall()) return true;
  for (var attempt = 0; attempt < 3; attempt++) {
    if (!context.mounted) return false;
    final open = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(tr('需要「安装未知应用」权限')),
        content: Text(
          tr(
            '糖果要在软件内直接装新版本，必须先拿到这个权限：允许它把自己下载的安装包装到你手机上。不涉及其他应用，也不会在后台自动装东西。\n\n点「去开启」跳到系统设置，打开糖果的开关后返回，这里会自动继续。',
          ),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(tr('稍后再说')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(tr('去开启')),
            ),
          ),
        ],
      ),
    );
    if (open != true) return false;
    await AppUpdater.openInstallPermission();
    if (!context.mounted) return false;
    final granted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(tr('开启后回来继续')),
        content: Text(tr('在系统设置里打开「允许安装未知应用」，然后回来点下面的按钮；已经下载的安装包不会重新下载。')),
        actions: [
          FocusRing(
            radius: 20,
            child: FilledButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(tr('已开启，继续')),
            ),
          ),
        ],
      ),
    );
    if (granted != true) return false;
    if (await AppUpdater.canInstall()) return true;
  }
  if (context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(tr('权限还没打开，请到系统设置里允许糖果安装应用'))));
  }
  return false;
}

Future<void> _runInAppUpdate(BuildContext context, AppUpdate update) async {
  if (!await _ensureInstallPermission(context)) return;
  if (!context.mounted) return;
  final progress = UpdateProgress();
  final navigator = Navigator.of(context, rootNavigator: true);
  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _UpdateDownloadDialog(progress: progress),
    ),
  );
  try {
    await Future<void>.delayed(const Duration(milliseconds: 60));
    // 按本机资产扩展名落盘：安卓 apk、Windows 安装包 exe /
    // 便携包 zip，助手靠扩展名决定静默安装还是解压覆盖。
    final assetName = Uri.tryParse(update.downloadUrl)?.pathSegments.lastOrNull;
    final file = await downloadUpdatePackage(
      update.downloadUrl,
      progress.update,
      name: (assetName == null || assetName.isEmpty)
          ? 'candy-${update.version.replaceAll('+', '_')}.apk'
          : Uri.decodeComponent(assetName),
      expectedSize: update.size,
      expectedSha256: update.sha256,
      onRoute: (index, total, route) =>
          progress.setStage(tr('线路 {0}/{1} · {2}', [index, total, route])),
    );
    if (navigator.canPop()) navigator.pop();
    if (!context.mounted) return;
    if (!await _ensureInstallPermission(context)) return;
    final outcome = await AppUpdater.install(
      file.path,
      targetVersion: update.version,
      downloadUrl: update.url,
    );
    if (outcome == 'restarting') {
      // Windows：升级助手已拉起，关闭本进程让它静默安装，
      // 装完自动重新启动，不走浏览器、不用手动关软件。
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(tr('正在关闭并升级，完成后糖果会自动启动'))));
        await Future<void>.delayed(const Duration(milliseconds: 600));
      }
      await AppUpdater.exitForUpdate();
      return;
    }
    if (!context.mounted) return;
    if (outcome == 'permission') {
      await _ensureInstallPermission(context);
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(tr('已打开系统安装界面，确认安装后糖果会自动重启'))));
  } catch (failure) {
    if (navigator.canPop()) navigator.pop();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          failure is AppFailure ? tr('更新失败：{0}', [failure]) : tr('更新失败，请稍后再试'),
        ),
      ),
    );
  }
}

Future<void> _openMirrorDownload(BuildContext context, AppUpdate update) async {
  final repository = AppScope.of(context).repository;
  final messenger = ScaffoldMessenger.of(context);
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(tr('正在选择可用镜像…'))));
  try {
    final resolved = await repository.resolveUpdateDownload(update.downloadUrl);
    if (!context.mounted) return;
    messenger.hideCurrentSnackBar();
    await _openRelease(context, resolved);
  } catch (_) {
    if (!context.mounted) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(tr('镜像暂不可用，已改为打开 GitHub 发布页'))));
    await _openRelease(context, update.url);
  }
}

Future<void> _openRelease(BuildContext context, String url) async {
  final opened = await launchUrl(
    Uri.parse(url),
    mode: LaunchMode.externalApplication,
  ).catchError((_) => false);
  if (opened) return;
  await Clipboard.setData(ClipboardData(text: url));
  if (context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(tr('无法打开浏览器，链接已复制'))));
  }
}

class _UpdateDownloadDialog extends StatelessWidget {
  const _UpdateDownloadDialog({required this.progress});
  final UpdateProgress progress;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('正在下载新版本')),
    content: ListenableBuilder(
      listenable: progress,
      builder: (context, _) {
        final percent = progress.value <= 0
            ? null
            : '${(progress.value * 100).clamp(0, 100).toStringAsFixed(0)}%';
        final mega = (progress.received / 1024 / 1024).toStringAsFixed(1);
        final total = progress.total > 0
            ? ' / ${(progress.total / 1024 / 1024).toStringAsFixed(1)} MB'
            : ' MB';
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LinearProgressIndicator(
              value: progress.value <= 0 ? null : progress.value,
            ),
            const SizedBox(height: 12),
            Text(
              percent == null
                  ? tr('已下载 {0}{1}', [mega, total])
                  : tr('已下载 {0}{1} · {2}', [mega, total, percent]),
            ),
            if (progress.stage.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                progress.stage,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            const SizedBox(height: 6),
            Text(
              tr('下载完成后会自动升级并重新启动，不需要再去浏览器。'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        );
      },
    ),
  );
}
