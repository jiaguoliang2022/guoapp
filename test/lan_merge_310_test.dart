import 'dart:convert';
import 'dart:io';

import 'package:duanju_app/remote/lan_merge.dart';
import 'package:duanju_app/remote/remote_server.dart';
import 'package:duanju_app/sync/record_merge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fakes.dart';

/// 310 路 G：智能互联。自动发现解析、首次确认记住后
/// 免确认、拒绝冷却、一次点按双向收敛。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('信任表：设备 id 稳定、令牌只认发出过的、忘记即吊销', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final trust = LanMergeTrust(prefs);
    final id = trust.deviceId;
    expect(isValidLanMergeDeviceId(id), isTrue);
    expect(LanMergeTrust(prefs).deviceId, id);

    final token = await trust.issueToken('peerdevice00000001', '电视');
    expect(trust.isTrusted('peerdevice00000001', token), isTrue);
    expect(trust.isTrusted('peerdevice00000001', 'wrong'), isFalse);
    expect(trust.isTrusted('peerdevice00000002', token), isFalse);
    expect(trust.isTrusted('peerdevice00000001', null), isFalse);
    // 本机只存哈希，偏好里没有令牌原文。
    expect(prefs.getString(LanMergeTrust.issuedKey), isNot(contains(token)));

    await trust.rememberPeerToken('peerdevice00000001', '电视', 'peer-token');
    expect(trust.tokenFor('peerdevice00000001'), 'peer-token');
    expect(trust.knows('peerdevice00000001'), isTrue);
    expect(trust.hasRemembered, isTrue);

    await trust.forgetAll();
    expect(trust.isTrusted('peerdevice00000001', token), isFalse);
    expect(trust.tokenFor('peerdevice00000001'), isNull);
    expect(trust.hasRemembered, isFalse);
  });

  test('信任表损坏按没记住处理，不误放行', () async {
    SharedPreferences.setMockInitialValues({
      LanMergeTrust.issuedKey: 'not-json',
      LanMergeTrust.peerTokensKey: '[1,2]',
    });
    final trust = LanMergeTrust(await SharedPreferences.getInstance());
    expect(trust.isTrusted('peerdevice00000001', 'x'), isFalse);
    expect(trust.hasRemembered, isFalse);
  });

  test('发现解析：只认智能互联标记、排除本机、私网来源', () {
    List<int> packet(Map<String, Object?> body) =>
        utf8.encode(jsonEncode(body));
    const exclude = 'selfdevice00000001';
    final device = parseLanMergeBeacon(
      packet({
        'app': lanMergeAppTag,
        'v': 1,
        'id': 'peerdevice00000001',
        'name': '客厅电视',
        'port': 48768,
        'ready': false,
      }),
      host: '192.168.1.8',
      excludeId: exclude,
    );
    expect(device?.name, '客厅电视');
    expect(device?.address, '192.168.1.8:48768');
    expect(device?.ready, isFalse);
    // 本机自己的广播、换机迁移标记、公网来源、坏 id/端口
    // 都不能误认成对方设备。
    for (final (body, host) in [
      (
        {'app': lanMergeAppTag, 'id': exclude, 'name': '本机', 'port': 48768},
        '192.168.1.8',
      ),
      (
        {'app': 'candy-migrate', 'id': 'peerdevice00000002', 'port': 48769},
        '192.168.1.8',
      ),
      (
        {'app': lanMergeAppTag, 'id': 'peerdevice00000001', 'port': 48768},
        '8.8.8.8',
      ),
      ({'app': lanMergeAppTag, 'id': 'bad', 'port': 48768}, '192.168.1.8'),
      (
        {'app': lanMergeAppTag, 'id': 'peerdevice00000001', 'port': 0},
        '192.168.1.8',
      ),
    ]) {
      expect(
        parseLanMergeBeacon(packet(body), host: host, excludeId: exclude),
        isNull,
        reason: '$body $host',
      );
    }
    expect(
      parseLanMergeBeacon(
        utf8.encode('not json'),
        host: '192.168.1.8',
        excludeId: exclude,
      ),
      isNull,
    );
  });

  test('一次双向合并：首次确认记住、之后免确认、两端收敛', () async {
    HttpOverrides.global = null;
    // 发起端（手机）：收藏剧一 + 看到第 5 集。
    final phone = await openStore();
    await phone.toggleFavorite(drama('1', title: '剧一'));
    await phone.saveWatch(watching(drama('1', title: '剧一'), episode: 5));
    final phoneBackup = await phone.exportBackup();

    // 接收端（电视）：收藏剧二。回调与 app 层同口径：
    // 合并对方备份后现导出回传。
    final tv = await openStore();
    await tv.toggleFavorite(drama('2', title: '剧二'));
    var confirmCount = 0;
    final receiver = RemoteReceiver.instance;
    await receiver.sync(
      store: tv,
      television: true,
      onLanMerge: ({required backup, required vodConfig, fullSync}) async {
        tv.validateBackup(backup);
        final summary = await tv.importBackup(
          backup,
          preserveDisplayMode: true,
          mode: RecordImportMode.merge,
          remoteConfigAddress: vodConfig,
        );
        return LanMergeOutcome(
          backup: await tv.exportBackup(),
          vodConfig: tv.vodConfigAddress,
          message: '合并 ${summary?.history}/${summary?.favorites}',
        );
      },
      onLanMergeConfirm: ({required deviceName, required host}) async {
        confirmCount++;
        return true;
      },
    );
    addTearDown(receiver.stop);
    expect(receiver.running, isTrue);
    final device = LanMergeDevice(
      id: 'tvdevice0000000001',
      name: '客厅电视',
      host: '127.0.0.1',
      port: receiver.port!,
    );
    final client = LanMergeClient(device);
    addTearDown(client.close);
    const phoneId = 'phonedevice0000001';

    // 首次：确认一次、回传合并结果并新发记住令牌。
    final returnToken = newLanMergeToken();
    final reply = await client.merge(
      deviceId: phoneId,
      deviceName: '手机',
      backup: phoneBackup,
      vodConfig: '',
      returnToken: returnToken,
    );
    expect(confirmCount, 1);
    expect(reply.token, isNotNull);
    // 电视已收敛：剧一、剧二都在。
    expect(
      tv.favoritesAll.map((d) => d.id),
      containsAll(['hongguo:1', 'hongguo:2']),
    );
    // 电视记住了手机：手机令牌可免确认、回推令牌已登记。
    final tvTrust = LanMergeTrust(tv.preferences);
    expect(tvTrust.isTrusted(phoneId, reply.token), isTrue);
    expect(tvTrust.tokenFor(phoneId), returnToken);

    // 手机合并回传结果：同样收敛（双向完成）。
    await phone.importBackup(
      reply.backup,
      preserveDisplayMode: true,
      mode: RecordImportMode.merge,
    );
    expect(
      phone.favoritesAll.map((d) => d.id),
      containsAll(['hongguo:1', 'hongguo:2']),
    );
    expect(phone.historyAll.single.episode, 5);

    // 第二次带令牌：免确认、不再发新令牌。
    final reply2 = await client.merge(
      deviceId: phoneId,
      deviceName: '手机',
      backup: await phone.exportBackup(),
      vodConfig: '',
      token: reply.token,
      returnToken: newLanMergeToken(),
    );
    expect(confirmCount, 1);
    expect(reply2.token, isNull);
  });

  test('首次拒绝：明示未确认且冷却期内不重复弹窗', () async {
    HttpOverrides.global = null;
    final tv = await openStore();
    var confirmCount = 0;
    final receiver = RemoteReceiver.instance;
    await receiver.sync(
      store: tv,
      television: true,
      onLanMerge: ({required backup, required vodConfig, fullSync}) async =>
          const LanMergeOutcome(backup: '{}', vodConfig: '', message: 'x'),
      onLanMergeConfirm: ({required deviceName, required host}) async {
        confirmCount++;
        return false;
      },
    );
    addTearDown(receiver.stop);
    final client = LanMergeClient(
      LanMergeDevice(
        id: 'tvdevice0000000001',
        name: '电视',
        host: '127.0.0.1',
        port: receiver.port!,
      ),
    );
    addTearDown(client.close);
    Future<void> attempt() => client.merge(
      deviceId: 'strangerdevice0001',
      deviceName: '陌生设备',
      backup: '{}',
      vodConfig: '',
      returnToken: newLanMergeToken(),
    );
    await expectLater(
      attempt(),
      throwsA(predicate((e) => '$e'.contains('未确认'))),
    );
    expect(confirmCount, 1);
    // 冷却期内再点：不弹窗、明示稍等。
    await expectLater(
      attempt(),
      throwsA(predicate((e) => '$e'.contains('拒绝'))),
    );
    expect(confirmCount, 1);
    // 轮换设备 id 也刷不出新确认框（全局冷却）。
    await expectLater(
      client.merge(
        deviceId: 'strangerdevice0002',
        deviceName: '另一个陌生设备',
        backup: '{}',
        vodConfig: '',
        returnToken: newLanMergeToken(),
      ),
      throwsA(predicate((e) => '$e'.contains('拒绝'))),
    );
    expect(confirmCount, 1);
    // 拒绝不记住设备。
    expect(LanMergeTrust(tv.preferences).knows('strangerdevice0001'), isFalse);
  });

  test('不能和自己合并', () async {
    HttpOverrides.global = null;
    final tv = await openStore();
    final receiver = RemoteReceiver.instance;
    await receiver.sync(
      store: tv,
      television: true,
      onLanMerge: ({required backup, required vodConfig, fullSync}) async =>
          const LanMergeOutcome(backup: '{}', vodConfig: '', message: 'x'),
      onLanMergeConfirm: ({required deviceName, required host}) async => true,
    );
    addTearDown(receiver.stop);
    final client = LanMergeClient(
      LanMergeDevice(
        id: 'tvdevice0000000001',
        name: '电视',
        host: '127.0.0.1',
        port: receiver.port!,
      ),
    );
    addTearDown(client.close);
    await expectLater(
      client.merge(
        deviceId: LanMergeTrust(tv.preferences).deviceId,
        deviceName: '本机',
        backup: '{}',
        vodConfig: '',
        returnToken: newLanMergeToken(),
      ),
      throwsA(predicate((e) => '$e'.contains('不能和自己合并'))),
    );
  });
}
