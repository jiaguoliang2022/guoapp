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
    expect(script, contains(r'host\cachetools.py'));
    expect(script, contains(r'host\base\htmlParser.py'));
  });

  test('307 setup.iss 静态校验：注释配平/禁用标识符/类型陷阱', () {
    // 本地无 iscc，CI windows job 才编译 Inno；三轮打包失败
    // （{ } 注释被 {app} 提前闭合、VarToStr 不存在、Lowercase
    // 收 Variant Type mismatch）都在此静态拦下，checks 分片
    // 先红、不等 windows job。
    final iss = File('windows/installer/setup.iss').readAsStringSync();
    final code = iss.split('[Code]').last;
    // [Code] 段禁用 { } 注释（正文 {app} 等常量会提前闭合），
    // 只许 (* *) 注释且配平。
    for (final line in code.split('\n')) {
      expect(line.trimLeft().startsWith('{'), isFalse, reason: line);
    }
    expect('(*'.allMatches(code).length, '*)'.allMatches(code).length);
    // Inno Pascal Script 不存在的标识符与 Variant 类型陷阱。
    for (final banned in ['VarToStr', 'Variant', 'CreateOleObject']) {
      expect(code, isNot(contains(banned)), reason: banned);
    }
    // 清理只杀 app 目录 python-runtime 前缀（尾随反斜杠边界），
    // PowerShell 按 ExecutablePath 前缀匹配，不误杀其它 Python。
    expect(code, contains(r"'\python-runtime\'"));
    expect(code, contains('StartsWith('));
    expect(code, contains('Stop-Process'));
    expect(code, contains('PrepareToInstall'));
    // 308 A: [InstallDelete] 整删旧 python-runtime（残留/
    // 混版清理），PrepareToInstall 先杀子进程顺序成立。
    final installDelete = iss
        .split('[InstallDelete]')
        .last
        .split('[Files]')
        .first;
    expect(
      installDelete,
      contains(r'Type: filesandordirs; Name: "{app}\python-runtime"'),
    );
    // 只删运行时目录，不误删用户数据目录。
    expect(installDelete, isNot(contains('userdata')));
    expect(installDelete, isNot(contains('{localappdata}')));
    expect(installDelete, isNot(contains('{userappdata}')));
  });

  test('308 CI windows 真 ping 阻塞：静默装后 host ping+import', () {
    final workflow = File('.github/workflows/build.yml').readAsStringSync();
    final step = workflow.split('Python runtime installed smoke').last;
    final body = step.split('- uses: actions/upload-artifact').first;
    // 阻塞发版：本步不许 continue-on-error。
    expect(body, isNot(contains('continue-on-error: true')));
    expect(body, contains('stale-marker-308'));
    expect(body, contains('desktop_host.py'));
    expect(body, contains('"op": "ping"'));
    expect(body, contains('import requests, Crypto, lxml, pyquery'));
    expect(body, contains('cachetools, ujson, jsonpath'));
    expect(body, contains('base.htmlParser'));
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
