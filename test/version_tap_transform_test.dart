import 'dart:io';

import 'package:duanju_app/app_restart.dart';
import 'package:duanju_app/local_files.dart';
import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/ui/settings/settings_sections.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 307：PC 版本号连点变身——鼠标连点计数、变身显隐持久化、
/// 变回、桌面重启助手等旧进程退出（Windows 单实例互斥）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('连点计数：2 秒窗口内满 7 次触发，超时清零，触发后重新计', () {
    final counter = VersionTapCounter();
    final start = DateTime(2026, 12, 22, 15, 15);
    for (var i = 1; i < 7; i++) {
      expect(
        counter.registerTap(start.add(Duration(milliseconds: 200 * i))),
        i,
      );
    }
    expect(counter.registerTap(start.add(const Duration(seconds: 2))), 7);
    expect(counter.taps, 0, reason: '触发后清零，再连点 7 次变回');
    // 超时（间隔 >2 秒）重新计数。
    expect(counter.registerTap(start.add(const Duration(seconds: 3))), 1);
    expect(counter.registerTap(start.add(const Duration(seconds: 6))), 1);
    expect(
      counter.registerTap(
        start.add(const Duration(seconds: 6, milliseconds: 500)),
      ),
      2,
    );
  });

  test('变身状态持久化：开启后重开仍在，再切换变回', () async {
    SharedPreferences.setMockInitialValues({});
    final temp = await Directory.systemTemp.createTemp('candy-transform-');
    addTearDown(() => temp.delete(recursive: true));
    final preferences = await SharedPreferences.getInstance();
    final store = await LocalStore.open(
      preferences,
      LocalFiles(Directory('${temp.path}/data')),
    );
    addTearDown(store.dispose);
    expect(store.transformed, isFalse);
    expect(await store.toggleTransformed(), isTrue);
    expect(store.transformed, isTrue);
    // 重开（模拟重启后）仍变身，模块页四签显隐据此。
    final reopened = await LocalStore.open(
      preferences,
      LocalFiles(Directory('${temp.path}/data')),
    );
    addTearDown(reopened.dispose);
    expect(reopened.transformed, isTrue);
    expect(await reopened.toggleTransformed(), isFalse);
    expect(reopened.transformed, isFalse);
  });

  test('桌面重启助手：Windows 等 pid 退出再拉 exe，路径单引号转义', () {
    final win = restartHelperCommand(
      windows: true,
      waitPid: 4242,
      exe: r"C:\Program Files\com.jiaguoliang.candy\it's.exe",
    );
    expect(win.executable, 'powershell.exe');
    final command = win.args.last;
    expect(command, contains('Wait-Process -Id 4242'));
    expect(command, contains("it''s.exe"));
    expect(
      command.indexOf('Wait-Process'),
      lessThan(command.indexOf('Start-Process')),
    );
    final unix = restartHelperCommand(
      windows: false,
      waitPid: 4242,
      exe: '/opt/candy/candy',
    );
    expect(unix.executable, '/bin/sh');
    expect(unix.args, contains('4242'));
    expect(unix.args, contains('/opt/candy/candy'));
  });
}
