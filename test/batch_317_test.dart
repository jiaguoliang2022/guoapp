import 'dart:io';

import 'package:duanju_app/drama_feed.dart';
import 'package:duanju_app/models.dart';
import 'package:flutter_test/flutter_test.dart';

/// 317：type4 接口在公网 IP+非标准端口、开代理整站全灭；
/// 并发读满额直接报错；错误长 URL 挤掉关键原因。
void main() {
  test('Go：公网IP字面量经代理放行、私网仍拦（契约）', () {
    final hosts = File(
      'native/core/module_dynamic_hosts.go',
    ).readAsStringSync();
    expect(hosts, contains('validatePublicNetworkTargetHost'));
    expect(hosts, contains('validatePublicAddr(addr)'));
    final browser = File('native/core/network_browser.go').readAsStringSync();
    expect(browser, contains('validatePublicNetworkTargetHost'));
    expect(browser, isNot(contains('normalizeDynamicHost(request.URL')));
  });

  test('Go：并发读满额排队，不直接报错（契约）', () {
    final requests = File('native/core/app_requests.go').readAsStringSync();
    expect(requests, isNot(contains('errors.New("正在处理的请求较多')));
    expect(requests, contains('time.After(50 * time.Millisecond)'));
  });

  test('错误文案去掉长URL只留站名与原因', () async {
    final feed = DramaFeed(
      autoRetryDelays: const [],
      load: (page, force) async => throw Exception(
        '咕噜 • APP连接失败： Get "http://203.0.113.1:18081/t4/x?[redacted]": '
        '动态域名不能使用 IP 地址',
      ),
    );
    addTearDown(feed.dispose);
    await feed.reload();
    expect(feed.error, contains('动态域名不能使用 IP 地址'));
    expect(feed.error, isNot(contains('http://')));
    expect(feed.error, isNot(contains('[redacted]')));
  });

  test('空页无错误不误报', () async {
    final feed = DramaFeed(
      autoRetryDelays: const [],
      load: (page, force) async =>
          CatalogPage(const [], page: 1, hasMore: false),
    );
    addTearDown(feed.dispose);
    await feed.reload();
    expect(feed.error, isEmpty);
  });
}
