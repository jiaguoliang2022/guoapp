import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/core_bridge.dart';
import 'package:duanju_app/local_profiles.dart';
import 'package:duanju_app/models.dart';
import 'package:duanju_app/ranking_models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fakes.dart';
import 'support/source_fixture.dart';

List<Future<Object?> Function()> _requests(
  NativeRepository repository,
  Drama drama,
) {
  final episode = Episode({'id': '1'}, 1);
  return [
    () => repository.catalog(drama.source),
    () => repository.cached(drama.source),
    () => repository.categories(drama.source),
    () => repository.detail(drama),
    () => repository.cover(drama),
    () => repository.resolve(drama, episode),
    () => repository.enqueueDownloads(DramaDetail(drama, [episode]), [episode]),
    () => repository.localPlayback(drama, episode),
  ];
}

Matcher _failure(Object message) => throwsA(
  isA<AppFailure>().having((failure) => failure.message, 'message', message),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('native rate limits retain the retry instant and error details', () {
    final failure = AppFailure.fromNative({
      'ok': false,
      'error': '站源限流',
      'code': 'source_blocked',
      'retryAt': '2026-12-01T08:00:01.123456789+08:00',
    });
    expect(failure.message, '站源限流');
    expect(failure.code, 'source_blocked');
    expect(failure.retryAt, DateTime.utc(2026, 12, 1, 0, 0, 1, 123, 456));
    for (final response in <Map<String, dynamic>>[
      {'error': '旧版核心错误'},
      {'retryAt': 'invalid'},
    ]) {
      expect(AppFailure.fromNative(response).retryAt, isNull);
    }
  });

  test('sources outside this edition never reach the native core', () async {
    final repository = NativeRepository(background: true);
    for (final source in [
      ...SourceSite.allValues
          .where((site) => !SourceSite.isAvailable(site.id))
          .map((site) => site.id),
      'unknown',
    ]) {
      for (final request in _requests(repository, drama('1', source: source))) {
        await expectLater(request(), _failure('当前版本不包含此站源'));
      }
    }
  });

  test('a user without the source or downloads is stopped first', () async {
    final store = await openStore({
      'profiles': jsonEncode([
        LocalProfile(
          id: 'default',
          name: '管理员',
          admin: true,
          salt: '0' * 32,
          pinHash: '1' * 64,
        ).toJson(),
        const LocalProfile(
          id: 'viewer',
          name: '只看红果',
          sources: ['hongguo'],
          download: false,
        ).toJson(),
      ]),
      'activeProfile': 'viewer',
    });
    final repository = NativeRepository()..access = store;
    expect(repository.supportsDownloads, isFalse);

    final denied = drama('2', source: 'huangdou');
    for (final request in _requests(repository, denied)) {
      await expectLater(
        request(),
        _failure(allSourcesEnabled ? '当前用户没有此操作权限' : '当前版本不包含此站源'),
      );
    }
    final allowed = drama('1');
    final episode = Episode({'id': '1'}, 1);
    for (final request in [
      () => repository.enqueueDownloads(DramaDetail(allowed, [episode]), [
        episode,
      ]),
      () => repository.localPlayback(allowed, episode),
    ]) {
      await expectLater(request(), _failure('当前用户没有此操作权限'));
    }
    await expectLater(repository.downloads(), _failure('当前用户仅支持在线观看'));
  });

  test(
    'non-android login source resolve guard category not rewritten',
    () async {
      // 口径以守卫为准（Jordan 2026-12-15 拍板）：需登录源
      // 被守卫拦下时报守卫错误（版本不包含/无权限），catch
      // 的需登录下线提示不得改写。
      final store = await openStore({
        'profiles': jsonEncode([
          LocalProfile(
            id: 'default',
            name: '管理员',
            admin: true,
            salt: '0' * 32,
            pinHash: '1' * 64,
          ).toJson(),
          const LocalProfile(
            id: 'viewer',
            name: '只看红果',
            sources: ['hongguo'],
            download: false,
          ).toJson(),
        ]),
        'activeProfile': 'viewer',
      });
      final calls = <String>[];
      final repository = NativeRepository(
        nativeRequest: (body) async {
          calls.add((jsonDecode(body) as Map)['action'] as String);
          return {'ok': true, 'data': <String, dynamic>{}};
        },
      )..access = store;
      final denied = drama('3', source: 'sorani');
      final episode = Episode({'id': '1'}, 1);
      final guard = allSourcesEnabled ? '当前用户没有此操作权限' : '当前版本不包含此站源';
      await expectLater(repository.resolve(denied, episode), _failure(guard));
      await expectLater(
        repository.resolveOnline(denied, episode),
        _failure(guard),
      );
      // 守卫在 try 外拦截，未真正发到原生核心。
      expect(calls, isEmpty);
    },
  );

  test('identical concurrent catalog reads share one native request', () async {
    var calls = 0;
    final repository = NativeRepository(
      nativeRequest: (body) async {
        calls++;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return {
          'ok': true,
          'data': {'items': <dynamic>[]},
        };
      },
    );
    final pages = await Future.wait([
      repository.catalog('hongguo'),
      repository.catalog('hongguo'),
      repository.catalog('hongguo'),
    ]);
    expect(calls, 1);
    expect(pages, hasLength(3));
  });

  test('non-android source resolve reaches native core normally', () async {
    final actions = <String>[];
    final repository = NativeRepository(
      nativeRequest: (body) async {
        final req = jsonDecode(body) as Map<String, dynamic>;
        actions.add(req['action'] as String);
        return {
          'ok': true,
          'data': {'url': 'https://x.com/v.m3u8'},
        };
      },
    );
    final plan = await repository.resolve(drama('1'), Episode({'id': '1'}, 1));
    expect(plan.url, 'https://x.com/v.m3u8');
    expect(actions, ['resolve']);
  });

  test('后台详情让前台 resolve 且串行限流（PC/Go 站源）', () async {
    final actions = <String>[];
    final gates = <String, Completer<void>>{};
    final repository = NativeRepository(
      nativeRequest: (body) async {
        final req = jsonDecode(body) as Map<String, dynamic>;
        final action = req['action'] as String;
        final id = action == 'detail'
            ? (req['drama'] as Map)['id'] as String
            : action;
        actions.add(id);
        await (gates[id] ??= Completer<void>()).future;
        return {
          'ok': true,
          'data': action == 'resolve'
              ? {'url': 'https://x.com/v.m3u8'}
              : {
                  'drama': {'id': id, 'source': 'hongguo', 'title': id},
                },
        };
      },
    );
    // 前台 resolve 在途时两路后台详情都不准入。
    final resolving = repository.resolve(drama('1'), Episode({'id': '1'}, 1));
    final bg1 = repository.detailBackground(drama('a'));
    final bg2 = repository.detailBackground(drama('b'));
    await pumpEventQueue();
    expect(actions, ['resolve']);
    // resolve 结束只准入一路，第二路串行等待。
    gates['resolve']!.complete();
    await resolving;
    await pumpEventQueue();
    expect(actions, ['resolve', 'hongguo:a']);
    gates['hongguo:a']!.complete();
    await bg1;
    await pumpEventQueue();
    expect(actions, ['resolve', 'hongguo:a', 'hongguo:b']);
    gates['hongguo:b']!.complete();
    await bg2;
  });

  test(
    'android spider source resolve guard still reports permission',
    () async {
      final support = await Directory.systemTemp.createTemp('core-bridge-');
      addTearDown(() => support.delete(recursive: true));
      addTearDown(installSourceFixture);
      await File('${support.path}/android-spiders.json').writeAsString(
        jsonEncode({
          'sites': [
            {
              'id': 'catvod-demo',
              'siteKey': 'demo',
              'name': '演示站',
              'kind': 'python',
              'api': 'https://x.com/spider.py',
            },
          ],
        }),
      );
      final actions = <String>[];
      final repository = NativeRepository(
        background: true,
        nativeRequest: (body) async {
          final req = jsonDecode(body) as Map<String, dynamic>;
          actions.add(req['action'] as String);
          return {
            'ok': true,
            'data': {
              'sources': [
                {'id': 'hongguo', 'name': '红果', 'available': true},
              ],
            },
          };
        },
      );
      await repository.initialize(
        supportDirectory: support,
        cacheDirectory: support,
      );
      final store = await openStore({
        'profiles': jsonEncode([
          LocalProfile(
            id: 'default',
            name: '管理员',
            admin: true,
            salt: '0' * 32,
            pinHash: '1' * 64,
          ).toJson(),
          const LocalProfile(
            id: 'viewer',
            name: '只看红果',
            sources: ['hongguo'],
            download: false,
          ).toJson(),
        ]),
        'activeProfile': 'viewer',
      });
      repository.access = store;
      final denied = drama('4', source: 'catvod-demo');
      final episode = Episode({'id': '1'}, 1);
      await expectLater(
        repository.resolve(denied, episode),
        _failure('当前用户没有此操作权限'),
      );
      await expectLater(
        repository.resolveOnline(denied, episode),
        _failure('当前用户没有此操作权限'),
      );
      // 安卓源守卫在进爬虫/原生核心前拦截。
      expect(actions, ['initialize']);
    },
  );

  test('a locked administrator is stopped before any request', () async {
    final store = await openStore({
      'profiles': jsonEncode([
        LocalProfile(
          id: 'default',
          name: '管理员',
          admin: true,
          salt: '0' * 32,
          pinHash: '1' * 64,
        ).toJson(),
      ]),
    });
    expect(store.locked, isTrue);
    final repository = NativeRepository()..access = store;
    await expectLater(repository.catalog('hongguo'), _failure('请先解锁当前用户'));
  });

  test('a user without browse permission cannot explore or search', () async {
    final store = await openStore({
      'profiles': jsonEncode([
        LocalProfile(
          id: 'default',
          name: '管理员',
          admin: true,
          salt: '0' * 32,
          pinHash: '1' * 64,
        ).toJson(),
        const LocalProfile(
          id: 'child',
          name: '孩子',
          sources: ['hongguo'],
          download: false,
          browse: false,
        ).toJson(),
      ]),
      'activeProfile': 'child',
    });
    final repository = NativeRepository()..access = store;
    expect(await repository.rankingBoards(), isEmpty);
    const board = RankingBoard(id: 'hot', source: 'hongguo', name: '热播榜');
    for (final request in [
      () => repository.catalog('hongguo'),
      () => repository.catalog('hongguo', query: '测试'),
      () => repository.cached('hongguo'),
      () => repository.categories('hongguo'),
      () => repository.recommendations('hongguo', '全部'),
      () => repository.suggestions('hongguo', '测试'),
      () => repository.rankings(board),
    ]) {
      await expectLater(request(), _failure('当前用户没有此操作权限'));
    }
    for (final request in [
      () => repository.sourceAccountCaptcha('sorani'),
      () => repository.sourceAccountLogin('sorani', {'identifier': 'u'}),
      () => repository.sourceAccountLogout('sorani'),
      () => repository.ensureGuestSourceAccount('sorani'),
    ]) {
      await expectLater(request(), _failure('仅管理员可登录或退出站源账号'));
    }
  });

  test(
    'guest auto-login skips captcha when source does not declare slider',
    () async {
      final calls = <Map<String, dynamic>>[];
      const deviceId = '0123456789abcdef0123456789abcdef';
      final repository = NativeRepository(
        nativeRequest: (body) async {
          final req = jsonDecode(body) as Map<String, dynamic>;
          calls.add(req);
          if (req['action'] == 'installId') {
            return {
              'ok': true,
              'data': {'id': deviceId},
            };
          }
          if (req['action'] == 'sourceAccount') {
            final command = req['command'];
            if (command == null) {
              return {
                'ok': true,
                'data': {'loggedIn': false, 'guest': true},
              };
            }
            if (command == 'register') {
              final account = req['account'] as Map<String, dynamic>;
              expect(account['identifier'], deviceId);
              expect(account['password'], deviceId);
              expect(account.containsKey('captchaId'), isFalse);
              return {
                'ok': true,
                'data': {'loggedIn': true, 'guest': true, 'name': '游客'},
              };
            }
          }
          fail('unexpected request: $req');
        },
      );

      final account = await repository.ensureGuestSourceAccount('huangdou');
      expect(account.loggedIn, isTrue);
      expect(account.name, '游客');
      expect(calls.map((c) => '${c['action']}:${c['command'] ?? ''}'), [
        'sourceAccount:',
        'installId:',
        'sourceAccount:register',
      ]);
    },
  );

  test(
    'guest auto-login without captcha falls back to login when account exists',
    () async {
      final commands = <String>[];
      const deviceId = 'fedcba9876543210fedcba9876543210';
      final repository = NativeRepository(
        nativeRequest: (body) async {
          final req = jsonDecode(body) as Map<String, dynamic>;
          if (req['action'] == 'installId') {
            return {
              'ok': true,
              'data': {'id': deviceId},
            };
          }
          if (req['action'] == 'sourceAccount') {
            final command = (req['command'] as String?) ?? '';
            commands.add(command);
            if (command == '') {
              return {
                'ok': true,
                'data': {'loggedIn': false, 'guest': true},
              };
            }
            if (command == 'register') {
              return {'ok': false, 'error': '账号已存在'};
            }
            if (command == 'login') {
              return {
                'ok': true,
                'data': {'loggedIn': true, 'guest': true, 'name': '老设备'},
              };
            }
          }
          fail('unexpected request: $req');
        },
      );

      final account = await repository.ensureGuestSourceAccount('huangdou');
      expect(account.loggedIn, isTrue);
      expect(account.name, '老设备');
      expect(commands, ['', 'register', 'login']);
    },
  );

  test('catalog scopes distinguish page/category/query/lane', () async {
    final sessions = <String>[];
    final repository = NativeRepository(
      nativeRequest: (body) async {
        final req = jsonDecode(body) as Map<String, dynamic>;
        sessions.add(req['session'] as String);
        return {
          'ok': true,
          'data': {'items': <Object?>[], 'page': req['page'] ?? 1},
        };
      },
    );
    // 日历多页多分类、刷一刷三分类续页、搜索不同词：同站并发
    // 必须不同 scope，否则 Go beginRead 会互相取消。
    await repository.catalog('hongguo', page: 1);
    await repository.catalog('hongguo', page: 2);
    await repository.catalog('hongguo', page: 1, category: '真人剧分类');
    await repository.catalog('hongguo', page: 1, category: '漫剧分类');
    await repository.catalog('hongguo', page: 2, category: '真人剧分类');
    await repository.catalog('hongguo', page: 1, query: '总裁');
    await repository.catalog('hongguo', page: 1, query: '重生');
    await repository.catalog('hongguo', page: 1, lane: 'ahead');
    await repository.catalog('hongguo', page: 1, lane: 'behind');
    expect(sessions.toSet(), hasLength(sessions.length));
    // 参数完全相同的重复请求仍同 scope，后发超车先发。
    await repository.catalog('hongguo', page: 1);
    expect(sessions.last, sessions.first);
    // session 必须满足 Go validNativeRead：ASCII 且 ≤128。
    final valid = RegExp(r'^[0-9a-zA-Z\-_: .]{1,128}$');
    for (final session in sessions) {
      expect(valid.hasMatch(session), isTrue, reason: session);
      expect(session, contains(':catalog-hongguo-'));
    }
    // 推荐首批与续批分开，中文 genre 也不进 session 原文。
    sessions.clear();
    await repository.recommendations('hongguo', 'find_drama');
    await repository.recommendations('hongguo', 'find_drama', more: true);
    await repository.recommendations('hongguo', '中文分类');
    expect(sessions.toSet(), hasLength(3));
    for (final session in sessions) {
      expect(valid.hasMatch(session), isTrue, reason: session);
    }
  });
}
