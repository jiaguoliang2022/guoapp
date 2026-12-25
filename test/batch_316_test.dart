import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 316：TV 在线升级「toast 报已打开、安装界面没出来」。
/// 310→312 安装链代码字节级未变，是 VIEW+grant 路径在
/// VIDAA 真机间歇静默失败且无状态回调假报成功。锁住新
/// 契约：PackageInstaller session 主路、状态回调、看门狗
/// 失败弹窗、手动副本、queries 可见性，防回退假报。
void main() {
  test('Kotlin：session主路+状态receiver+公共副本+MATCH_ALL', () {
    final kotlin = File(
      'android/app/src/main/kotlin/com/guoapp/UpdaterBridge.kt',
    ).readAsStringSync();
    expect(kotlin, contains('PackageInstaller.SessionParams'));
    expect(kotlin, contains('MODE_FULL_INSTALL'));
    expect(kotlin, contains('STATUS_PENDING_USER_ACTION'));
    expect(kotlin, contains('class InstallStatusReceiver'));
    expect(kotlin, contains('copyToPublicUpdates'));
    expect(kotlin, contains('Download/Candy/updates'));
    // 310 VIEW 兜底保留，grant 查询放宽到全部处理者。
    expect(kotlin, contains('Intent.ACTION_INSTALL_PACKAGE'));
    expect(kotlin, contains('PackageManager.MATCH_ALL'));
    expect(kotlin, isNot(contains('MATCH_DEFAULT_ONLY')));
    // session 失败落 VIEW，不直接报错死路。
    expect(kotlin, contains('startPackageInstallerSession(file)'));
    expect(kotlin, contains('"outcome" to "session"'));
  });

  test('Manifest：receiver声明+apk queries可见性', () {
    final manifest = File(
      'android/app/src/main/AndroidManifest.xml',
    ).readAsStringSync();
    expect(manifest, contains('.InstallStatusReceiver'));
    expect(manifest, contains('com.jiaguoliang.candy.INSTALL_STATUS'));
    expect(manifest, contains('application/vnd.android.package-archive'));
    expect(manifest, contains('android.intent.action.INSTALL_PACKAGE'));
  });

  test('Dart：pending才报已打开、看门狗、失败重试/手动/扫码', () {
    final prompt = File('lib/ui/update_prompt.dart').readAsStringSync();
    // 「已打开」只在状态回调 pending 后出现（两处收尾都
    // 判 result == 'pending'），不再 outcome 无条件 toast。
    expect("result == 'pending'".allMatches(prompt).length, 2);
    expect(prompt, contains('_InstallWaitDialog'));
    expect(prompt, contains('Duration(seconds: 25)'));
    expect(prompt, contains('重试安装'));
    expect(prompt, contains('手动安装'));
    expect(prompt, contains('QrImageView'));
    expect(prompt, contains('https://jiaguoliang2022.github.io/guoapp/'));
    expect(prompt, contains('lastPublicPackagePath'));
    // 续装与正常下载共用同一拉起闭环。
    expect(
      '_launchAndroidInstall('.allMatches(prompt).length,
      greaterThanOrEqualTo(3),
    );
    final updater = File('lib/app_updater.dart').readAsStringSync();
    expect(updater, contains('onInstallStatus'));
    expect(updater, contains("'installStatus'"));
    expect(updater, contains('lastPublicPackagePath'));
    // 空间预检（主因 data 满）：下载前查剩余、不足明示
    // 还需腾多少+清理引导，Kotlin 安装前二次拦截。
    expect(updater, contains('storageInfo'));
    expect(prompt, contains('存储空间可能不足'));
    expect(prompt, contains('还需腾出约'));
    expect(prompt, contains('先去清理'));
    final kotlin = File(
      'android/app/src/main/kotlin/com/guoapp/UpdaterBridge.kt',
    ).readAsStringSync();
    expect(kotlin, contains('insufficient_storage'));
    expect(kotlin, contains('StatFs'));
  });
}
