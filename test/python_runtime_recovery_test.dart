import 'dart:convert';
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
    await writeSized('$win/host/jsonpath.py', 200);
    await writeSized('$win/host/cachetools.py', 200);
    await writeSized('$win/host/ujson.py', 200);
    await writeSized('$win/host/base/spider.py', 200);
    await writeSized('$win/host/base/htmlParser.py', 200);
    await writeSized('$win/host/base/__init__.py', 0);
    await writeSized('$win/runtime-manifest.json', 50);
    await writeSized('$win/Lib/os.py', 200);
    await writeSized('$win/Lib/threading.py', 200);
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
    // 308 清单补垫片与 base/__init__.py：删任一必须报缺。
    await File('$win/host/cachetools.py').delete();
    await File('$win/host/base/__init__.py').delete();
    final missing2 = pythonRuntimeMissingFiles(winLoc);
    expect(missing2, contains('host/cachetools.py'));
    expect(missing2, contains('host/base/__init__.py'));

    final unix = '${temp.path}/unix';
    await writeSized('$unix/bin/python3', 20 * 1024);
    await writeSized('$unix/lib/libpython3.12.so', 1100 * 1024);
    await writeSized('$unix/host/desktop_host.py', 200);
    await writeSized('$unix/host/spider_runner.py', 200);
    await writeSized('$unix/host/jsonpath.py', 200);
    await writeSized('$unix/host/cachetools.py', 200);
    await writeSized('$unix/host/ujson.py', 200);
    await writeSized('$unix/host/base/spider.py', 200);
    await writeSized('$unix/host/base/htmlParser.py', 200);
    await writeSized('$unix/host/base/__init__.py', 0);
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

  test('308 环境净化：剔 PYTHONHOME 等四项，保 UTF8 加 NOUSERSITE', () {
    final env = pythonWorkerEnvironment({
      'PATH': '/usr/bin',
      'PYTHONHOME': '/bogus',
      'pythonpath': '/bogus2',
      'PYTHONSTARTUP': '/bogus.py',
      'PYTHONEXECUTABLE': '/bogus/python',
      'PYTHONUTF8': '0',
    });
    expect(env['PATH'], '/usr/bin');
    expect(env.containsKey('PYTHONHOME'), isFalse);
    expect(env.containsKey('pythonpath'), isFalse);
    expect(env.containsKey('PYTHONSTARTUP'), isFalse);
    expect(env.containsKey('PYTHONEXECUTABLE'), isFalse);
    expect(env['PYTHONUTF8'], '1');
    expect(env['PYTHONNOUSERSITE'], '1');
    expect(env['PYTHONDONTWRITEBYTECODE'], '1');
  });

  test('308 回归脚本 import 垫片 + cwd 固定宿主目录', () async {
    if (!hostScript.existsSync()) {
      markTestSkipped('共享宿主源码不在工作目录');
      return;
    }
    final temp = await Directory.systemTemp.createTemp('candy-shim-');
    addTearDown(() => temp.delete(recursive: true));
    final script = File('${temp.path}/shim.py');
    await script.writeAsString(
      'import os\n'
      'import cachetools, ujson, jsonpath\n'
      'from base.htmlParser import jsoup\n'
      'from base.spider import Spider as BaseSpider\n'
      'class Spider(BaseSpider):\n'
      '    def homeContent(self, filter):\n'
      '        return {"class": [{"type_id": os.getcwd(),'
      ' "type_name": cachetools.TTLCache.__name__ + ujson.dumps([1])'
      ' + str(jsonpath.jsonpath({"a": 1}, "a")) + jsoup.__name__}]}\n',
    );
    final host = DesktopPythonSpiderHost(
      location: PythonRuntimeLocation(pythonExe, hostScript.path, false),
      workerCount: 1,
    );
    addTearDown(host.dispose);
    final home = await host.call(
      script.path,
      ext: '',
      method: 'homeContent',
      args: [true],
      siteKey: 'shim',
    );
    expect(home, contains('TTLCache'));
    expect(home, contains('jsoup'));
    // cwd 固定运行时根（开发兜底为宿主目录），不随启动目录漂移。
    expect(home, contains('python-spider'));
  });

  test('308 退出记录落盘 + 自检真 ping', () async {
    if (!hostScript.existsSync()) {
      markTestSkipped('共享宿主源码不在工作目录');
      return;
    }
    final temp = await Directory.systemTemp.createTemp('candy-exit-');
    addTearDown(() => temp.delete(recursive: true));
    final recordFile = File('${temp.path}/python-last-exit.json');
    DesktopPythonSpiderHost.exitRecordFileOverride = recordFile;
    addTearDown(() => DesktopPythonSpiderHost.exitRecordFileOverride = null);
    final script = File('${temp.path}/die.py');
    await script.writeAsString(
      'import os\n'
      'from base.spider import Spider as BaseSpider\n'
      'class Spider(BaseSpider):\n'
      '    def playerContent(self, flag, id, vipFlags):\n'
      '        os._exit(9)\n',
    );
    final host = DesktopPythonSpiderHost(
      location: PythonRuntimeLocation(pythonExe, hostScript.path, false),
      workerCount: 1,
    );
    addTearDown(host.dispose);
    await expectLater(
      host.call(
        script.path,
        ext: '',
        method: 'playerContent',
        args: ['线1', '1', const []],
        siteName: '落盘站',
      ),
      throwsA(isA<PythonSpiderHostFailure>()),
    );
    // 落盘异步：有界轮询等文件出现并解码回读。
    PythonWorkerExitRecord? restored;
    for (var i = 0; i < 50 && restored == null; i++) {
      if (await recordFile.exists()) {
        final text = await recordFile.readAsString();
        if (text.isNotEmpty) {
          restored = PythonWorkerExitRecord.fromJson(jsonDecode(text));
        }
      }
      if (restored == null) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    expect(restored?.exitCode, 9, reason: '退出记录已落盘');
    expect(restored?.siteName, '落盘站');
    // toJson/fromJson 往返。
    final roundTrip = PythonWorkerExitRecord.fromJson(restored!.toJson());
    expect(roundTrip?.exitCode, 9);
    expect(roundTrip?.phase, 'running');
    // 自检真 ping：复用活宿主拉起新 worker 往返成功。
    final result = await DesktopPythonSpiderHost.selfTest();
    expect(result.ok, isTrue, reason: result.message);
    expect(result.message, contains('自检通过'));
  });
}
