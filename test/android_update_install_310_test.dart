import 'dart:io';

import 'package:duanju_app/app_updater.dart';
import 'package:flutter_test/flutter_test.dart';

/// 310 路E：TV 安卓 9 在线升级「下载完无安装界面」修复回归。
/// 真机安装器拉起 CI 验不了，锁住链路契约防回退：
/// 权限设置页兜底、URI 授权穿 resolver、授权后重试、
/// 待装续装、下载弹窗只关一次。
void main() {
  test('待装记录：旧版+包在可续装，升到目标/包没了清记录', () async {
    final dir = await Directory.systemTemp.createTemp('candy-pending-310');
    addTearDown(() => dir.delete(recursive: true));
    final apk = File('${dir.path}/guoapp-tv.apk');
    await apk.writeAsBytes([1, 2, 3]);
    await recordPendingAndroidInstall(
      targetVersion: '2.6.16+310',
      packagePath: apk.path,
      directory: dir,
    );
    final pending = await pendingAndroidInstall(
      '2.6.10+304',
      directory: dir,
    );
    expect(pending?.targetVersion, '2.6.16+310');
    expect(pending?.packagePath, apk.path);
    // 已升到目标版：清记录不再弹窗。
    expect(await pendingAndroidInstall('2.6.16+310', directory: dir), isNull);
    expect(
      File('${dir.path}/candy-pending-install.json').existsSync(),
      isFalse,
    );
    // 包被清掉：清记录，不拿空路径拉安装器。
    await recordPendingAndroidInstall(
      targetVersion: '2.6.16+310',
      packagePath: '${dir.path}/missing.apk',
      directory: dir,
    );
    expect(await pendingAndroidInstall('2.6.10+304', directory: dir), isNull);
    expect(
      File('${dir.path}/candy-pending-install.json').existsSync(),
      isFalse,
    );
  });

  test('安卓9权限/FileProvider契约：声明、authority、cache路径齐全', () {
    final manifest = File(
      'android/app/src/main/AndroidManifest.xml',
    ).readAsStringSync();
    expect(
      manifest,
      contains('android.permission.REQUEST_INSTALL_PACKAGES'),
    );
    expect(manifest, contains(r'android:authorities="${applicationId}.updates"'));
    expect(manifest, contains('android:grantUriPermissions="true"'));
    expect(manifest, contains('@xml/update_paths'));
    final paths = File(
      'android/app/src/main/res/xml/update_paths.xml',
    ).readAsStringSync();
    // 下载落 getApplicationCacheDirectory()/updates，
    // FileProvider 必须覆盖 cache/updates 否则 getUriForFile 抛错。
    expect(paths, contains('<cache-path name="updates" path="updates/"/>'));
    final updater = File('lib/app_updater.dart').readAsStringSync();
    expect(updater, contains("getApplicationCacheDirectory()).path, 'updates'"));
  });

  test('Kotlin安装拉起：逐包授权+ClipData+旧入口兜底+设置页兜底链', () {
    final kotlin = File(
      'android/app/src/main/kotlin/com/guoapp/UpdaterBridge.kt',
    ).readAsStringSync();
    // canRequestPackageInstalls 安卓 8+ 口径，安卓 9 同样走它。
    expect(kotlin, contains('canRequestPackageInstalls()'));
    // 授权穿 resolver：逐个处理包 grant + ClipData，
    // 不能只靠 FLAG_GRANT（TV 盒子安装器读不到会静默退出）。
    expect(kotlin, contains('grantUriPermission('));
    expect(kotlin, contains('queryIntentActivities('));
    expect(kotlin, contains('ClipData.newUri('));
    expect(kotlin, contains('com.android.packageinstaller'));
    // ACTION_VIEW 无处理者退安卓 9 正规旧入口。
    expect(kotlin, contains('Intent.ACTION_INSTALL_PACKAGE'));
    // 未知来源设置页逐级兜底，全打不开直达安装器，
    // 不吞错假报 permission。
    expect(kotlin, contains('ACTION_MANAGE_UNKNOWN_APP_SOURCES'));
    expect(kotlin, contains('ACTION_SECURITY_SETTINGS'));
    expect(kotlin, contains('tryOpenPermission()'));
    final install = kotlin
        .split('private fun install(')
        .last
        .split('private fun launchInstaller')
        .first;
    expect(install, contains('if (tryOpenPermission())'));
    expect(install, isNot(contains('openPermission(null)')));
  });

  test('Dart链路：授权后重试、mounted不门控、弹窗只关一次、续装', () {
    final prompt = File('lib/ui/update_prompt.dart').readAsStringSync();
    // 授权回来重试安装（旧逻辑 return 死路）两处：
    // 正常下载后 + 启动续装。
    expect('outcome = await AppUpdater.install('.allMatches(prompt).length,
        greaterThanOrEqualTo(2));
    expect(prompt, contains('_resumePendingAndroidInstall'));
    expect(prompt, contains('pendingAndroidInstall(current)'));
    // 设置页打不开不未捕获抛错。
    expect(prompt, contains('_installPermissionSettingsUnavailable'));
    expect(prompt, contains('on PlatformException'));
    // 下载弹窗只关一次，catch 不误退底层页。
    expect(prompt, contains('downloadDialogClosed'));
    final run = prompt
        .split('Future<void> _runInAppUpdate')
        .last
        .split('Future<void> _openMirrorDownload')
        .first;
    expect(run, isNot(contains('if (!context.mounted) return;\n    if (!await _ensureInstallPermission')));
    expect('closeDownloadDialog();'.allMatches(run).length, 2);
    // install 内先落待装记录再拉安装器。
    final updater = File('lib/app_updater.dart').readAsStringSync();
    final install = updater
        .split('static Future<String> install(')
        .last
        .split('static Future<String> _installWindows')
        .first;
    expect(
      install.indexOf('recordPendingAndroidInstall('),
      lessThan(install.indexOf("invokeMethod<Object?>('installApk'")),
    );
  });

  test('PC helper同类：fallback直装失败明示不泛化', () {
    final updater = File('lib/app_updater.dart').readAsStringSync();
    expect(updater, contains('fallback direct install failed'));
    expect(updater, contains('升级助手与安装包都未能启动'));
  });
}
