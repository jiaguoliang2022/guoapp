import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/lan_migrate.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('sanitize strips pin material and forceLogin', () {
    final payload = sanitizeMigratePayload(
      jsonEncode({
        'schema': 1,
        'app': 'zhenguojian',
        'forceLogin': true,
        'profiles': [
          {
            'id': 'default',
            'name': '管理员',
            'admin': true,
            'sources': <String>[],
            'salt': 'a' * 32,
            'pinHash': 'b' * 64,
          },
        ],
        'libraries': <String, Object?>{},
      }),
    );
    final data = jsonDecode(payload) as Map<String, dynamic>;
    expect(data['forceLogin'], isFalse);
    final profile = (data['profiles'] as List).single as Map;
    expect(profile.containsKey('salt'), isFalse);
    expect(profile.containsKey('pinHash'), isFalse);
    expect(profile['name'], '管理员');
  });

  test('parse manual address accepts private ip only', () {
    expect(parseLanMigrateAddress('192.168.1.5:12345')?.port, 12345);
    expect(parseLanMigrateAddress('10.0.0.2')?.port, isNull);
    expect(parseLanMigrateAddress('8.8.8.8:12345'), isNull);
    expect(parseLanMigrateAddress('192.168.1.5:99999'), isNull);
    expect(parseLanMigrateAddress(''), isNull);
  });

  test('server delivers payload once with correct code', () async {
    final server = await LanMigrateServer.start(
      payload: '{"ok":true}',
      resolveAddresses: () async => ['127.0.0.1'],
      bindAddress: InternetAddress.loopbackIPv4,
    );
    addTearDown(server.close);
    expect(server.code, matches(RegExp(r'^\d{6}$')));

    await expectLater(
      pullLanMigratePayload(
        host: '127.0.0.1',
        port: server.port,
        code: server.code == '000000' ? '111111' : '000000',
      ),
      throwsA(isA<StateError>()),
    );
    final body = await pullLanMigratePayload(
      host: '127.0.0.1',
      port: server.port,
      code: server.code,
    );
    expect(body, '{"ok":true}');
    expect(server.state, LanMigrateServerState.delivered);
    // 一次性：交付后服务关闭，第二次拉取连接失败。
    await expectLater(
      pullLanMigratePayload(
        host: '127.0.0.1',
        port: server.port,
        code: server.code,
      ),
      throwsA(isA<StateError>()),
    );
  });

  test('server locks after too many wrong codes', () async {
    final server = await LanMigrateServer.start(
      payload: '{}',
      resolveAddresses: () async => ['127.0.0.1'],
      bindAddress: InternetAddress.loopbackIPv4,
    );
    addTearDown(server.close);
    final wrong = server.code == '000000' ? '111111' : '000000';
    for (var i = 0; i < lanMigrateMaxAttempts; i++) {
      await expectLater(
        pullLanMigratePayload(
          host: '127.0.0.1',
          port: server.port,
          code: wrong,
        ),
        throwsA(isA<StateError>()),
      );
    }
    expect(server.state, LanMigrateServerState.locked);
  });
}
