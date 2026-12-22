import 'dart:io';

import 'package:duanju_app/python_spider_host.dart';
import 'package:flutter_test/flutter_test.dart';

/// 307：Python worker 进程退出恢复——读操作自动重拉重试、
/// 错误分型、stderr/退出码诊断、运行时完整性、优雅关闭。
String get pythonExe => Platform.isWindows ? 'python' : 'python3';
File get hostScript =>
    File('android/shared/python-spider/desktop_host.py').absolute;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<File> writeSized(String path, int bytes) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List.filled(bytes, 65));
    return file;
  }

  test('完整性校验：Windows/Unix 关键文件齐全通过，缺 dll/依赖明示', () async {
    final temp = await Directory.systemTemp.createTemp('candy-int-');
    addTearDown(() => temp.delete(recursive: true));
    const deps = ['requests', 'bs4', 'Crypto', 'pyquery', 'lxml', 'json5'];

    final win = '${temp.path}/win';
    await writeSized('$win/python.exe', 20 * 1024);
    await writeSized('$win/python312.dll', 1100 * 1024);
    await writeSized('$win/host/desktop_host.py', 200);
    await writeSized('$win/host/spider_runner.py', 200);
    await writeSized('$win/host/base/spider.py', 200);
    await writeSized('$win/runtime-manifest.json', 50);
    await writeSized('$win/Lib/os.py', 200);
    await writeSized('$win/Lib/encodings/__init__.py', 50);
    for (final dep in deps) {
      await writeSized('$win/Lib/site-packages/$dep/__init__.py', 50);
    }
    final winLoc = PythonRuntimeLocation(
      '$win/python.exe',
      '$win/host/desktop_host.py',
      true,
      root: win,
    );
    expect(pythonRuntimeMissingFiles(winLoc), isEmpty);
    await File('$win/python312.dll').delete();
    await File('$win/Lib/site-packages/lxml/__init__.py').delete();
    final missing = pythonRuntimeMissingFiles(winLoc);
    expect(missing, contains('python3xx.dll'));
    expect(missing, contains('Lib/site-packages/lxml/__init__.py'));

    final unix = '${temp.path}/unix';
    await writeSized('$unix/bin/python3', 20 * 1024);
    await writeSized('$unix/lib/libpython3.12.so', 1100 * 1024);
    await writeSized('$unix/host/desktop_host.py', 200);
    await writeSized('$unix/host/spider_runner.py', 200);
    await writeSized('$unix/host/base/spider.py', 200);
    await writeSized('$unix/runtime-manifest.json', 50);
    await writeSized('$unix/lib/python3.12/os.py', 200);
    await writeSized('$unix/lib/python3.12/encodings/__init__.py', 50);
    for (final dep in deps) {
      await writeSized(
        '$unix/lib/python3.12/site-packages/$dep/__init__.py',
        50,
      );
    }
    expect(
      pythonRuntimeMissingFiles(
        PythonRuntimeLocation(
          '$unix/bin/python3',
          '$unix/host/desktop_host.py',
          true,
          root: unix,
        ),
      ),
      isEmpty,
    );
    // 开发兜底不校验。
    expect(
      pythonRuntimeMissingFiles(
        const PythonRuntimeLocation('python3', '/x/host.py', false),
      ),
      isEmpty,
    );
  });

  test('读操作进程崩溃自动重拉重试一次成功；播放不盲重试且带站名分型', () async {
    if (!hostScript.existsSync()) {
      markTestSkipped('共享宿主源码不在工作目录');
      return;
    }
    final temp = await Directory.systemTemp.createTemp('candy-crash-');
    addTearDown(() => temp.delete(recursive: true));
    final marker = '${temp.path}/marker';
    final script = File('${temp.path}/crashy.py');
    await script.writeAsString(
      'import os, sys\n'
      'from base.spider import Spider as BaseSpider\n'
      'MARKER = r"$marker"\n'
      'class Spider(BaseSpider):\n'
      '    def _maybe_crash(self):\n'
      '        if not os.path.exists(MARKER):\n'
      '            with open(MARKER, "w") as fh:\n'
      '                fh.write("1")\n'
      '            print("boom-stderr", file=sys.stderr, flush=True)\n'
      '            os._exit(3)\n'
      '    def homeContent(self, filter):\n'
      '        self._maybe_crash()\n'
      '        return {"class": [{"type_id": "1", "type_name": "电影"}]}\n'
      '    def playerContent(self, flag, id, vipFlags):\n'
      '        self._maybe_crash()\n'
      '        return {"parse": 0, "url": "https://example.com/x.m3u8"}\n',
    );
    final host = DesktopPythonSpiderHost(
      location: PythonRuntimeLocation(pythonExe, hostScript.path, false),
      workerCount: 1,
    );
    addTearDown(host.dispose);
    // homeContent 第一次崩溃（exit 3），自动重拉重试成功。
    final home = await host.call(
      script.path,
      ext: '',
      method: 'homeContent',
      args: [true],
      siteKey: 'crashy',
      siteName: '咕噜',
    );
    expect(home, contains('电影'));
    final diag = DesktopPythonSpiderHost.diagnostics();
    expect(diag.lastExit?.exitCode, 3);
    expect(diag.lastExit?.phase, 'running');
    expect(diag.lastExit?.siteName, '咕噜');
    expect(diag.lastExit?.stderrTail, contains('boom-stderr'));
    // playerContent 崩溃不重试：删 marker 后只跑一次就报错。
    await File(marker).delete();
    await expectLater(
      host.call(
        script.path,
        ext: '',
        method: 'playerContent',
        args: ['线1', '7', const []],
        siteKey: 'crashy',
        siteName: '咕噜',
      ),
      throwsA(
        predicate(
          (e) =>
              e is PythonSpiderHostFailure &&
              e.kind == PythonHostFailureKind.scriptCrash &&
              e.exitCode == 3 &&
              e.message.contains('咕噜') &&
              e.message.contains('崩溃'),
        ),
      ),
    );
    expect(File(marker).existsSync(), isTrue, reason: '只执行了一次未重试');
  });

  test('启动即退分型运行时损坏带退出码，诊断记 stderr；读重试一次后报错', () async {
    final temp = await Directory.systemTemp.createTemp('candy-boot-');
    addTearDown(() => temp.delete(recursive: true));
    final count = File('${temp.path}/count');
    final fakeHost = File('${temp.path}/fake_host.py');
    await fakeHost.writeAsString(
      'import sys\n'
      'with open(r"${count.path}", "a") as fh:\n'
      '    fh.write("x")\n'
      'print("boot-fail-stderr", file=sys.stderr, flush=True)\n'
      'sys.exit(7)\n',
    );
    final host = DesktopPythonSpiderHost(
      location: PythonRuntimeLocation(pythonExe, fakeHost.path, false),
      workerCount: 1,
    );
    addTearDown(host.dispose);
    await expectLater(
      host.call(
        '${temp.path}/x.py',
        ext: '',
        method: 'homeContent',
        args: [true],
        siteName: '咕噜',
      ),
      throwsA(
        predicate(
          (e) =>
              e is PythonSpiderHostFailure &&
              e.kind == PythonHostFailureKind.runtimeBroken &&
              e.exitCode == 7 &&
              e.message.contains('启动即退出') &&
              e.message.contains('重装'),
        ),
      ),
    );
    // 读操作重试一次：共拉起 2 次。
    expect(count.readAsStringSync(), 'xx');
    final diag = DesktopPythonSpiderHost.diagnostics();
    expect(diag.lastExit?.phase, 'startup');
    expect(diag.lastExit?.exitCode, 7);
    expect(diag.lastExit?.stderrTail, contains('boot-fail-stderr'));
  });

  test('完整性预检拦截残缺运行时并明示缺文件', () async {
    final temp = await Directory.systemTemp.createTemp('candy-broken-');
    addTearDown(() => temp.delete(recursive: true));
    final root = '${temp.path}/python-runtime';
    await writeSized('$root/python.exe', 20 * 1024);
    await writeSized('$root/host/desktop_host.py', 200);
    final host = DesktopPythonSpiderHost(
      location: PythonRuntimeLocation(
        '$root/python.exe',
        '$root/host/desktop_host.py',
        true,
        root: root,
      ),
      workerCount: 1,
    );
    addTearDown(host.dispose);
    await expectLater(
      host.call(
        '${temp.path}/x.py',
        ext: '',
        method: 'categoryContent',
        args: ['1', '1', false, const {}],
        siteName: '咕噜',
      ),
      throwsA(
        predicate(
          (e) =>
              e is PythonSpiderHostFailure &&
              e.kind == PythonHostFailureKind.runtimeBroken &&
              e.message.contains('损坏') &&
              e.message.contains('重装'),
        ),
      ),
    );
  });

  test('disposeAll 优雅关闭全部 worker，之后请求明确失败', () async {
    if (!hostScript.existsSync()) {
      markTestSkipped('共享宿主源码不在工作目录');
      return;
    }
    final temp = await Directory.systemTemp.createTemp('candy-disp-');
    addTearDown(() => temp.delete(recursive: true));
    final script = File('${temp.path}/demo.py');
    await script.writeAsString(
      'from base.spider import Spider as BaseSpider\n'
      'class Spider(BaseSpider):\n'
      '    def homeContent(self, filter):\n'
      '        return {"class": []}\n',
    );
    final host = DesktopPythonSpiderHost(
      location: PythonRuntimeLocation(pythonExe, hostScript.path, false),
      workerCount: 1,
    );
    addTearDown(host.dispose);
    await host.call(script.path, ext: '', method: 'homeContent', args: [true]);
    expect(
      DesktopPythonSpiderHost.diagnostics().runningWorkers,
      greaterThan(0),
    );
    await DesktopPythonSpiderHost.disposeAll();
    expect(DesktopPythonSpiderHost.diagnostics().runningWorkers, 0);
    await expectLater(
      host.call(script.path, ext: '', method: 'homeContent', args: [true]),
      throwsA(isA<PythonSpiderHostFailure>()),
    );
  });
}
