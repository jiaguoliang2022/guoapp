import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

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

enum _UpdateChoice { mute, skip, dismiss, download, mirrorDownload, install }

void startBackgroundStartupTasks(BuildContext context, LocalStore store) {
  if (_backgroundStarted) return;
  _backgroundStarted = true;
  final repository = AppScope.of(context).repository;
  unawaited(repository.updateBundledModules().catchError((_) => false));
  if (store.shareUsage) {
    unawaited(
      currentAppVersion()
          .then((current) => repository.reportUsage(current))
          .catchError((_) {}),
    );
  }
}

Future<void> runStartupChecks(
  BuildContext context,
  LocalStore store, {
  bool checkModules = true,
}) async {
  startBackgroundStartupTasks(context, store);
  await _checkAppUpdateAtStartup(context, store);
  if (checkModules && context.mounted) {
    await checkModuleUpdatesAtStartup(context, store);
  }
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
  try {
    current = await currentAppVersion();
    if (!store.checkUpdates) return;
    final latest = await repository.checkUpdate(current);
    if (latest == null) return;
    update = latest;
  } catch (_) {
    return;
  }
  if (update.version == store.ignoredUpdate || !context.mounted) return;
  final choice = await _askUpdate(context, current, update, manual: false);
  switch (choice) {
    case _UpdateChoice.mute:
      await store.setCheckUpdates(false);
    case _UpdateChoice.skip:
      await store.setIgnoredUpdate(update.version);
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

Future<void> checkUpdateManually(BuildContext context) async {
  final repository = AppScope.of(context).repository;
  final messenger = ScaffoldMessenger.of(context);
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
      content: Text(
        manual
            ? tr('当前版本 {0}。', [current])
            : tr('当前版本 {0}。选「不再提醒」后可在设置 › 关于中重新打开检查更新。', [current]),
      ),
      actions: [
        for (final (choice, label) in [
          if (!manual) (_UpdateChoice.mute, tr('不再提醒')),
          if (!manual) (_UpdateChoice.skip, tr('忽略此版本')),
          (_UpdateChoice.dismiss, tr('忽略')),
          if (hasDirect) (_UpdateChoice.download, tr('GitHub 发布页')),
        ])
          FocusRing(
            radius: 20,
            child: TextButton(
              onPressed: () => Navigator.pop(dialogContext, choice),
              child: Text(label),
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
            child: Text(
              inApp
                  ? tr('立即更新')
                  : hasDirect
                  ? tr('加速下载')
                  : tr('更新'),
            ),
          ),
        ),
      ],
    ),
  );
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
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(tr('权限还没打开，请到系统设置里允许糖果安装应用'))));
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
    final file = await downloadUpdatePackage(
      update.downloadUrl,
      progress.update,
      name: 'candy-${update.version.replaceAll('+', '_')}.apk',
      expectedSize: update.size,
      expectedSha256: update.sha256,
      onRoute: (index, total, route) =>
          progress.setStage(tr('线路 {0}/{1} · {2}', [index, total, route])),
    );
    if (navigator.canPop()) navigator.pop();
    if (!context.mounted) return;
    if (!await _ensureInstallPermission(context)) return;
    final outcome = await AppUpdater.install(file.path);
    if (!context.mounted) return;
    if (outcome == 'permission') {
      await _ensureInstallPermission(context);
      return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(tr('已打开系统安装界面，确认安装后糖果会自动重启'))));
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
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(tr('无法打开浏览器，链接已复制'))));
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
              tr('下载完成后会直接打开系统安装界面，不需要再去浏览器。'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        );
      },
    ),
  );
}
