import 'package:duanju_app/diagnostics_report.dart';
import 'package:duanju_app/diary_service.dart';
import 'package:duanju_app/python_spider_host.dart';
import 'package:duanju_app/resource_settings.dart';
import 'package:duanju_app/ui/app_scope.dart';
import 'package:duanju_app/ui/settings/diagnostics_view.dart';
import 'package:duanju_app/ui/settings/diary_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';

void main() {
  group('redactSensitiveText', () {
    test('接口与订阅地址整段隐藏，含裸域名与节点链接', () {
      final text = redactSensitiveText(
        '接口 https://api.example.com/vod?ac=list&token=abc123 失败\n'
        '订阅地址：https://sub.example.net/link/SECRETTOKEN99?flag=clash\n'
        '裸地址 sub.example.org/link/xyz789 拉取失败\n'
        '节点 ss://YWVzLTI1Ni1nY206cGFzc3dvcmQ@node.example.com:8388#日本\n'
        '回环 http://127.0.0.1:9979/proxy/https://cdn.example.com/a.m3u8',
      );
      for (final secret in [
        'api.example.com',
        'abc123',
        'sub.example.net',
        'SECRETTOKEN99',
        'sub.example.org',
        'xyz789',
        'node.example.com',
        '8388',
        '127.0.0.1',
        'cdn.example.com',
      ]) {
        expect(text, isNot(contains(secret)), reason: secret);
      }
      expect(text, contains('[地址已隐藏]'));
      expect(text, contains('失败'));
    });

    test('token/cookie/账号密码键值对与请求头隐藏', () {
      final text = redactSensitiveText(
        'token=tok_live_123456 session: sess-abcdef\n'
        '"password": "p@ss w0rd" username=zhangsan\n'
        '密码：hunter2 账号：13800138000\n'
        'Cookie: uid=42; sessionid=deadbeefcafe; theme=dark\n'
        'Set-Cookie: auth=xyz; Path=/; HttpOnly\n'
        'Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.signaturepart\n'
        'api_key=sk-1234567890abcdefghij 邮箱 user.name+tag@example.com',
      );
      for (final secret in [
        'tok_live_123456',
        'sess-abcdef',
        'p@ss',
        'zhangsan',
        'hunter2',
        '13800138000',
        'uid=42',
        'deadbeefcafe',
        'auth=xyz',
        'eyJhbGciOiJIUzI1NiJ9',
        'sk-1234567890abcdefghij',
        'user.name+tag@example.com',
      ]) {
        expect(text, isNot(contains(secret)), reason: secret);
      }
      expect(text, contains('[已隐藏]'));
    });

    test('本地路径敏感段隐藏，普通文案保留', () {
      final text = redactSensitiveText(
        '读取失败 C:\\Users\\zhangsan\\AppData\\Roaming\\Candy\\store.json\n'
        '迁移 /home/zhangsan/.local/share/candy -> /Users/zhangsan/Library/Candy\n'
        '热加载 /storage/emulated/0/Download/Candy/py/secret_spider.py 失败\n'
        '数据 /data/user/0/com.example.candy/files/config.json\n'
        '家目录 ~/Candy/modules/pkg.zip',
      );
      for (final secret in [
        'zhangsan',
        'secret_spider',
        'com.example.candy',
        'store.json',
        'pkg.zip',
      ]) {
        expect(text, isNot(contains(secret)), reason: secret);
      }
      expect(text, contains('[本地路径已隐藏]'));
      expect(text, contains('读取失败'));
    });

    test('裸长令牌隐藏，正常日志不误伤', () {
      final text = redactSensitiveText(
        '[10:00:00.0] [Stream] upstream_status cdn.test HTTP 403 '
        'asset=segment path=/a.ts version=2.5.56 episodes=80\n'
        'sign a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6 '
        'blob Ab3dEf6hIjKlMnOpQrStUvWxYz0123456789abcd',
      );
      expect(text, contains('HTTP 403'));
      expect(text, contains('2.5.56'));
      expect(text, contains('episodes=80'));
      expect(text, isNot(contains('a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6')));
      expect(text, isNot(contains('Ab3dEf6hIjKlMnOpQrStUvWxYz0123456789abcd')));
    });
  });

  group('摘要', () {
    test('proxyStatusText 只报开/关与模式', () {
      expect(proxyStatusText('direct'), '关（直连）');
      expect(proxyStatusText('manual'), '开（手动代理）');
      expect(proxyStatusText('mihomo', mihomoRunning: true), contains('运行中'));
      expect(proxyStatusText('mihomo'), contains('未运行'));
      expect(proxyStatusText('auto'), contains('自动'));
      expect(proxyStatusText(''), '未知');
    });

    test('humanizeRecentError 归因一句人话且不回引原文', () {
      expect(humanizeRecentError(const ['[10:00:00.0] 启动完成']), '最近未发现明显错误');
      final forbidden = humanizeRecentError(const [
        '[10:00:00.0] 启动完成',
        '[10:01:02.3] [Stream] upstream_status HTTP 403 https://x.example.com/a?token=t',
      ]);
      expect(forbidden, contains('403'));
      expect(forbidden, contains('10:01:02.3'));
      expect(forbidden, isNot(contains('example.com')));
      expect(
        humanizeRecentError(const ['[10:02:00.0] 请求超时 timeout']),
        contains('连接超时'),
      );
      expect(
        humanizeRecentError(const ['[10:03:00.0] 应用崩溃 crash']),
        contains('崩溃'),
      );
    });

    test('buildDiagnosticsReport 结构化且全程脱敏', () {
      final report = buildDiagnosticsReport(
        version: '2.5.56+250',
        platform: 'android 14',
        sourceName: '红果',
        proxyStatus: proxyStatusText('manual'),
        entries: const [
          '[10:00:00.0] 接口 https://api.example.com/?token=secret1 失败 HTTP 500',
        ],
      );
      expect(report, contains('糖果诊断报告（已脱敏）'));
      expect(report, contains('版本：2.5.56+250'));
      expect(report, contains('当前源：红果'));
      expect(report, contains('代理出口：开（手动代理）'));
      expect(report, contains('最近错误：服务器暂时出错（5xx）'));
      expect(report, contains('日志条数：1'));
      expect(report, isNot(contains('api.example.com')));
      expect(report, isNot(contains('secret1')));
    });

    test('308 导出报告含 Python 段且文案分型', () {
      // 文件完整但启动即退：明示不是缺文件。
      final intactButDead = pythonRuntimeStatusText(
        PythonRuntimeDiagnostics(
          found: true,
          bundled: true,
          missingFiles: const [],
          runningWorkers: 0,
          lastExit: PythonWorkerExitRecord(
            exitCode: 1,
            phase: 'startup',
            siteName: '咕噜',
            stderrTail: 'ModuleNotFoundError https://api.example.com/x',
            at: DateTime(2026, 12, 22, 17, 0, 0),
          ),
        ),
      );
      expect(intactButDead, contains('文件完整但启动失败'));
      expect(intactButDead, contains('退出码 1'));
      expect(intactButDead, contains('2026-12-22 17:00:00'));
      expect(intactButDead, isNot(contains('api.example.com')));
      // 缺文件：明示损坏缺什么，与上分型不同。
      final missing = pythonRuntimeStatusText(
        const PythonRuntimeDiagnostics(
          found: true,
          bundled: true,
          missingFiles: ['host/cachetools.py'],
          runningWorkers: 0,
          lastExit: null,
        ),
      );
      expect(missing, contains('运行时损坏'));
      expect(missing, contains('host/cachetools.py'));
      final report = buildDiagnosticsReport(
        version: '2.6.14+308',
        platform: 'windows',
        sourceName: '咕噜',
        proxyStatus: proxyStatusText('direct'),
        entries: const [],
        pythonStatus: intactButDead,
      );
      expect(report, contains('Python 运行时：文件完整但启动失败'));
      expect(report, contains('退出码 1'));
      // 不传 pythonStatus（手机/TV）不摆空段。
      final noPython = buildDiagnosticsReport(
        version: '2.6.14+308',
        platform: 'android',
        sourceName: '',
        proxyStatus: proxyStatusText('direct'),
        entries: const [],
      );
      expect(noPython, isNot(contains('Python 运行时：')));
    });
  });

  group('复制入口', () {
    late String? clipboard;

    setUp(() {
      clipboard = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboard = (call.arguments as Map)['text'] as String?;
            }
            return null;
          });
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
      await DiaryService.clear();
    });

    testWidgets(
      '诊断导出复制的是脱敏结构化报告',
      (tester) async {
        final store = await openStore();
        final repository = FakeRepository()
          ..resource = const ResourceSettings(proxyMode: 'manual');
        await DiaryService.clear();
        DiaryService.add(
          '[Source] 接口 https://api.example.com/vod?token=secret9 失败 HTTP 403',
        );
        await tester.pumpWidget(
          AppScope(
            repository: repository,
            version: '2.5.56+250',
            formFactor: FormFactor.phone,
            child: MaterialApp(
              home: Scaffold(body: DiagnosticsView(store: store)),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(find.text('当前源'), findsOneWidget);
        expect(find.text('开（手动代理）'), findsOneWidget);
        // 平台版本串长度随运行环境变，信息卡高度不固定，导出
        // 按钮可能落在 ListView 缓存区外尚未构建；ensureVisible
        // 要求元素已存在，必须 scrollUntilVisible 滚到构建为止。
        await tester.scrollUntilVisible(find.text('导出诊断（复制，已脱敏）'), 200);
        await tester.pump();
        await tester.tap(find.text('导出诊断（复制，已脱敏）'));
        // 导出前现读原生日志与崩溃证据（真实文件 IO），
        // fake async 区 pump 推不动，必须 runAsync 等真实异步完成。
        // 308 导出多一轮 Python 退出记录读回（平台通道+文件
        // IO），fake async 每轮只推进一跳：有界轮询等 clipboard。
        for (var i = 0; i < 30 && clipboard == null; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)),
          );
          await tester.pump();
        }
        expect(clipboard, isNotNull);
        expect(clipboard, contains('糖果诊断报告（已脱敏）'));
        expect(clipboard, contains('最近崩溃'));
        expect(clipboard, contains('代理出口：开（手动代理）'));
        expect(clipboard, isNot(contains('api.example.com')));
        expect(clipboard, isNot(contains('secret9')));
      },
      // 封顶 90 秒防挂死拖整步（此前无封顶挂满 10 分钟）。
      timeout: const Timeout(Duration(seconds: 90)),
    );

    testWidgets('日记复制全部同样脱敏', (tester) async {
      await DiaryService.clear();
      DiaryService.add('订阅 https://sub.example.net/link/SECRET99 拉取失败');
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: DiaryView())),
      );
      await tester.pump();
      await tester.tap(find.text('复制全部（已脱敏）'));
      await tester.pump();
      expect(clipboard, isNotNull);
      expect(clipboard, isNot(contains('sub.example.net')));
      expect(clipboard, isNot(contains('SECRET99')));
      expect(clipboard, contains('[地址已隐藏]'));
    }, timeout: const Timeout(Duration(seconds: 90)));
  });
}
