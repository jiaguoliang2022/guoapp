import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/android_spiders.dart';
import 'package:duanju_app/local_loopback.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/web_sniff.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('纯函数', () {
    test('站点种类判定与 Go 对齐', () {
      expect(androidSpiderKindOf({'api': 'csp_Demo'}), 'java');
      expect(androidSpiderKindOf({'api': 'https://x.com/a.py?t=1'}), 'python');
      expect(androidSpiderKindOf({'api': 'https://x.com/a.js'}), '');
      expect(androidSpiderKindOf({'api': 'https://x.com/api.php'}), '');
      // /py/ 下缺点号（实测 py.json 乐色图）仍认 Python。
      expect(
        androidSpiderKindOf({'api': 'https://x.com/py/乐色图[图]py'}),
        'python',
      );
    });

    test('desktop 显式值原样保留，不被安卓宿主静默覆盖', () {
      // 显式 desktop:true + android:true：保留 true（执行走
      // 安卓通道，桌面标志仅 !_android 时决定路径）。
      final both = AndroidSpiderService(android: true, desktop: true);
      expect(both.isAndroid, isTrue);
      expect(both.isDesktop, isTrue);
      // 显式 desktop:false 同样保留。
      expect(
        AndroidSpiderService(android: false, desktop: false).isDesktop,
        isFalse,
      );
      expect(
        AndroidSpiderService(android: false, desktop: true).isDesktop,
        isTrue,
      );
      // 未显式传 desktop 时安卓宿主不推断桌面（CI Linux 上
      // 跑安卓用例不误报缺 Python 运行时）。
      expect(AndroidSpiderService(android: true).isDesktop, isFalse);
    });

    test('旧本地代理播放地址明确报错，不拿死地址去播', () {
      // 带端口的回环代理视为活服务，放行。
      expect(
        isRemovedLocalProxyAddress('http://127.0.0.1:9978/proxy?do=ck'),
        isFalse,
      );
      expect(isRemovedLocalProxyAddress('http://localhost/proxy/x'), isTrue);
      expect(isRemovedLocalProxyAddress('https://x.com/proxy?u=1'), isFalse);
      // getProxyUrl 随机端口真代理放行（Python/JS 本地代理分发）。
      expect(
        isRemovedLocalProxyAddress('http://127.0.0.1:12345/proxy?do=js'),
        isFalse,
      );
      expect(
        spiderPlaybackTarget({
          'url': 'http://127.0.0.1:12345/proxy?do=js&url=x',
        }).address,
        contains('12345'),
      );
      expect(
        spiderPlaybackTarget({
          'url': 'http://127.0.0.1:9978/proxy?do=ck&url=x',
        }).address,
        contains('9978'),
      );
      expect(
        () =>
            spiderPlaybackTarget({'url': 'http://127.0.0.1/proxy?do=py&url=x'}),
        throwsA(
          isA<AndroidSpiderFailure>().having(
            (failure) => failure.message,
            'message',
            contains('本地代理'),
          ),
        ),
      );
    });

    test('站点 id 与 Go catvodModuleID 同规则', () {
      expect(androidSpiderSiteId('My Site!'), 'catvod-my-site');
      expect(androidSpiderSiteId(''), 'catvod-site');
      expect(androidSpiderSiteId('a' * 40).length, lessThanOrEqualTo(32));
      // 中文 key 归一有损，追加 FNV-1a 哈希后缀互不碰撞
      // （摸鱼配置 21 个中文 key 曾全撞 catvod-site）。
      expect(androidSpiderSiteId('凝光'), 'catvod-site-4fd5ed2d');
      expect(androidSpiderSiteId('素笺'), 'catvod-site-5155f289');
      expect(androidSpiderSiteId('凝光'), isNot(androidSpiderSiteId('素笺')));
      // 超长 key 同前缀靠哈希后缀区分。
      expect(
        androidSpiderSiteId('${'a' * 40}b'),
        isNot(androidSpiderSiteId('${'a' * 40}c')),
      );
    });

    test('ext 透传形态', () {
      expect(spiderExtText(null), '');
      expect(spiderExtText('https://x.com/ext.json'), 'https://x.com/ext.json');
      expect(spiderExtText({'a': 1}), '{"a":1}');
    });

    test('ext 相对路径判定：加密串/token 不补全', () {
      expect(isRelativeSpiderExtPath('./ext.json'), isTrue);
      expect(isRelativeSpiderExtPath('../ext.json'), isTrue);
      expect(isRelativeSpiderExtPath('/ext.json'), isTrue);
      expect(isRelativeSpiderExtPath('json/ext.json'), isTrue);
      // 反斜杠相对路径与模块包 zip 引用同口径。
      expect(isRelativeSpiderExtPath(r'py\ext.json'), isTrue);
      expect(isRelativeSpiderExtPath(r'..\modules\包.zip'), isTrue);
      expect(isRelativeSpiderExtPath('modules/包.zip'), isTrue);
      expect(
        isRelativeSpiderExtPath('Acf4n+FgSJlps29/o2jh4T6D4bOxYn8j=='),
        isFalse,
      );
      expect(
        isRelativeSpiderExtPath('7lj763gg0939791h1l3888jig44gi291li'),
        isFalse,
      );
      expect(isRelativeSpiderExtPath('1'), isFalse);
      expect(isRelativeSpiderExtPath('www.example.com'), isFalse);
      expect(isRelativeSpiderExtPath(' {"a":1}'), isFalse);
      expect(isRelativeSpiderExtPath('https://x.com/ext.json'), isFalse);
    });

    test('本地路径与 ext 对象相对路径解析', () {
      expect(
        androidSpiderLocalPath('file:///data/配置/py.json'),
        '/data/配置/py.json',
      );
      expect(androidSpiderLocalPath('/data/py.json'), '/data/py.json');
      expect(androidSpiderLocalPath('https://x.com/py.json'), isNull);
      final base = Uri.parse('https://jh.example.com/dir/py.json');
      expect(
        resolveSpiderExtRelative({
          'url': './json/ext.json',
          'list': ['../shared.txt', 'token123'],
        }, base),
        {
          'url': 'https://jh.example.com/dir/json/ext.json',
          'list': ['https://jh.example.com/shared.txt', 'token123'],
        },
      );
      expect(
        resolveSpiderExtRelative('./json/ext.json', Uri.file('/data/配置.json')),
        '/data/json/ext.json',
      );
    });

    test('筛选编码 ~f~ 解码', () {
      final encoded = base64Url
          .encode(utf8.encode(jsonEncode({'area': 'cn', 'year': '2024'})))
          .replaceAll('=', '');
      final decoded = decodeSpiderCategory('movie~f~$encoded');
      expect(decoded.tid, 'movie');
      expect(decoded.extend, {'area': 'cn', 'year': '2024'});
      expect(decodeSpiderCategory('movie').tid, 'movie');
      expect(decodeSpiderCategory('movie').extend, isEmpty);
      expect(decodeSpiderCategory('movie~f~!!!').extend, isEmpty);
    });
  });

  group('vod 映射（仿 catvod_shim）', () {
    test('drama/pageResult', () {
      final page = spiderPageResult('catvod-demo', {
        'list': [
          {
            'vod_id': 'v1',
            'vod_name': '<b>演示剧</b>',
            'vod_pic': 'https://x.com/p.jpg',
            'vod_remarks': '更新至 2 集',
            'vod_class': '电影',
            'vod_content': '<p>简介</p>',
            'vod_score': '8.5',
            'vod_year': '2024',
            'vod_total': 12,
          },
          {'vod_id': '', 'vod_name': '无 id'},
          {'vod_id': 'v2', 'vod_name': ''},
        ],
        'page': 1,
        'pagecount': 3,
        'limit': 20,
      }, 1);
      expect(page.items, hasLength(1));
      final drama = page.items.single;
      expect(drama.id, 'catvod-demo:v1');
      expect(drama.sourceId, 'v1');
      expect(drama.title, '演示剧');
      expect(drama.badge, '更新至 2 集');
      expect(drama.category, '电影');
      expect(drama.description, '简介');
      expect(drama.episodes, 12);
      expect(page.hasMore, isTrue);

      // 无 pagecount 时按条数是否达到 limit 判 hasMore。
      final last = spiderPageResult('s', {
        'list': [
          {'vod_id': 'a', 'vod_name': '甲'},
        ],
        'limit': 20,
      }, 2);
      expect(last.hasMore, isFalse);
      expect(last.page, 2);
    });

    test('categories 含筛选组', () {
      final categories = spiderCategories({
        'class': [
          {'type_id': 'movie', 'type_name': '电影'},
          {'type_id': '', 'type_name': '坏分类'},
        ],
        'filters': {
          'movie': [
            {
              'key': 'area',
              'name': '地区',
              'value': [
                {'n': '全部', 'v': ''},
                {'n': '大陆', 'v': 'cn'},
              ],
            },
          ],
        },
      });
      expect(categories, hasLength(1));
      expect(categories.single.filters.single.key, 'area');
      expect(categories.single.filters.single.values, hasLength(2));

      // filters 的 value 形态异常只丢筛选组，分类本身保留，
      // 否则首页 Hero 的分类回退会被解析抛错整段中断。
      final malformed = spiderCategories({
        'class': [
          {'type_id': 'movie', 'type_name': '电影'},
        ],
        'filters': {
          'movie': [
            {'key': 'area', 'name': '地区', 'value': 'cn'},
          ],
        },
      });
      expect(malformed.single.id, 'movie');
      expect(malformed.single.filters, isEmpty);
    });

    test('detail 多线路与播放 id 编码', () {
      final detail = spiderDetail('catvod-demo', 'v1', {
        'list': [
          {
            'vod_id': 'v1',
            'vod_name': '演示剧',
            'vod_play_from': r'主要线$$$备用线',
            'vod_play_url': r'第1集$play/1#第2集$play/2$$$第1集$play/b1',
          },
        ],
      });
      expect(detail.playLines, hasLength(2));
      expect(detail.episodes, hasLength(2));
      expect(detail.drama.episodes, 2);
      expect(jsonDecode(detail.episodes.first.raw['videoUrl'] as String), {
        'flag': '主要线',
        'id': 'play/1',
      });
      expect(detail.playLines[1].name, '备用线');
      expect(
        () => spiderDetail('s', 'x', {'list': []}),
        throwsA(isA<AndroidSpiderFailure>()),
      );
    });

    test('形态容忍：播放 url 数组、详情线路数组、字段别名', () {
      // playerContent url 数组 [名称, 地址] 取地址元素。
      expect(
        spiderPlaybackTarget({
          'parse': 0,
          'url': ['高清', 'https://cdn.example.com/a.m3u8'],
        }).address,
        'https://cdn.example.com/a.m3u8',
      );
      expect(
        spiderPlaybackTarget({
          'parse': 0,
          'url': ['https://cdn.example.com/b.mp4'],
        }).address,
        'https://cdn.example.com/b.mp4',
      );
      // detail vod_play_from/url 数组形态。
      final detail = spiderDetail('s', 'v1', {
        'list': [
          {
            'vod_id': 'v1',
            'vod_name': '剧',
            'vod_play_from': ['线1', '线2'],
            'vod_play_url': [r'第1集$e1', r'第1集$e9'],
          },
        ],
      });
      expect(detail.playLines, hasLength(2));
      expect(detail.playLines[1].name, '线2');
      // 列表字段别名与分类别名。
      final page = spiderPageResult('s', {
        'list': [
          {'id': 7, 'name': '别名剧', 'pic': 'https://x/y.jpg'},
        ],
      }, 1);
      expect(page.items.single.sourceId, '7');
      expect(page.items.single.title, '别名剧');
      final categories = spiderCategories({
        'class': [
          {'id': 1, 'name': '电影'},
        ],
      });
      expect(categories.single.id, '1');
      expect(categories.single.name, '电影');
    });

    test('playerContent：parse=1 非直链标嗅探、header 透传、values 形态', () {
      expect(
        () => spiderPlayback({'parse': 1, 'url': 'https://x.com/watch/1'}),
        throwsA(isA<AndroidSpiderFailure>()),
      );
      final plan = spiderPlayback({
        'parse': 1,
        'url': 'https://x.com/v.m3u8?token=1',
        'header': {'Referer': 'https://x.com/', 'Cookie': 'a=b'},
      });
      expect(plan.url, 'https://x.com/v.m3u8?token=1');
      expect(plan.headers['Referer'], 'https://x.com/');
      expect(plan.headers['Cookie'], 'a=b');
      final custom = spiderPlayback({
        'parse': 0,
        'url': 'https://x.com/v.m3u8',
        'headers': {'Authorization': 'Bearer t', 'X-Token': 'abc'},
      });
      expect(custom.headers['Authorization'], 'Bearer t');
      expect(custom.headers['X-Token'], 'abc');
      final textHeader = spiderPlayback({
        'parse': 0,
        'url': 'https://x.com/v.m3u8',
        'header': 'Authorization: Bearer t\r\nX-Token: abc',
      });
      expect(textHeader.headers['Authorization'], 'Bearer t');
      expect(textHeader.headers['X-Token'], 'abc');
      final chosen = spiderPlayback({
        'parse': 0,
        'url': {
          'values': [
            {'v': 'https://x.com/1.mp4'},
            {'v': 'https://x.com/2.mp4'},
          ],
          'position': 1,
        },
      });
      expect(chosen.url, 'https://x.com/2.mp4');
      expect(
        () => spiderPlayback({'parse': 0, 'msg': '无源'}),
        throwsA(
          isA<AndroidSpiderFailure>().having(
            (failure) => failure.message,
            'message',
            '无源',
          ),
        ),
      );
      // drm clearkey（红果系）：密钥转 decryptionKey hex、UA 透传、
      // 加密直链不标嗅探。
      final drmPlan = spiderPlayback({
        'parse': 0,
        'url': 'https://cdn.example.com/video/tos/cn/x/?mime_type=video_mp4',
        'header': {'User-Agent': 'com.phoenix.read/73732'},
        'drm': {
          'type': 'clearkey',
          'key':
              '{"keys":[{"k":"AAECAwQFBgcICQoLDA0ODw","kid":"AAECAwQFBgcICQoLDA0ODw","kty":"oct"}],"type":"temporary"}',
        },
      });
      expect(drmPlan.decryptionKey, '000102030405060708090a0b0c0d0e0f');
      expect(drmPlan.headers['User-Agent'], 'com.phoenix.read/73732');
    });

    test('网页嗅探提取：直链判定、HTML 提取、iframe 递归', () async {
      expect(isSniffMediaUrl('https://x.com/v.m3u8?t=1'), isTrue);
      expect(isSniffMediaUrl('https://x.com/watch/1'), isFalse);
      expect(isSniffMediaUrl('https://x.com/seg1.ts'), isFalse);
      expect(
        extractSniffMediaUrls(
          r'var u="https:\/\/cdn.x.com\/v.m3u8?k=1";'
              '<img src="https://x.com/a.jpg">',
          'https://x.com/watch/1',
        ),
        ['https://cdn.x.com/v.m3u8?k=1'],
      );
      final pages = {
        'https://x.com/watch/1': '<iframe src="/player?id=1"></iframe>',
        'https://x.com/player?id=1': 'source:"https://cdn.x.com/movie.mp4"',
      };
      expect(
        await sniffMediaUrl(
          'https://x.com/watch/1',
          const {},
          android: false,
          pageFetcher: (url, headers) async => pages[url],
        ),
        'https://cdn.x.com/movie.mp4',
      );
      expect(
        await sniffMediaUrl(
          'https://x.com/watch/2',
          const {},
          android: false,
          pageFetcher: (url, headers) async => '<html>无播放器</html>',
        ),
        isNull,
      );
    });
    // 309 路A：Windows 混合分隔符曾让 prune 全路径全等比对
    // 对不上、已装 py 站源被整批删光。以下纯函数用例在
    // Linux 上以 Windows 形态路径字符串跑，不依赖宿主平台。
    test('脚本文件名提取认两种分隔符（混合/尾分隔符）', () {
      expect(
        androidSpiderScriptBaseName(
          r'C:\Users\Jordan\support\android-spiders/catvod-demo-abc.py',
        ),
        'catvod-demo-abc.py',
      );
      expect(
        androidSpiderScriptBaseName(
          r'C:\Users\Jordan\support\android-spiders\catvod-demo-abc.py',
        ),
        'catvod-demo-abc.py',
      );
      expect(
        androidSpiderScriptBaseName('/data/support/android-spiders/a.py'),
        'a.py',
      );
      expect(
        androidSpiderScriptBaseName(r'C:\support\android-spiders\'),
        'android-spiders',
      );
      expect(androidSpiderScriptBaseName(''), '');
    });

    test('旧混合分隔符 scriptPath 记录规范化（fromJson/load）', () {
      // 旧版手拼 '/' 的 Windows 记录：统一反斜杠。
      expect(
        normalizeAndroidSpiderScriptPath(
          r'C:\Users\Jordan\support\android-spiders/catvod-demo-abc.py',
        ),
        r'C:\Users\Jordan\support\android-spiders\catvod-demo-abc.py',
      );
      // 全正斜杠的 Windows 旧形态同样归一。
      expect(
        normalizeAndroidSpiderScriptPath(
          'C:/Users/Jordan/support/android-spiders/catvod-demo-abc.py',
        ),
        r'C:\Users\Jordan\support\android-spiders\catvod-demo-abc.py',
      );
      // POSIX 路径不被误改、空串保持空。
      expect(
        normalizeAndroidSpiderScriptPath(
          '/data/support/android-spiders/catvod-demo-abc.py',
        ),
        '/data/support/android-spiders/catvod-demo-abc.py',
      );
      expect(normalizeAndroidSpiderScriptPath(''), '');
      // fromJson（load 入口）即规范化，内存记录直接可用。
      final site = AndroidSpiderSite.fromJson({
        'id': 'catvod-demo',
        'siteKey': 'demo',
        'name': '演示站',
        'kind': 'python',
        'api': 'https://x.com/spider.py',
        'scriptPath':
            r'C:\Users\Jordan\support\android-spiders/catvod-demo-abc.py',
      });
      expect(
        site.scriptPath,
        r'C:\Users\Jordan\support\android-spiders\catvod-demo-abc.py',
      );
    });

    test('prune 只删无人引用 .py：混合分隔符/大小写/.tmp 保留', () {
      const referenced = [
        // 旧记录混合分隔符形态。
        r'C:\Users\Jordan\support\android-spiders/catvod-demo-abc.py',
      ];
      // list() 给出的反斜杠路径与旧记录对得上，不删（根因用例）。
      expect(
        shouldPruneAndroidSpiderScriptFile(
          r'C:\Users\Jordan\support\android-spiders\catvod-demo-abc.py',
          referenced,
        ),
        isFalse,
      );
      // Windows 文件系统大小写不敏感：大小写不同仍是同一文件。
      expect(
        shouldPruneAndroidSpiderScriptFile(
          r'C:\Users\Jordan\support\android-spiders\CATVOD-DEMO-ABC.PY',
          referenced,
        ),
        isFalse,
      );
      // 无人引用的 .py（含大写扩展名）回收。
      expect(
        shouldPruneAndroidSpiderScriptFile(
          r'C:\Users\Jordan\support\android-spiders\catvod-orphan-def.py',
          referenced,
        ),
        isTrue,
      );
      expect(
        shouldPruneAndroidSpiderScriptFile(
          r'C:\Users\Jordan\support\android-spiders\catvod-orphan-def.PY',
          const [],
        ),
        isTrue,
      );
      // .tmp 超龄回收防累积、新近保留防误删正在落盘；
      // 其余非 .py（备份等）一律保留。
      for (final name in [
        'catvod-demo-abc.py.123.tmp',
        'catvod-demo-abc.tmp',
        'android-spiders.json.bak',
        'legacy.bin',
        'notes.txt',
      ]) {
        expect(
          shouldPruneAndroidSpiderScriptFile(
            'C:\\Users\\Jordan\\support\\android-spiders\\$name',
            const [],
          ),
          isFalse,
          reason: name,
        );
      }
      final now = DateTime(2026, 12, 23);
      expect(
        shouldPruneAndroidSpiderScriptFile(
          r'C:\Users\Jordan\support\android-spiders\catvod-x.py.1.tmp',
          const [],
          modified: now.subtract(const Duration(days: 8)),
          now: now,
        ),
        isTrue,
        reason: '超龄 tmp 回收',
      );
      expect(
        shouldPruneAndroidSpiderScriptFile(
          r'C:\Users\Jordan\support\android-spiders\catvod-x.py.1.tmp',
          const [],
          modified: now.subtract(const Duration(hours: 1)),
          now: now,
        ),
        isFalse,
        reason: '新近 tmp 保留',
      );
    });
  });

  group('AndroidSpiderService', () {
    late Directory support;
    late List<MethodCall> calls;
    late Map<String, Object?> responses;
    late AndroidSpiderService service;

    setUp(() async {
      support = await Directory.systemTemp.createTemp('android-spiders-');
      calls = [];
      responses = {
        'homeContent': jsonEncode({
          'class': [
            {'type_id': 'movie', 'type_name': '电影'},
          ],
          'list': [
            {'vod_id': 'h1', 'vod_name': '首页剧'},
          ],
        }),
        'homeVideoContent': jsonEncode({
          'list': [
            {'vod_id': 'r1', 'vod_name': '推荐剧'},
          ],
        }),
        'categoryContent': jsonEncode({
          'list': [
            {'vod_id': 'c1', 'vod_name': '分类剧'},
          ],
          'page': 1,
          'pagecount': 1,
        }),
        'searchContent': jsonEncode({
          'list': [
            {'vod_id': 's1', 'vod_name': '搜索剧'},
          ],
        }),
        'detailContent': jsonEncode({
          'list': [
            {
              'vod_id': 'c1',
              'vod_name': '分类剧',
              'vod_play_from': '线1',
              'vod_play_url': r'第1集$play/1',
            },
          ],
        }),
        'playerContent': jsonEncode({
          'parse': 0,
          'url': 'https://x.com/v.m3u8',
          'header': {'Referer': 'https://x.com/'},
        }),
      };
      const channel = MethodChannel(androidSpiderChannelName);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            if (call.method == 'validate') return true;
            final args = Map<Object?, Object?>.from(call.arguments as Map);
            return responses[args['method']];
          });
      service = AndroidSpiderService(
        channel: channel,
        android: true,
        downloader: (url, maxBytes) async {
          if (url.endsWith('.py')) return utf8.encode('# spider');
          if (url.endsWith('config.json')) {
            return utf8.encode(
              jsonEncode({
                // 顶层 wallpaper/danmaku/spider 指向旧本地代理：
                // 不读取、不崩，站点照常刷新。
                'wallpaper': 'http://127.0.0.1:1234/proxy?do=wallpaper',
                'danmaku': 'http://127.0.0.1:1234/proxy?do=danmaku',
                'spider': 'https://x.com/spider.bin;abc',
                'sites': [
                  {
                    'key': 'demo',
                    'name': '演示站新版',
                    'type': 3,
                    'api': 'https://x.com/spider.py',
                    'ext': {'token': 'new'},
                    'searchable': 1,
                  },
                ],
              }),
            );
          }
          throw StateError('unexpected $url');
        },
      );
      await service.load(support);
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel(androidSpiderChannelName),
            null,
          );
      await support.delete(recursive: true);
    });

    Map<String, dynamic> pythonRaw() => {
      'key': 'demo',
      'name': '演示站',
      'type': 3,
      'api': 'https://x.com/spider.py',
      'ext': {'token': 'old'},
      'searchable': 1,
      'configUrl': 'https://x.com/config.json',
    };

    Map<String, dynamic> javaRaw() => {
      'key': 'demo',
      'name': '演示站',
      'type': 3,
      'api': 'csp_Demo',
      'configUrl': 'https://x.com/config.json',
    };

    test('prepare→install→内容调用→刷新→卸载全链', () async {
      final module = await service.prepare(pythonRaw());
      expect(module.token, startsWith('android-spider:catvod-demo:'));
      expect(module.runtime, androidSpiderPythonRuntime);
      expect(module.description, contains('仅装信任来源'));
      expect(module.installed, isFalse);
      // validate 后台异步，契约 args。
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final validate = calls.singleWhere((call) => call.method == 'validate');
      final validateArgs = Map<Object?, Object?>.from(
        validate.arguments as Map,
      );
      expect(validateArgs['kind'], 'python');
      expect(validateArgs['siteId'], 'catvod-demo');
      expect(validateArgs['scriptPath'], endsWith('.py'));
      expect(validateArgs.containsKey('className'), isFalse);
      expect(validateArgs['ext'], '{"token":"old"}');

      final id = await service.install(module.token);
      expect(id, 'catvod-demo');
      expect(service.isAndroidSource(id), isTrue);
      expect(service.sites.single.pagedSearch, isTrue);
      expect(service.sites.single.recommends, isTrue);
      expect(service.modules.single.runtime, androidSpiderPythonRuntime);
      expect(File('${support.path}/android-spiders.json').existsSync(), isTrue);

      final categories = await service.categories(id);
      expect(categories.first.id, '');
      expect(categories[1].name, '电影');

      final encoded = base64Url
          .encode(utf8.encode(jsonEncode({'area': 'cn'})))
          .replaceAll('=', '');
      final catalog = await service.catalog(id, category: 'movie~f~$encoded');
      expect(catalog.items.single.title, '分类剧');
      final categoryCall = calls.lastWhere(
        (call) => (call.arguments as Map)['method'] == 'categoryContent',
      );
      expect((categoryCall.arguments as Map)['args'], [
        'movie',
        '1',
        true,
        {'area': 'cn'},
      ]);

      final search = await service.catalog(id, query: '演示');
      expect(search.items.single.title, '搜索剧');
      expect(await service.suggestions(id, '演示'), ['搜索剧']);

      final recommendations = await service.recommendations(id);
      expect(recommendations.items.single.title, '推荐剧');
      expect((await service.recommendations(id, more: true)).items, isEmpty);

      final detail = await service.detail(catalog.items.single);
      final plan = await service.resolve(detail.drama, detail.episodes.single);
      expect(plan.url, 'https://x.com/v.m3u8');
      expect(plan.headers['Referer'], 'https://x.com/');
      final playerCall = calls.lastWhere(
        (call) => (call.arguments as Map)['method'] == 'playerContent',
      );
      expect((playerCall.arguments as Map)['args'], ['线1', 'play/1', []]);

      // 刷新：订阅配置 ext/name 变化 → updated。
      final refreshed = await service.refresh(force: true);
      expect(refreshed.single['updated'], isTrue);
      expect(service.installed.single.name, '演示站新版');
      expect(service.installed.single.ext, {'token': 'new'});
      // 节流：非 force 立即再刷跳过。
      final throttled = await service.refresh();
      expect(throttled.single['skipped'], isTrue);

      final scriptPath = service.installed.single.scriptPath;
      await service.uninstall(id);
      expect(service.isAndroidSource(id), isFalse);
      expect(File(scriptPath).existsSync(), isFalse);
    });

    test('同一爬虫实例调用串行、同参在途去重、不同站可并行', () async {
      // 通道按站记并发峰值并延迟返回，模拟慢爬虫。
      final runningBySite = <String, int>{};
      final peakBySite = <String, int>{};
      var runningTotal = 0;
      var peakTotal = 0;
      var playerCalls = 0;
      const channel = MethodChannel(androidSpiderChannelName);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'validate') return true;
            final args = Map<Object?, Object?>.from(call.arguments as Map);
            final siteId = '${args['siteId']}';
            if (args['method'] == 'playerContent') playerCalls++;
            runningBySite[siteId] = (runningBySite[siteId] ?? 0) + 1;
            runningTotal++;
            peakBySite[siteId] =
                peakBySite[siteId] == null ||
                    runningBySite[siteId]! > peakBySite[siteId]!
                ? runningBySite[siteId]!
                : peakBySite[siteId]!;
            if (runningTotal > peakTotal) peakTotal = runningTotal;
            await Future<void>.delayed(const Duration(milliseconds: 60));
            runningBySite[siteId] = runningBySite[siteId]! - 1;
            runningTotal--;
            return switch (args['method']) {
              'detailContent' => jsonEncode({
                'list': [
                  {
                    'vod_id': 'c1',
                    'vod_name': '分类剧',
                    'vod_play_from': '线1',
                    'vod_play_url': r'第1集$play/1#第2集$play/2',
                  },
                ],
              }),
              'playerContent' => jsonEncode({
                'parse': 0,
                'url': 'https://x.com/v.m3u8',
              }),
              _ => jsonEncode({'list': [], 'class': []}),
            };
          });
      final module = await service.prepare(pythonRaw());
      final id = await service.install(module.token);
      final module2 = await service.prepare({
        ...pythonRaw(),
        'key': 'demo2',
        'name': '演示站二',
      });
      final id2 = await service.install(module2.token);

      final drama = Drama(id: 'x', source: id, sourceId: 'c1', title: '分类剧');
      final detail = await service.detail(drama);
      // 同站三路并发：详情 + 两集取链，实例内必须逐个跑。
      await Future.wait([
        service.detail(drama),
        service.resolve(detail.drama, detail.episodes[0]),
        service.resolve(detail.drama, detail.episodes[1]),
      ]);
      expect(peakBySite[id], 1);
      // 同集同参并发两次只进实例一次（预载在途切集场景）。
      playerCalls = 0;
      await Future.wait([
        service.resolve(detail.drama, detail.episodes[0]),
        service.resolve(detail.drama, detail.episodes[0]),
      ]);
      expect(playerCalls, 1);
      // 不同站可并行，不被串行队列互相堵住。
      peakTotal = 0;
      final drama2 = Drama(id: 'y', source: id2, sourceId: 'c1', title: '剧');
      await Future.wait([service.detail(drama), service.detail(drama2)]);
      expect(peakTotal, 2);
      expect(peakBySite[id2], 1);
    });

    test('切集优先于排队预载：预载取消让路、同集共享在途', () async {
      final playerOrder = <String>[];
      final gates = <String, Completer<void>>{};
      const channel = MethodChannel(androidSpiderChannelName);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'validate') return true;
            final args = Map<Object?, Object?>.from(call.arguments as Map);
            if (args['method'] == 'detailContent') {
              return jsonEncode({
                'list': [
                  {
                    'vod_id': 'c1',
                    'vod_name': '分类剧',
                    'vod_play_from': '线1',
                    'vod_play_url': r'第1集$play/1#第2集$play/2#第3集$play/3',
                  },
                ],
              });
            }
            final playId = '${(args['args'] as List)[1]}';
            playerOrder.add(playId);
            final gate = gates[playId];
            if (gate != null) await gate.future;
            return jsonEncode({
              'parse': 0,
              'url': 'https://x.com/$playId.m3u8',
            });
          });
      final module = await service.prepare(pythonRaw());
      final id = await service.install(module.token);
      final drama = Drama(id: 'x', source: id, sourceId: 'c1', title: '分类剧');
      final detail = await service.detail(drama);

      // resolve 进实例前要 await 脚本文件存在性检查（真实文件
      // IO），pumpEventQueue 只排空微任务/定时器，CI 负载下
      // IO 完成可能晚于它，断言时调用还没进通道（2026-12-19
      // 定时构建 shard 1 偶发 playerOrder 为空即此因）。有界
      // 轮询等到进实例为止，超时仍按原断言报出实际顺序。
      Future<void> waitPlayerOrder(List<String> expected) async {
        for (var i = 0; i < 500; i++) {
          if (playerOrder.join(',') == expected.join(',')) return;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(playerOrder, expected);
      }

      // 当前集解析占着实例，下一集预载排队；用户切到第 3 集：
      // 排队预载被取消让路，第 3 集紧随当前集跑，不等预载。
      gates['play/1'] = Completer<void>();
      final current = service.resolve(detail.drama, detail.episodes[0]);
      await waitPlayerOrder(['play/1']);
      final preload = service.resolve(
        detail.drama,
        detail.episodes[1],
        preload: true,
      );
      final preloadExpectation = expectLater(
        preload,
        throwsA(
          isA<AndroidSpiderFailure>().having(
            (failure) => failure.message,
            'message',
            contains('让路'),
          ),
        ),
      );
      final switched = service.resolve(detail.drama, detail.episodes[2]);
      await pumpEventQueue();
      expect(playerOrder, ['play/1']); // 排队中，未进实例
      gates['play/1']!.complete();
      await Future.wait([current, switched]);
      await preloadExpectation;
      // 预载的第 2 集从未进实例。
      expect(playerOrder, ['play/1', 'play/3']);

      // 切到正在预载的同一集：共享在途结果，只进实例一次，
      // 不取消后重跑。
      playerOrder.clear();
      gates['play/2'] = Completer<void>();
      final warming = service.resolve(
        detail.drama,
        detail.episodes[1],
        preload: true,
      );
      await waitPlayerOrder(['play/2']);
      final sameEpisode = service.resolve(detail.drama, detail.episodes[1]);
      await pumpEventQueue();
      expect(playerOrder, ['play/2']);
      gates['play/2']!.complete();
      final plans = await Future.wait([warming, sameEpisode]);
      expect(plans[0].url, plans[1].url);
      expect(playerOrder, ['play/2']);
    });

    test('回环旧令牌地址 prepare/刷新自愈，落盘不带令牌', () async {
      // 模拟重启后：记录/config 里的回环地址带旧进程令牌与
      // 旧顺延端口，服务端只认本进程令牌（旧令牌即 403）。
      final requested = <String>[];
      final healed = AndroidSpiderService(
        channel: const MethodChannel(androidSpiderChannelName),
        android: true,
        downloader: (url, maxBytes) async {
          requested.add(url);
          final uri = Uri.parse(url);
          if (uri.queryParameters['token'] != localLoopbackToken ||
              uri.port != localLoopbackPort) {
            throw const AndroidSpiderFailure('下载失败（HTTP 403）');
          }
          if (url.contains('/local/config.json')) {
            return utf8.encode(
              jsonEncode({
                'sites': [
                  {
                    'key': 'local-demo',
                    'name': '本地站新版',
                    'type': 3,
                    'api': './py/demo.py?token=$localLoopbackToken',
                    'searchable': 1,
                  },
                ],
              }),
            );
          }
          return utf8.encode('# spider v2');
        },
      );
      await healed.load(support);
      final module = await healed.prepare({
        'key': 'local-demo',
        'name': '本地站',
        'type': 3,
        'api': 'http://127.0.0.1:9985/local/py/demo.py?token=oldtoken',
        'configUrl': 'http://127.0.0.1:9985/local/config.json?token=oldtoken',
        'searchable': 1,
      });
      final id = await healed.install(module.token);
      expect(healed.isAndroidSource(id), isTrue);
      // 落盘记录去掉令牌、端口归一，不留过期凭据。
      expect(
        healed.installed.single.api,
        'http://127.0.0.1:9979/local/py/demo.py',
      );
      expect(healed.installed.single.configUrl, localConfigUrl);
      final record = File(
        '${support.path}/android-spiders.json',
      ).readAsStringSync();
      expect(record.contains('oldtoken'), isFalse);
      expect(record.contains(localLoopbackToken), isFalse);
      // 刷新：旧记录 configUrl 无令牌，改写后拉配置+脚本成功。
      final refreshed = await healed.refresh(force: true);
      expect(refreshed.single['error'], isNull);
      expect(healed.installed.single.name, '本地站新版');
      expect(requested.every((url) => !url.contains('oldtoken')), isTrue);
    });

    test('本地脚本编辑后重载取新内容，静默刷新不吃节流', () async {
      var version = 1;
      final local = AndroidSpiderService(
        channel: const MethodChannel(androidSpiderChannelName),
        android: true,
        desktop: false,
        downloader: (url, maxBytes) async {
          if (url.contains('/local/config.json')) {
            return utf8.encode(
              jsonEncode({
                'sites': [
                  {
                    'key': 'local-demo',
                    'name': '本地站',
                    'type': 3,
                    'api': './py/demo.py?token=<redacted>',
                    'searchable': 1,
                  },
                ],
              }),
            );
          }
          return utf8.encode('# spider v$version');
        },
      );
      await local.load(support);
      Map<String, dynamic> raw() => {
        'key': 'local-demo',
        'name': '本地站',
        'type': 3,
        'api': 'http://127.0.0.1:9979/local/py/demo.py',
        'configUrl': localConfigUrl,
        'searchable': 1,
      };
      await local.install((await local.prepare(raw())).token);
      expect(
        File(local.installed.single.scriptPath).readAsStringSync(),
        contains('v1'),
      );
      // 编辑本地文件后重载（prepare 同 api）：不命中脚本缓存。
      version = 2;
      await local.install((await local.prepare(raw())).token);
      expect(
        File(local.installed.single.scriptPath).readAsStringSync(),
        contains('v2'),
      );
      // 再编辑后静默刷新（force=false）：本地站绕过 24 小时
      // 节流，不因刚重载重置 updatedAt 被跳过。
      version = 3;
      final refreshed = await local.refresh();
      expect(refreshed.single['skipped'], isNull);
      expect(refreshed.single['error'], isNull);
      expect(
        File(local.installed.single.scriptPath).readAsStringSync(),
        contains('v3'),
      );
    });

    test('远程脚本缓存命中不重下载，也不重置刷新节流', () async {
      var scriptDownloads = 0;
      final remote = AndroidSpiderService(
        channel: const MethodChannel(androidSpiderChannelName),
        android: true,
        desktop: false,
        downloader: (url, maxBytes) async {
          if (url.endsWith('config.json')) {
            return utf8.encode(
              jsonEncode({
                'sites': [
                  {
                    'key': 'demo',
                    'name': '演示站',
                    'type': 3,
                    'api': 'https://x.com/spider.py',
                    'searchable': 1,
                  },
                ],
              }),
            );
          }
          scriptDownloads++;
          return utf8.encode('# spider');
        },
      );
      // 预置已装记录：updatedAt 已过期、脚本文件在。
      final script = File('${support.path}/android-spiders/demo.py');
      script.parent.createSync(recursive: true);
      script.writeAsStringSync('# spider');
      File('${support.path}/android-spiders.json').writeAsStringSync(
        jsonEncode({
          'sites': [
            {
              'id': 'catvod-demo',
              'siteKey': 'demo',
              'name': '演示站',
              'kind': 'python',
              'api': 'https://x.com/spider.py',
              'searchable': 1,
              'scriptPath': script.path,
              'configUrl': 'https://x.com/config.json',
              'updatedAt': '2000-01-01T00:00:00.000Z',
            },
          ],
        }),
      );
      await remote.load(support);
      await remote.install((await remote.prepare(pythonRaw())).token);
      // 缓存命中：没重下载脚本。
      expect(scriptDownloads, 0);
      // 节流戳保留旧值：非 force 刷新照常检查，不被重载推迟。
      final refreshed = await remote.refresh();
      expect(refreshed.single['skipped'], isNull);
      expect(refreshed.single['error'], isNull);
      expect(scriptDownloads, 1);
    });

    test('推荐为空回退首个分类（贝乐虎 home 只给分类）', () async {
      final module = await service.prepare(pythonRaw());
      final id = await service.install(module.token);
      responses['homeVideoContent'] = jsonEncode({'list': const []});
      responses['homeContent'] = jsonEncode({
        'class': [
          {'type_id': 'song', 'type_name': '儿歌'},
        ],
        'list': const [],
      });
      responses['categoryContent'] = jsonEncode({
        'list': [
          {'vod_id': 'k1', 'vod_name': '儿歌剧', 'vod_pic': 'https://x.com/k.jpg'},
        ],
        'page': 1,
        'pagecount': 1,
      });
      final recommendations = await service.recommendations(id);
      expect(recommendations.items.single.title, '儿歌剧');
      final categoryCall = calls.lastWhere(
        (call) => (call.arguments as Map)['method'] == 'categoryContent',
      );
      expect((categoryCall.arguments as Map)['args'], [
        'song',
        '1',
        true,
        <String, String>{},
      ]);
    });

    test('Python 站点 prepare/install 与脚本落盘', () async {
      final module = await service.prepare({
        'key': 'py',
        'name': 'Py站',
        'type': 3,
        'api': 'https://x.com/spider.py',
      });
      expect(module.runtime, androidSpiderPythonRuntime);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final validate = calls.singleWhere((call) => call.method == 'validate');
      final args = Map<Object?, Object?>.from(validate.arguments as Map);
      expect(args['kind'], 'python');
      expect(args['scriptPath'], endsWith('.py'));
      await service.install(module.token);
      expect(service.sites.single.pagedSearch, isTrue);
    });

    test('Python 脚本文件缺失自动重下载', () async {
      final module = await service.prepare({
        'key': 'py',
        'name': 'Py站',
        'type': 3,
        'api': 'https://x.com/spider.py',
      });
      final id = await service.install(module.token);
      final script = File(service.installed.single.scriptPath);
      expect(script.existsSync(), isTrue);
      await script.delete();
      final page = await service.catalog(id, category: 'movie');
      expect(page.items.single.title, '分类剧');
      expect(File(service.installed.single.scriptPath).existsSync(), isTrue);
    });

    test('resolve parse=1 走网页嗅探出直链', () async {
      final module = await service.prepare({
        'key': 'py',
        'name': 'Py站',
        'type': 3,
        'api': 'https://x.com/spider.py',
      });
      final id = await service.install(module.token);
      responses['playerContent'] = jsonEncode({
        'parse': 1,
        'url': 'https://x.com/watch/1',
        'header': {'Cookie': 'a=b'},
      });
      final sniffing = AndroidSpiderService(
        channel: const MethodChannel(androidSpiderChannelName),
        android: true,
        sniffer: (url, headers) async => 'https://cdn.x.com/v.m3u8',
      );
      await sniffing.load(support);
      final plan = await sniffing.resolve(
        Drama(id: '$id:c1', source: id, sourceId: 'c1', title: '分类剧'),
        Episode({
          'videoUrl': jsonEncode({'flag': '线1', 'id': 'play/1'}),
        }, 1),
      );
      expect(plan.url, 'https://cdn.x.com/v.m3u8');
      expect(plan.headers['Referer'], 'https://x.com/watch/1');
      expect(plan.headers['Cookie'], 'a=b');
    });

    test('Java（csp_）已不支持，安卓也明确报错不下载', () async {
      await expectLater(
        service.prepare(javaRaw()),
        throwsA(
          isA<AndroidSpiderFailure>().having(
            (failure) => failure.message,
            'message',
            contains('已不支持'),
          ),
        ),
      );
      expect(service.installed, isEmpty);
      expect(calls, isEmpty);
    });

    test('iOS（非安卓非桌面）prepare Python 说明跳过', () async {
      final ios = AndroidSpiderService(android: false, desktop: false);
      await ios.load(support);
      await expectLater(
        ios.prepare(pythonRaw()),
        throwsA(
          isA<AndroidSpiderFailure>().having(
            (failure) => failure.message,
            'message',
            contains('本机不支持 Python'),
          ),
        ),
      );
    });

    test('安卓+显式 desktop:true prepare 走安卓通道不查桌面运行时', () async {
      final both = AndroidSpiderService(
        channel: const MethodChannel(androidSpiderChannelName),
        android: true,
        desktop: true,
        downloader: (url, maxBytes) async => utf8.encode('# spider'),
      );
      await both.load(support);
      // 不因桌面运行时缺失报错：安卓执行路径不查桌面宿主。
      final module = await both.prepare(pythonRaw());
      expect(module.id, isNotEmpty);
      expect(both.isDesktop, isTrue);
    });

    test('clear 删除记录与文件', () async {
      final module = await service.prepare(pythonRaw());
      await service.install(module.token);
      await service.clear();
      expect(service.installed, isEmpty);
      expect(
        File('${support.path}/android-spiders.json').existsSync(),
        isFalse,
      );
      expect(
        Directory('${support.path}/android-spiders').existsSync(),
        isFalse,
      );
    });

    test('批量并发 prepare，install 串行落盘', () async {
      var downloads = 0;
      final batch = AndroidSpiderService(
        channel: const MethodChannel(androidSpiderChannelName),
        android: true,
        downloader: (url, maxBytes) async {
          downloads++;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return utf8.encode('# spider');
        },
      );
      await batch.load(support);
      Map<String, dynamic> raw(int i) => {
        ...pythonRaw(),
        'key': 'demo$i',
        'name': '演示站$i',
        'api': 'https://x.com/spider$i.py',
      };
      final modules = await Future.wait([
        for (var i = 0; i < 10; i++) batch.prepare(raw(i)),
      ]);
      expect(downloads, 10);
      final ids = await Future.wait([
        for (final module in modules) batch.install(module.token),
      ]);
      expect(ids.toSet().length, 10);
      expect(batch.installed.length, 10);
    });

    test('同一站点并发 prepare 两次 token 不互覆', () async {
      final modules = await Future.wait([
        service.prepare(pythonRaw()),
        service.prepare(pythonRaw()),
      ]);
      expect(modules[0].token, isNot(modules[1].token));
      // 两次 install 都应成功（同 id 覆盖），不报「安装已过期」。
      expect(await service.install(modules[0].token), 'catvod-demo');
      expect(await service.install(modules[1].token), 'catvod-demo');
      expect(service.installed.length, 1);
    });

    test('Python validate 失败标记安装不拒装', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel(androidSpiderChannelName),
            (call) async {
              if (call.method == 'validate') {
                throw PlatformException(
                  code: 'spider_invalid',
                  message: 'Python 脚本语法错误',
                );
              }
              return jsonEncode({'list': []});
            },
          );
      // 校验后台异步（对齐 FongMi 懒加载）：prepare 下载即返回不拒装，
      // 校验失败标记异步回填，点开时真加载重试。
      final module = await service.prepare(pythonRaw());
      expect(await service.install(module.token), 'catvod-demo');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(service.installed.single.failure, contains('语法错误'));
    });

    test('旧版 Java 站点记录 load 时滤掉，prune 只删 .py', () async {
      final dir = Directory('${support.path}/android-spiders');
      await dir.create(recursive: true);
      final legacy = File('${dir.path}/legacy.bin');
      await legacy.writeAsString('legacy');
      final orphan = File('${dir.path}/catvod-orphan-abc.py');
      await orphan.writeAsString('# orphan');
      final temporary = File('${dir.path}/catvod-demo-def.py.123.tmp');
      await temporary.writeAsString('# tmp');
      await File('${support.path}/android-spiders.json').writeAsString(
        jsonEncode({
          'sites': [
            {
              'id': 'catvod-old',
              'siteKey': 'old',
              'name': '旧站',
              'kind': 'java',
              'api': 'csp_Old',
            },
          ],
        }),
      );
      final reloaded = AndroidSpiderService(android: true);
      await reloaded.load(support);
      expect(reloaded.installed, isEmpty);
      // 309 路A：prune 只删无人引用 .py，非 .py（.bin/.tmp）保留。
      expect(orphan.existsSync(), isFalse);
      expect(legacy.existsSync(), isTrue);
      expect(temporary.existsSync(), isTrue);
    });

    test('prune 保留已装引用脚本与 .tmp，只删孤儿 .py', () async {
      final dir = Directory('${support.path}/android-spiders');
      await dir.create(recursive: true);
      final kept = File('${dir.path}/catvod-demo-abc.py');
      await kept.writeAsString('# spider');
      final orphan = File('${dir.path}/catvod-orphan-def.py');
      await orphan.writeAsString('# orphan');
      final temporary = File('${dir.path}/catvod-demo-abc.py.123.tmp');
      await temporary.writeAsString('# tmp');
      await File('${support.path}/android-spiders.json').writeAsString(
        jsonEncode({
          'sites': [
            {
              'id': 'catvod-demo',
              'siteKey': 'demo',
              'name': '演示站',
              'kind': 'python',
              'api': 'https://x.com/spider.py',
              'scriptPath': kept.path,
            },
          ],
        }),
      );
      final reloaded = AndroidSpiderService(android: true);
      await reloaded.load(support);
      // 卸载不存在的 id 也走 save+prune，触发回收判定。
      await reloaded.uninstall('catvod-nonexistent');
      expect(kept.existsSync(), isTrue);
      expect(temporary.existsSync(), isTrue);
      expect(orphan.existsSync(), isFalse);
      expect(reloaded.installed.single.scriptPath, kept.path);
    });

    test('持久化重载', () async {
      final module = await service.prepare(pythonRaw());
      await service.install(module.token);
      final reloaded = AndroidSpiderService(android: true);
      await reloaded.load(support);
      expect(reloaded.isAndroidSource('catvod-demo'), isTrue);
      expect(reloaded.installed.single.scriptPath, endsWith('.py'));
    });
  });

  test('Drama 构造 sanity（badge 承载 vod_remarks）', () {
    const drama = Drama(
      id: 's:1',
      source: 's',
      sourceId: '1',
      title: '剧',
      badge: '更新至 2 集',
    );
    expect(drama.badge, '更新至 2 集');
  });
}
