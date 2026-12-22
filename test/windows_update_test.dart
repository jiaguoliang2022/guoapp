import 'dart:io';

import 'package:duanju_app/app_updater.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Windows 升级助手：等进程退出、静默安装、自动重启', () {
    final script = windowsUpdateHelperScript();
    expect(script, contains('Wait-Process -Id \$WaitPid'));
    expect(script, contains('/VERYSILENT'));
    expect(script, contains('/SUPPRESSMSGBOXES'));
    expect(script, contains('Expand-Archive'));
    expect(script, contains("'userdata'"));
    expect(script, contains('Start-Process -FilePath \$Exe'));
  });

  test('306 助手：/DIR= 装回运行目录、双写日志、校验版本写结果', () {
    final script = windowsUpdateHelperScript();
    expect(script, contains(r'"/DIR=`"$appDir`""'));
    expect(script, contains('helper start'));
    expect(script, contains(r'$LogPath'));
    expect(script, contains('candy-update.log'));
    expect(script, contains('Write-Result'));
    expect(script, contains('version not upgraded'));
    expect(script, contains('kill leftover'));
    expect(script, contains('copy retry'));
    expect(script, contains('-Verb RunAs'));
  });

  test('307 助手：装完校验 python-runtime 关键文件不只 exe 版本', () {
    final script = windowsUpdateHelperScript();
    expect(script, contains('python runtime incomplete'));
    expect(script, contains(r'host\desktop_host.py'));
    expect(script, contains(r'Lib\site-packages\requests\__init__.py'));
    expect(script, contains('python3xx.dll'));
    expect(script, contains('runtime check ok'));
  });

  test('版本 build 比较与 Go 清单同口径', () {
    expect(compareUpdateBuilds('2.6.10+304', '2.6.11+305'), lessThan(0));
    expect(compareUpdateBuilds('2.6.12+306', '2.6.11+305'), greaterThan(0));
    expect(compareUpdateBuilds('2.6.11+305', '2.6.11+305'), 0);
  });

  test('升级状态：失败结算记 failedVersion，成功清状态', () async {
    final dir = await Directory.systemTemp.createTemp('candy-update-test');
    addTearDown(() => dir.delete(recursive: true));
    final store = UpdateStateStore(dir);
    await store.beginPending(
      targetVersion: '2.6.11+305',
      packagePath: 'C:/tmp/setup.exe',
      exePath: 'C:/app/guoapp.exe',
      downloadUrl: 'https://example.invalid/release',
    );
    expect(await store.helperAlive(), isFalse);
    await store.appendLog('helper start pid=1');
    expect(await store.helperAlive(), isTrue);
    final failure = await store.consumePending('2.6.10+304');
    expect(failure?.targetVersion, '2.6.11+305');
    expect(await store.failedVersion(), '2.6.11+305');
    // 已升到目标版：清 pending 与失败标记，不弹窗。
    await store.beginPending(
      targetVersion: '2.6.12+306',
      packagePath: 'C:/tmp/setup.exe',
      exePath: 'C:/app/guoapp.exe',
      downloadUrl: '',
    );
    expect(await store.consumePending('2.6.12+306'), isNull);
    expect(await store.failedVersion(), '');
    expect(await store.readLog(), contains('main start update'));
  });
}
