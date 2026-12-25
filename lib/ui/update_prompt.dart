import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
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
    // 自动检查静默：结论（含失败原因）已由 native 落盘，
    // 设置「检查红果模块更新」副标题回显上次检查结果。
    await repository.updateBundledModules().catchError(
      (_) => const BundledModuleUpdateResult(),
    );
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
    // 安卓待装续装（310 TV 安卓 9）：上次下载完安装界面
    // 没起来/授权后没装，启动直接给继续安装，不重下。
    // 已处理过待装就不叠新版横幅（多半是同一版本）。
    if (Platform.isAndroid && context.mounted) {
      try {
        if (await _resumePendingAndroidInstall(context, current)) return;
      } catch (_) {
        // 续装失败不挡正常更新检查。
      }
      if (!context.mounted) return;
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
  // 非阻塞横幅：手机/PC不抢焦点；TV遥控此前焦点上不去
  // 横幅（壳层显式段表吞上键），312 TV直接把焦点落
  // 「查看更新」（左键忽略、下键回内容），忽略后还焦原处。
  showAppUpdateBanner(
    context,
    version: update.version,
    // 315 同类修复：横幅「忽略」落盘 ignoredUpdate，
    // 同版本重启不再重弹（原只藏横幅、每启动再弹）。
    onIgnore: () => store.setIgnoredUpdate(update.version),
    onView: () async {
      if (!context.mounted) return;
      await _handleStartupUpdateChoice(context, store, current, update);
    },
  );
}

/// 更新横幅（312焦点修复）：TV autofocus查看更新+FocusRing
/// 白边可见，忽略/查看左右可达；手机/PC不抢焦点。
void showAppUpdateBanner(
  BuildContext context, {
  required String version,
  required Future<void> Function() onView,
  VoidCallback? onIgnore,
}) {
  final messenger = ScaffoldMessenger.of(context);
  final television = AppScope.tvLayoutOf(context);
  final previousFocus = FocusManager.instance.primaryFocus;
  void restoreFocus() {
    if (previousFocus != null && previousFocus.context != null) {
      previousFocus.requestFocus();
    }
  }

  final viewFocus = FocusNode(debugLabel: 'update-banner-view');
  messenger.hideCurrentMaterialBanner();
  messenger.showMaterialBanner(
    MaterialBanner(
      content: Text(tr('发现新版本 {0}，可随时更新', [version])),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () {
              onIgnore?.call();
              messenger.hideCurrentMaterialBanner();
              restoreFocus();
            },
            child: Text(tr('忽略')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            focusNode: viewFocus,
            autofocus: television,
            onPressed: () async {
              messenger.hideCurrentMaterialBanner();
              await onView();
            },
            child: Text(tr('查看更新')),
          ),
        ),
      ],
    ),
  );
  if (television) {
    // autofocus抢不过首页已有焦点：显式请求，遥控直接
    // 落查看更新（左忽略/下回内容），不用上键够横幅。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (viewFocus.context != null) viewFocus.requestFocus();
    });
  }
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
            tr(
              '升级到 {0} 没有成功，当前仍是 {1}。原因：{2}\n\n同一版本不会再自动提示更新，可在设置 › 关于手动检查重试，或手动下载安装包覆盖安装（数据不丢）。',
              [failure.targetVersion, current, failure.reason],
            ),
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
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('日志路径已复制'))));
    }
  } else if (choice == 'download' && failure.downloadUrl.isNotEmpty) {
    await _openRelease(context, failure.downloadUrl);
  }
}

/// 有待装包时弹窗续装；返回是否已处理（处理过就不再叠
/// 新版横幅）。稍后只关本次弹窗，记录保留，下次启动再问；
/// 继续安装失败明示原因，记录同样保留可再试。
Future<bool> _resumePendingAndroidInstall(
  BuildContext context,
  String current,
) async {
  final pending = await pendingAndroidInstall(current);
  if (pending == null || !context.mounted) return false;
  final resume = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(tr('新版本已下载，继续安装？')),
      content: Text(
        tr('{0} 的安装包已经下载好，上次没有装上。点「继续安装」直接打开系统安装界面，不用重新下载。', [
          pending.targetVersion,
        ]),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(tr('稍后')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(tr('继续安装')),
          ),
        ),
      ],
    ),
  );
  if (resume != true || !context.mounted) return true;
  if (!await _ensureInstallPermission(context)) return true;
  if (!context.mounted) return true;
  await _launchAndroidInstall(
    context,
    packagePath: pending.packagePath,
    targetVersion: pending.targetVersion,
  );
  return true;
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

/// 本次运行已确认系统设置页打不开（310 TV 安卓 9 厂商
/// 设置无未知来源页）：不再反复弹「去开启」，直达安装器
/// 由它拦截提示。
var _installPermissionSettingsUnavailable = false;

/// 更新前先把「安装未知应用」权限要到位并说清用途：
/// 没有它，系统不会让糖果自己装新版本，只能每次都跳到浏览器手动装。
/// 用户从设置回来后自动继续，安装包已经下载好的不会重下。
Future<bool> _ensureInstallPermission(BuildContext context) async {
  if (await AppUpdater.canInstall()) return true;
  if (_installPermissionSettingsUnavailable) return true;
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
    try {
      await AppUpdater.openInstallPermission();
    } on PlatformException {
      // 310 TV 安卓 9：设置页根本打不开时旧逻辑未捕获抛
      // 错、无任何界面。明示后放行直达安装器（它会拦截
      // 并给设置入口），本次运行不再重复弹此窗。
      _installPermissionSettingsUnavailable = true;
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('这台设备打不开「安装未知应用」设置页，将直接尝试安装'))),
        );
      }
      return true;
    }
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
  // 316 空间预检（主因：盒子 data 分区满，下载完安装器
  // 因空间不足静默退出、旧代码假报已打开）：下载前先查
  // 剩余，包+会话副本+解压约需 3 倍包大小，不足不白
  // 下载，明示剩余/还需腾多少+清理引导，用户可坚持尝试。
  if (Platform.isAndroid && update.size > 0) {
    final storage = await AppUpdater.storageInfo();
    if (storage != null && storage.available < update.size * 3) {
      if (!context.mounted) return;
      final proceed = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text(tr('存储空间可能不足')),
          content: Text(
            tr(
              '这台设备剩余空间 {0} MB，下载并安装新版本约需 {1} MB，还需腾出约 {2} MB，否则下载完也装不上。\n\n先清理：删掉下载目录里的旧安装包和视频、清应用缓存，再回来更新。',
              [
                storage.available ~/ 1024 ~/ 1024,
                update.size * 3 ~/ 1024 ~/ 1024,
                (update.size * 3 - storage.available) ~/ 1024 ~/ 1024,
              ],
            ),
          ),
          actions: [
            FocusRing(
              radius: 20,
              child: TextButton(
                onPressed: () => Navigator.pop(dialog, true),
                child: Text(tr('仍要尝试')),
              ),
            ),
            FocusRing(
              radius: 20,
              child: FilledButton(
                autofocus: true,
                onPressed: () => Navigator.pop(dialog, false),
                child: Text(tr('先去清理')),
              ),
            ),
          ],
        ),
      );
      if (proceed != true) return;
    }
  }
  if (!context.mounted) return;
  final progress = UpdateProgress();
  final navigator = Navigator.of(context, rootNavigator: true);
  // 下载弹窗只关一次：安装阶段抛错时 catch 再 pop 会误退
  // 底层页面，错误提示也随 context 卸载丢失（310 同类）。
  var downloadDialogClosed = false;
  void closeDownloadDialog() {
    if (downloadDialogClosed) return;
    downloadDialogClosed = true;
    if (navigator.canPop()) navigator.pop();
  }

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
    closeDownloadDialog();
    // 310 TV：下载完安装不以页面 context 存活为前提。
    // 旧逻辑 context 已卸载（下载中 BACK 误退底层页等）
    // 就 return，包下完无安装界面。权限弹窗需要 context，
    // 页面还在才问；页面没了也照样拉安装器，待装记录
    // 已在 install 内落盘，失败下次启动续装。
    if (context.mounted && !await _ensureInstallPermission(context)) {
      return;
    }
    if (Platform.isAndroid) {
      if (!context.mounted) {
        // 310 口径：页面已卸载也照样拉安装器，待装记录已
        // 落盘，失败下次启动续装，不因 context 丢包。
        await AppUpdater.install(
          file.path,
          targetVersion: update.version,
          downloadUrl: update.url,
        );
        return;
      }
      await _launchAndroidInstall(
        context,
        packagePath: file.path,
        targetVersion: update.version,
        downloadUrl: update.url,
      );
      return;
    }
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
  } catch (failure) {
    closeDownloadDialog();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          failure is AppFailure
              ? tr('更新失败：{0}', [failure])
              : failure is PlatformException
              ? tr('更新失败：{0}', [failure.message ?? failure.code])
              : tr('更新失败，请稍后再试'),
        ),
      ),
    );
  }
}

/// 安卓安装拉起闭环（316）：session 主路等状态回调，
/// pending（系统确认界面真拉起）才报「已打开」；failure
/// 或超时明示原因+重试/手动路径/扫码，不假报、不无动静。
/// 310 的 VIEW 路径保留为原生兜底（outcome=installer），
/// 同样进等待弹窗，界面没出来超时转失败指引。
Future<void> _launchAndroidInstall(
  BuildContext context, {
  required String packagePath,
  required String targetVersion,
  String downloadUrl = '',
}) async {
  Future<String> attempt() async {
    var outcome = await AppUpdater.install(
      packagePath,
      targetVersion: targetVersion,
      downloadUrl: downloadUrl,
    );
    if (outcome == 'permission' && context.mounted) {
      // 授权回来必须重试安装（310 根因之一：只开权限就
      // return，下载完永远等不到安装界面）。
      if (await _ensureInstallPermission(context)) {
        outcome = await AppUpdater.install(
          packagePath,
          targetVersion: targetVersion,
          downloadUrl: downloadUrl,
        );
      }
    }
    return outcome;
  }

  final String outcome;
  try {
    outcome = await attempt();
  } on PlatformException catch (failure) {
    if (failure.details is String &&
        (failure.details as String).isNotEmpty) {
      AppUpdater.lastPublicPackagePath = failure.details as String;
    }
    if (context.mounted) {
      await _showInstallFailure(
        context,
        reason: failure.message ?? failure.code,
        onRetry: attempt,
      );
    }
    return;
  }
  if (!context.mounted) return;
  if (outcome == 'permission') {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(tr('安装包已下载好，开启「安装未知应用」后重新打开糖果即可继续安装'))),
    );
    return;
  }
  final result = await showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _InstallWaitDialog(onRetry: attempt),
  );
  if (!context.mounted) return;
  if (result == 'pending') {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(tr('已打开系统安装界面，确认安装后糖果会自动重启'))));
  }
}

Future<void> _showInstallFailure(
  BuildContext context, {
  required String reason,
  required Future<String> Function() onRetry,
}) async {
  final result = await showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) =>
        _InstallWaitDialog(onRetry: onRetry, initialFailure: reason),
  );
  if (!context.mounted) return;
  if (result == 'pending') {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(tr('已打开系统安装界面，确认安装后糖果会自动重启'))));
  }
}

/// 安装等待/失败弹窗：等待中显示进度与「界面没出来可手动
/// 装」；状态回调 failure 或 25 秒看门狗超时转失败态，
/// 给重试、手动安装（APK 公共副本路径+下载页二维码）、
/// 关闭。六键可达：按钮 FocusRing 白边、失败态焦点落重试、
/// 返回关弹窗。
class _InstallWaitDialog extends StatefulWidget {
  const _InstallWaitDialog({required this.onRetry, this.initialFailure = ''});
  final Future<String> Function() onRetry;
  final String initialFailure;

  @override
  State<_InstallWaitDialog> createState() => _InstallWaitDialogState();
}

class _InstallWaitDialogState extends State<_InstallWaitDialog> {
  String _failure = '';
  var _manual = false;
  Timer? _watchdog;
  void Function(String, String)? _previousHandler;

  @override
  void initState() {
    super.initState();
    _failure = widget.initialFailure;
    _previousHandler = AppUpdater.onInstallStatus;
    AppUpdater.onInstallStatus = (status, message) {
      if (!mounted) return;
      if (status == 'pending' || status == 'success') {
        Navigator.pop(context, 'pending');
      } else if (status == 'failure') {
        _watchdog?.cancel();
        setState(() => _failure = message);
      }
    };
    if (_failure.isEmpty) _armWatchdog();
  }

  void _armWatchdog() {
    _watchdog?.cancel();
    _watchdog = Timer(const Duration(seconds: 25), () {
      if (mounted && _failure.isEmpty) {
        setState(() => _failure = tr('系统安装界面没有出现（这台设备可能拦截了自动安装）'));
      }
    });
  }

  @override
  void dispose() {
    _watchdog?.cancel();
    AppUpdater.onInstallStatus = _previousHandler;
    super.dispose();
  }

  Future<void> _retry() async {
    setState(() {
      _failure = '';
      _manual = false;
    });
    _armWatchdog();
    try {
      final outcome = await widget.onRetry();
      if (!mounted) return;
      if (outcome == 'permission') {
        _watchdog?.cancel();
        setState(() => _failure = tr('还没有「安装未知应用」权限，开启后重新打开糖果即可继续安装'));
      }
    } on PlatformException catch (failure) {
      if (!mounted) return;
      _watchdog?.cancel();
      setState(() => _failure = failure.message ?? failure.code);
    }
  }

  @override
  Widget build(BuildContext context) {
    final failed = _failure.isNotEmpty;
    final publicPath = AppUpdater.lastPublicPackagePath;
    return AlertDialog(
      title: Text(failed ? tr('安装界面没有打开') : tr('正在打开系统安装界面')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, maxHeight: 520),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (!failed) ...[
                const LinearProgressIndicator(),
                const SizedBox(height: 12),
                Text(tr('安装包已下载好，正在拉起系统安装确认。若界面长时间没出现，点「手动安装」按指引装，数据不丢。')),
              ] else ...[
                Text(tr('原因：{0}', [_failure])),
                const SizedBox(height: 8),
                Text(tr('安装包已经下载好，不用重下。点「重试安装」再试，或按「手动安装」指引装。')),
                if (_failure.contains('空间') ||
                    _failure.toLowerCase().contains('storage')) ...[
                  const SizedBox(height: 8),
                  Text(tr('清理办法：删掉下载目录里的旧安装包和视频、清应用缓存，腾出空间后点「重试安装」。')),
                ],
              ],
              if (_manual) ...[
                const SizedBox(height: 16),
                if (publicPath.isNotEmpty)
                  Text(tr('方法一：打开电视的文件管理器，找到 {0} 点开安装。', [publicPath])),
                const SizedBox(height: 8),
                Text(tr('方法二：手机扫码打开下载页，下载电视版安装包后传到电视安装。')),
                const SizedBox(height: 12),
                Center(
                  child: Container(
                    color: Colors.white,
                    padding: const EdgeInsets.all(8),
                    child: QrImageView(
                      data: 'https://jiaguoliang2022.github.io/guoapp/',
                      size: 180,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                const Center(
                  child: SelectableText(
                    'https://jiaguoliang2022.github.io/guoapp/',
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () => Navigator.pop(context, 'close'),
            child: Text(tr('关闭')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () => setState(() => _manual = !_manual),
            child: Text(tr('手动安装')),
          ),
        ),
        if (failed)
          FocusRing(
            radius: 20,
            child: FilledButton(
              autofocus: true,
              onPressed: _retry,
              child: Text(tr('重试安装')),
            ),
          ),
      ],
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
  // 下载中 BACK 不关弹窗（310 P1）：barrierDismissible 只挡
  // 点外侧，遥控/系统返回此前能把弹窗 pop 掉，随后代码里
  // 关弹窗的 navigator.pop() 会误退底层页面。PopScope 拦
  // 返回，下载结束代码 imperative pop 照常关（与迁移弹窗
  // 同口径）。
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    child: AlertDialog(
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
    ),
  );
}
