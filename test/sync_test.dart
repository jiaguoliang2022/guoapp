import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/follow_state.dart';
import 'package:duanju_app/local_store.dart';
import 'package:duanju_app/sync/migration.dart';
import 'package:duanju_app/sync/sync_envelope.dart';
import 'package:duanju_app/sync/sync_service.dart';
import 'package:duanju_app/sync/webdav_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

import 'support/fakes.dart';

class _MemoryPasswordStore implements SyncPasswordStore {
  String? value;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String password) async => value = password;

  @override
  Future<void> delete() async => value = null;
}

class _MemoryTransport implements SyncTransport {
  String? content;
  int fetches = 0;
  int stores = 0;
  int _version = 0;
  String? lastIfMatch;
  bool lastCreateOnly = false;

  /// 测试钩子：下一次 store 抛 412 / fetch 挂到取消为止 /
  /// store 挂住等放行（busy 守卫用）。
  bool failNextStorePrecondition = false;
  bool hangFetchUntilCancel = false;
  Completer<void>? storeGate;

  String get _etag => '"v$_version"';

  @override
  Future<SyncRemoteData?> fetch({Future<void>? cancelSignal}) async {
    fetches++;
    if (hangFetchUntilCancel) {
      await cancelSignal;
      throw const SyncCancelled();
    }
    final value = content;
    return value == null ? null : SyncRemoteData(value, etag: _etag);
  }

  @override
  Future<void> store(
    String value, {
    String? ifMatch,
    bool createOnly = false,
    Future<void>? cancelSignal,
  }) async {
    stores++;
    lastIfMatch = ifMatch;
    lastCreateOnly = createOnly;
    if (storeGate case final gate?) await gate.future;
    if (failNextStorePrecondition) {
      failNextStorePrecondition = false;
      throw const SyncPreconditionFailed();
    }
    if (createOnly && content != null) {
      throw const SyncPreconditionFailed();
    }
    if (ifMatch != null && ifMatch != _etag) {
      throw const SyncPreconditionFailed();
    }
    content = value;
    _version++;
  }
}

/// replaceAll 前 N 次抛错：模拟恢复落盘失败，验证回滚。
class _FlakyFiles extends MemoryFiles {
  int failuresLeft = 0;

  @override
  Future<void> replaceAll(Map<String, Object?> files) async {
    if (failuresLeft > 0) {
      failuresLeft--;
      throw const FileSystemException('落盘失败');
    }
    return super.replaceAll(files);
  }
}

SyncEnvelope _envelope(int updatedAt, {String payload = '{}'}) => SyncEnvelope(
  updatedAt: updatedAt,
  deviceId: 'other-device',
  deviceName: '另一台',
  payload: payload,
);

Future<SyncService> _service(
  LocalStore store,
  _MemoryTransport transport,
  _MemoryPasswordStore passwords,
) async {
  final service = SyncService(
    passwordStore: passwords,
    transportFactory: (_, _, _) => transport,
  );
  await service.attach(store, moduleIds: () async => const ['hongguo']);
  await service.saveConfig(
    url: 'https://dav.example.com/dav/',
    username: 'user',
    password: 'secret-pass',
  );
  return service;
}

/// flutter_test 默认 mock HttpClient（恒 400）；WebDAV/迁移测试
/// 要走真实回环 HTTP，放行真实客户端。
class _RealHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = _RealHttpOverrides();

  group('decideSync', () {
    test('no remote uploads', () {
      expect(
        decideSync(baseUpdatedAt: 0, localChanged: false, remote: null),
        SyncDecision.upload,
      );
    });

    test('older cloud never overwrites newer local', () {
      expect(
        decideSync(
          baseUpdatedAt: 2000,
          localChanged: false,
          remote: _envelope(1000),
        ),
        SyncDecision.upload,
      );
      expect(
        decideSync(
          baseUpdatedAt: 2000,
          localChanged: true,
          remote: _envelope(2000),
        ),
        SyncDecision.upload,
      );
    });

    test('newer cloud downloads only when local unchanged', () {
      expect(
        decideSync(
          baseUpdatedAt: 1000,
          localChanged: false,
          remote: _envelope(2000),
        ),
        SyncDecision.download,
      );
      expect(
        decideSync(
          baseUpdatedAt: 1000,
          localChanged: true,
          remote: _envelope(2000),
        ),
        SyncDecision.conflict,
      );
    });

    test('same timestamp different fingerprint is a conflict', () {
      final remote = _envelope(1000, payload: '{"cloud":1}');
      // 基准指纹与云端不同：另一台同毫秒写过，本机也改过=冲突。
      expect(
        decideSync(
          baseUpdatedAt: 1000,
          localChanged: true,
          remote: remote,
          baseHash: syncPayloadHash('{"base":1}'),
          localHash: syncPayloadHash('{"local":1}'),
        ),
        SyncDecision.conflict,
      );
      // 本机没改过：拉云端这份。
      expect(
        decideSync(
          baseUpdatedAt: 1000,
          localChanged: false,
          remote: remote,
          baseHash: syncPayloadHash('{"base":1}'),
          localHash: syncPayloadHash('{"base":1}'),
        ),
        SyncDecision.download,
      );
      // 两边内容已一致：不用再传。
      expect(
        decideSync(
          baseUpdatedAt: 1000,
          localChanged: true,
          remote: remote,
          baseHash: syncPayloadHash('{"base":1}'),
          localHash: remote.fingerprint,
        ),
        SyncDecision.upToDate,
      );
    });

    test('same base and unchanged is up to date', () {
      expect(
        decideSync(
          baseUpdatedAt: 1000,
          localChanged: false,
          remote: _envelope(1000),
        ),
        SyncDecision.upToDate,
      );
    });
  });

  group('envelope', () {
    test('round trips and rejects garbage and future timestamps', () {
      final envelope = _envelope(123456, payload: '{"a":1}');
      final decoded = SyncEnvelope.decode(envelope.encode());
      expect(decoded.updatedAt, 123456);
      expect(decoded.deviceId, 'other-device');
      expect(decoded.payload, '{"a":1}');
      expect(() => SyncEnvelope.decode('not json'), throwsFormatException);
      expect(
        () => SyncEnvelope.decode(
          _envelope(
            DateTime.now().millisecondsSinceEpoch +
                const Duration(days: 30).inMilliseconds,
          ).encode(),
        ),
        throwsFormatException,
      );
    });

    test('payload hash round trips and tampering is rejected', () {
      final envelope = _envelope(123456, payload: '{"a":1}');
      final decoded = SyncEnvelope.decode(envelope.encode());
      expect(decoded.fingerprint, syncPayloadHash('{"a":1}'));
      final tampered = envelope.encode().replaceAll('\\"a\\":1', '\\"a\\":2');
      expect(() => SyncEnvelope.decode(tampered), throwsFormatException);
      // 旧版信封没有指纹字段：现场算，不拒绝。
      final legacy = jsonDecode(envelope.encode()) as Map
        ..remove('payloadHash');
      expect(
        SyncEnvelope.decode(jsonEncode(legacy)).fingerprint,
        syncPayloadHash('{"a":1}'),
      );
    });

    test('empty backup detection', () async {
      final store = await openStore();
      expect(backupPayloadIsEmpty(await store.exportBackup()), isTrue);
      await store.toggleFavorite(drama('1'));
      expect(backupPayloadIsEmpty(await store.exportBackup()), isFalse);
    });
  });

  group('webdav client', () {
    late HttpServer server;
    late Map<String, String> files;
    late List<String> methods;

    setUp(() async {
      files = {};
      methods = [];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        methods.add('${request.method} ${request.uri.path}');
        final auth = request.headers.value(HttpHeaders.authorizationHeader);
        if (auth != 'Basic ${base64Encode(utf8.encode('user:secret-pass'))}') {
          request.response.statusCode = HttpStatus.unauthorized;
          await request.response.close();
          return;
        }
        switch (request.method) {
          case 'GET':
            final content = files[request.uri.path];
            if (content == null) {
              request.response.statusCode = HttpStatus.notFound;
            } else {
              request.response.headers.set(HttpHeaders.etagHeader, '"v1"');
              request.response.write(content);
            }
          case 'PUT':
            final ifMatch = request.headers.value(HttpHeaders.ifMatchHeader);
            if (ifMatch != null && ifMatch != '"v1"') {
              request.response.statusCode = HttpStatus.preconditionFailed;
              break;
            }
            if (request.headers.value(HttpHeaders.ifNoneMatchHeader) == '*' &&
                files.containsKey(request.uri.path)) {
              request.response.statusCode = HttpStatus.preconditionFailed;
              break;
            }
            final parent = path.posix.dirname(request.uri.path);
            if (parent != '/' && !files.containsKey('$parent/')) {
              request.response.statusCode = HttpStatus.conflict;
              break;
            }
            files[request.uri.path] = await utf8.decodeStream(request);
            request.response.statusCode = HttpStatus.created;
          case 'MKCOL':
            files[request.uri.path] = '';
            request.response.statusCode = HttpStatus.created;
          default:
            request.response.statusCode = HttpStatus.methodNotAllowed;
        }
        await request.response.close();
      });
    });

    tearDown(() => server.close(force: true));

    WebDavSyncTransport transport(String password) => WebDavSyncTransport(
      fileUri: WebDavSyncTransport.resolveFileUri(
        'http://127.0.0.1:${server.port}/dav/candy/',
      ),
      username: 'user',
      password: password,
    );

    test('resolveFileUri appends file name and rejects userinfo', () {
      expect(
        WebDavSyncTransport.resolveFileUri(
          'https://dav.jianguoyun.com/dav/',
        ).toString(),
        'https://dav.jianguoyun.com/dav/candy-sync.json',
      );
      expect(
        WebDavSyncTransport.resolveFileUri(
          'https://example.com/a/b.json',
        ).toString(),
        'https://example.com/a/b.json',
      );
      expect(
        () => WebDavSyncTransport.resolveFileUri(
          'https://user:pass@example.com/dav/',
        ),
        throwsFormatException,
      );
      expect(
        WebDavSyncTransport.isInsecureRemote(
          Uri.parse('http://example.com/dav/'),
        ),
        isTrue,
      );
      expect(
        WebDavSyncTransport.isInsecureRemote(
          Uri.parse('http://192.168.1.8/dav/'),
        ),
        isFalse,
      );
    });

    test('fetch missing is null, store creates directories', () async {
      final client = transport('secret-pass');
      expect(await client.fetch(), isNull);
      await client.store('{"hello":1}');
      expect((await client.fetch())?.content, '{"hello":1}');
      expect(methods, contains('MKCOL /dav/'));
      expect(methods, contains('MKCOL /dav/candy/'));
    });

    test('redirect rules: no downgrade, no cross-host write', () {
      Uri uri(String value) => Uri.parse(value);
      // https→http 降级：同主机也拒绝。
      expect(
        () => WebDavSyncTransport.resolveRedirect(
          method: 'GET',
          from: uri('https://dav.example.com/dav/candy-sync.json'),
          location: 'http://dav.example.com/dav/candy-sync.json',
          statusCode: 302,
        ),
        throwsStateError,
      );
      // 跨主机 PUT 直接报错，不带 body 与密码过去。
      expect(
        () => WebDavSyncTransport.resolveRedirect(
          method: 'PUT',
          from: uri('https://dav.example.com/dav/candy-sync.json'),
          location: 'https://other.example.com/candy-sync.json',
          statusCode: 307,
        ),
        throwsStateError,
      );
      // 跨主机 GET 只允许 https 且不带密码。
      final cross = WebDavSyncTransport.resolveRedirect(
        method: 'GET',
        from: uri('https://dav.example.com/dav/candy-sync.json'),
        location: 'https://cdn.example.com/candy-sync.json',
        statusCode: 302,
      );
      expect(cross.sendAuth, isFalse);
      expect(
        () => WebDavSyncTransport.resolveRedirect(
          method: 'GET',
          from: uri('http://192.168.1.8/dav/candy-sync.json'),
          location: 'http://other.example.com/candy-sync.json',
          statusCode: 302,
        ),
        throwsStateError,
      );
      // 同主机 http→https 升级可带密码；PUT 只跟 307/308。
      final upgrade = WebDavSyncTransport.resolveRedirect(
        method: 'PUT',
        from: uri('http://dav.example.com/dav/candy-sync.json'),
        location: 'https://dav.example.com/dav/candy-sync.json',
        statusCode: 308,
      );
      expect(upgrade.sendAuth, isTrue);
      expect(
        () => WebDavSyncTransport.resolveRedirect(
          method: 'PUT',
          from: uri('https://dav.example.com/dav/candy-sync.json'),
          location: '/dav/other.json',
          statusCode: 302,
        ),
        throwsStateError,
      );
    });

    test('etag is returned and if-match guards the put', () async {
      final client = transport('secret-pass');
      await client.store('{"hello":1}');
      final fetched = await client.fetch();
      expect(fetched?.etag, '"v1"');
      // ETag 对得上才写；对不上 412 抛条件失败，不覆盖。
      await client.store('{"hello":2}', ifMatch: '"v1"');
      await expectLater(
        client.store('{"hello":3}', ifMatch: '"stale"'),
        throwsA(isA<SyncPreconditionFailed>()),
      );
      expect((await client.fetch())?.content, '{"hello":2}');
      await expectLater(
        client.store('{"hello":4}', createOnly: true),
        throwsA(isA<SyncPreconditionFailed>()),
      );
    });

    test('wrong password is a clear error without the password', () async {
      final client = transport('wrong-pass');
      await expectLater(
        client.fetch(),
        throwsA(
          predicate(
            (error) =>
                '$error'.contains('账号或密码不对') &&
                !'$error'.contains('wrong-pass'),
          ),
        ),
      );
    });
  });

  group('sync service', () {
    test('first upload, then unchanged background push is a no-op', () async {
      final store = await openStore();
      await store.toggleFavorite(drama('1'));
      final transport = _MemoryTransport();
      final passwords = _MemoryPasswordStore();
      final service = await _service(store, transport, passwords);

      expect(await service.pullOnStartup(), SyncOutcome.uploaded);
      final envelope = SyncEnvelope.decode(transport.content!);
      expect(envelope.deviceId, isNotEmpty);
      expect(store.validateBackup(envelope.payload), isA<Map>());
      // 密码不进云端文件、不进偏好明文。
      expect(transport.content, isNot(contains('secret-pass')));
      expect(
        store.preferences.getKeys().map(store.preferences.get).join(),
        isNot(contains('secret-pass')),
      );

      final storesBefore = transport.stores;
      expect(await service.pushOnBackground(), SyncOutcome.upToDate);
      expect(transport.stores, storesBefore);

      await store.toggleFavorite(drama('2'));
      expect(await service.pushOnBackground(), SyncOutcome.uploaded);
      expect(transport.stores, storesBefore + 1);
    });

    test('new empty device downloads cloud instead of conflicting', () async {
      // 旧设备先上传。
      final oldStore = await openStore();
      await oldStore.toggleFavorite(drama('1', title: '云端剧'));
      final transport = _MemoryTransport();
      final oldService = await _service(
        oldStore,
        transport,
        _MemoryPasswordStore(),
      );
      expect(await oldService.syncNow(), SyncOutcome.uploaded);

      // 新设备空记录首次连接：直接拉云端。
      final newStore = await openStore({}, null, temporaryFiles());
      final newService = await _service(
        newStore,
        transport,
        _MemoryPasswordStore(),
      );
      expect(await newService.pullOnStartup(), SyncOutcome.downloaded);
      expect(newStore.favorites.single.title, '云端剧');
    });

    test('both changed auto-merges and uploads the union', () async {
      final store = await openStore();
      await store.toggleFavorite(drama('1', title: '本机剧'));
      final transport = _MemoryTransport();
      final service = await _service(store, transport, _MemoryPasswordStore());
      expect(await service.syncNow(), SyncOutcome.uploaded);
      final base = SyncEnvelope.decode(transport.content!);

      // 本机改了，云端也被另一台设备改了（时间戳更新）。
      await store.toggleFavorite(drama('2', title: '本机新剧'));
      final otherPayload = await store.exportBackup();
      transport.content = SyncEnvelope(
        updatedAt: base.updatedAt + 1000,
        deviceId: 'other-device',
        deviceName: '另一台',
        payload: otherPayload.replaceAll('本机新剧', '云端新剧'),
      ).encode();

      // 两边都改过自动按剧合并并回传，不再等用户选边。
      expect(await service.pullOnStartup(), SyncOutcome.merged);
      expect(service.hasPendingConflict, isFalse);
      expect(store.favorites.map((d) => d.title), containsAll(['本机剧', '本机新剧']));
      expect(SyncEnvelope.decode(transport.content!).payload, contains('本机新剧'));
      // 合并后基准已记：再同步是最新，不重复冲突。
      expect(await service.syncNow(), SyncOutcome.upToDate);
    });

    test('older cloud is re-uploaded, never applied over local', () async {
      final store = await openStore();
      await store.toggleFavorite(drama('1', title: '本机剧'));
      final transport = _MemoryTransport();
      final service = await _service(store, transport, _MemoryPasswordStore());
      expect(await service.syncNow(), SyncOutcome.uploaded);
      final uploaded = SyncEnvelope.decode(transport.content!);

      // 云端被回滚成旧副本（时间戳比基准旧、内容是空记录）。
      final emptyStore = await openStore({}, null, temporaryFiles());
      transport.content = SyncEnvelope(
        updatedAt: uploaded.updatedAt - 1000,
        deviceId: 'other-device',
        deviceName: '另一台',
        payload: await emptyStore.exportBackup(),
      ).encode();

      expect(await service.pullOnStartup(), SyncOutcome.uploaded);
      expect(store.favorites.single.title, '本机剧');
      expect(SyncEnvelope.decode(transport.content!).payload, contains('本机剧'));
    });
    test('changed url or account with empty password is refused', () async {
      final store = await openStore();
      final transport = _MemoryTransport();
      final service = await _service(store, transport, _MemoryPasswordStore());
      final fetchesBefore = transport.fetches;
      // 换地址、密码留空：不拿旧密码试新服务器，也不落配置。
      await expectLater(
        service.saveConfig(
          url: 'https://other.example.com/dav/',
          username: 'user',
          password: '',
        ),
        throwsStateError,
      );
      await expectLater(
        service.saveConfig(
          url: 'https://dav.example.com/dav/',
          username: 'someone-else',
          password: '',
        ),
        throwsStateError,
      );
      expect(transport.fetches, fetchesBefore);
      expect(service.url, 'https://dav.example.com/dav/');
      // 原样重存留空可用已存密码；换地址填了新密码也可。
      await service.saveConfig(
        url: 'https://dav.example.com/dav/',
        username: 'user',
        password: '',
      );
      await service.saveConfig(
        url: 'https://other.example.com/dav/',
        username: 'user',
        password: 'new-pass',
      );
      expect(service.url, 'https://other.example.com/dav/');
    });

    test('config cannot change while a sync is in flight', () async {
      final store = await openStore();
      await store.toggleFavorite(drama('1'));
      final transport = _MemoryTransport();
      final service = await _service(store, transport, _MemoryPasswordStore());
      transport.storeGate = Completer<void>();
      final syncing = service.syncNow();
      // 等同步真正进到 PUT 挂住。
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(service.busy, isTrue);
      await expectLater(
        service.saveConfig(
          url: 'https://dav.example.com/dav/',
          username: 'user',
          password: 'secret-pass',
        ),
        throwsStateError,
      );
      await expectLater(service.clearConfig(), throwsStateError);
      transport.storeGate!.complete();
      transport.storeGate = null;
      expect(await syncing, SyncOutcome.uploaded);
      expect(service.busy, isFalse);
      // 同步完成后配置可改。
      await service.clearConfig();
      expect(service.configured, isFalse);
    });

    test('corrupt cloud file: sync reports, force upload rescues', () async {
      final store = await openStore();
      await store.toggleFavorite(drama('1', title: '本机剧'));
      final transport = _MemoryTransport()..content = 'not json at all';
      final service = await _service(store, transport, _MemoryPasswordStore());
      expect(await service.syncNow(), SyncOutcome.failed);
      expect(service.remoteCorrupt, isTrue);
      expect(service.status, contains('覆盖上传'));
      // 自救入口不先解码云端文件，直接覆盖。
      expect(await service.forceUpload(), SyncOutcome.uploaded);
      expect(service.remoteCorrupt, isFalse);
      expect(SyncEnvelope.decode(transport.content!).payload, contains('本机剧'));
    });

    test('etag precondition failure auto-merges, not overwrite', () async {
      final store = await openStore();
      await store.toggleFavorite(drama('1', title: '本机剧'));
      final transport = _MemoryTransport();
      final service = await _service(store, transport, _MemoryPasswordStore());
      expect(await service.syncNow(), SyncOutcome.uploaded);
      final base = SyncEnvelope.decode(transport.content!);
      // 本机改了；写入瞬间云端已被另一台改掉（412）。
      await store.toggleFavorite(drama('2', title: '本机新剧'));
      final otherPayload = (await store.exportBackup()).replaceAll(
        '本机新剧',
        '云端新剧',
      );
      transport.failNextStorePrecondition = true;
      transport.storeGate = Completer<void>();
      final outcomeFuture = service.syncNow();
      // 等 PUT 挂住后把云端换成另一台的版本再放行：store
      // 抛 412，服务重拉到的冲突副本应是这份新云端。
      await Future<void>.delayed(const Duration(milliseconds: 50));
      transport.content = SyncEnvelope(
        updatedAt: base.updatedAt + 1000,
        deviceId: 'other-device',
        deviceName: '另一台',
        payload: otherPayload,
      ).encode();
      transport.storeGate!.complete();
      transport.storeGate = null;
      // 412 后重拉云端自动合并回传，本机记录不丢。
      expect(await outcomeFuture, SyncOutcome.merged);
      expect(service.hasPendingConflict, isFalse);
      expect(store.favorites.map((d) => d.title), contains('本机新剧'));
      expect(SyncEnvelope.decode(transport.content!).payload, contains('本机新剧'));
    });

    test('exit deadline cancels the in-flight request', () async {
      final store = await openStore();
      await store.toggleFavorite(drama('1'));
      final transport = _MemoryTransport();
      final service = await _service(store, transport, _MemoryPasswordStore());
      expect(await service.syncNow(), SyncOutcome.uploaded);
      await store.toggleFavorite(drama('2'));
      transport.hangFetchUntilCancel = true;
      final outcome = await service.pushOnBackground(
        deadline: const Duration(milliseconds: 100),
      );
      expect(outcome, SyncOutcome.skipped);
      expect(service.busy, isFalse);
    });
  });

  group('backup rollback', () {
    test('failed import rolls back to the pre-restore records', () async {
      final files = _FlakyFiles();
      final store = await openStore({}, null, files);
      await store.toggleFavorite(drama('1', title: '原记录'));
      final before = await store.exportBackup();

      final other = await openStore({}, null, temporaryFiles());
      await other.toggleFavorite(drama('2', title: '备份记录'));
      final backup = await other.exportBackup();

      // 安装第一次落盘失败，回滚第二次成功。
      files.failuresLeft = 1;
      await expectLater(store.importBackup(backup), throwsStateError);
      expect(await store.exportBackup(), before);
      expect(store.favorites.single.title, '原记录');

      // 失败解除后同一份备份可正常恢复。
      await store.importBackup(backup);
      expect(store.favorites.single.title, '备份记录');
    });
  });

  group('migration', () {
    test('pairing code fetches once, wrong code and reuse rejected', () async {
      final store = await openStore();
      await store.toggleFavorite(drama('1', title: '迁移剧'));
      final sender = MigrationSender(
        deviceName: '旧手机',
        payloadProvider: () => store.exportBackup(modules: const ['hongguo']),
      );
      addTearDown(sender.dispose);
      await sender.start();
      expect(sender.pin.length, 6);
      final device = MigrationDevice(
        name: '旧手机',
        host: '127.0.0.1',
        port: sender.port!,
      );

      final wrong = MigrationReceiver(device);
      final wrongPin = sender.pin == '000000' ? '111111' : '000000';
      await expectLater(wrong.fetch(wrongPin), throwsStateError);
      wrong.close();

      final receiver = MigrationReceiver(device);
      final envelope = await receiver.fetch(sender.pin);
      receiver.close();
      expect(envelope.deviceName, '旧手机');
      expect(envelope.payload, contains('迁移剧'));
      expect(store.validateBackup(envelope.payload), isA<Map>());

      // 一次性：成功后发送端停服，旧配对码不能重放。
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(sender.running, isFalse);
      final replay = MigrationReceiver(device);
      await expectLater(replay.fetch(envelope.deviceId), throwsA(anything));
      replay.close();
    });

    test('manual address only allows LAN', () {
      expect(MigrationReceiver.parseAddress('192.168.1.8:48768'), isNotNull);
      expect(MigrationReceiver.parseAddress('8.8.8.8:48768'), isNull);
      expect(MigrationReceiver.parseAddress('example.com:48768'), isNull);
    });
  });

  test('restore keeps local tmdb key, search mode and follow checks', () async {
    final store = await openStore();
    await store.toggleFavorite(drama('1', title: '本机剧'));
    await store.setTmdbApiKey('local-tmdb-key');
    await store.setSearchAggregate(false);
    final checkedAt = DateTime.fromMillisecondsSinceEpoch(1700000000000);
    await store.saveFollowChecks({
      'hongguo:1': FollowCheck(checkedAt, failures: 2),
    }, epoch: store.profileEpoch);
    expect(store.followChecks['hongguo:1']?.failures, 2);

    // 另一台的备份：搜索聚合开着、没有 tmdb key。
    final other = await openStore({}, null, temporaryFiles());
    await other.toggleFavorite(drama('2', title: '云端剧'));
    await other.setSearchAggregate(true);
    final backup = await other.exportBackup();
    // searchAggregate 随备份导出，tmdb key 不进备份。
    expect(backup, contains('"searchAggregate":true'));
    expect(backup, isNot(contains('local-tmdb-key')));

    await store.importBackup(backup);
    expect(store.favorites.single.title, '云端剧');
    // 本机专有键不被覆盖：tmdb key、本机搜索选择、检查进度都在。
    expect(store.tmdbApiKey, 'local-tmdb-key');
    expect(store.searchAggregate, isFalse);
    expect(store.followChecks['hongguo:1']?.failures, 2);
    final reexported = await store.exportBackup();
    expect(reexported, contains('"searchAggregate":false'));

    // 本机没选过搜索模式时用备份里的（换机带走）。
    final fresh = await openStore({}, null, temporaryFiles());
    await fresh.importBackup(backup);
    expect(fresh.searchAggregate, isTrue);
  });

  test('backup payload carries no config address or secrets', () async {
    final store = await openStore({
      'vodConfigUrl': 'https://secret.example.com/config.json',
      'mihomoSubscription': 'https://secret.example.com/sub',
    });
    await store.toggleFavorite(drama('1'));
    final backup = await store.exportBackup(modules: const ['hongguo']);
    expect(backup, isNot(contains('secret.example.com')));
    expect(backup, contains('hongguo'));
  });
}
