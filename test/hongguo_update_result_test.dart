import 'package:duanju_app/core_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('BundledModuleUpdateResult.fromJson', () {
    test('latest is distinct from failure and carries versions/time', () {
      final result = BundledModuleUpdateResult.fromJson({
        'updated': false,
        'status': 'latest',
        'currentVersion': '1.0.16',
        'latestVersion': '1.0.16',
        'checkedAt': '2026-12-23T21:55:49+08:00',
      });
      expect(result.status, BundledModuleUpdateStatus.latest);
      expect(result.failed, isFalse);
      expect(result.currentVersion, '1.0.16');
      expect(result.latestVersion, '1.0.16');
      expect(result.checkedAt, isNotNull);
    });

    test('failed keeps the reason and the retained version', () {
      final result = BundledModuleUpdateResult.fromJson({
        'status': 'failed',
        'currentVersion': '1.0.16',
        'message': '检查 hongguo 云更新失败：HTTP 502',
      });
      expect(result.status, BundledModuleUpdateStatus.failed);
      expect(result.failed, isTrue);
      expect(result.message, contains('HTTP 502'));
      expect(result.currentVersion, '1.0.16');
    });

    test('rolled_back reports the retained previous version', () {
      final result = BundledModuleUpdateResult.fromJson({
        'status': 'rolled_back',
        'currentVersion': '1.0.15',
        'latestVersion': '1.0.16',
        'message': '新版 1.0.16 探活失败，已保留当前版本 1.0.15',
      });
      expect(result.status, BundledModuleUpdateStatus.rolledBack);
      expect(result.failed, isTrue);
      expect(result.currentVersion, '1.0.15');
      expect(result.latestVersion, '1.0.16');
    });

    test('empty payload means never checked, old payload still parses', () {
      expect(
        BundledModuleUpdateResult.fromJson({}).status,
        BundledModuleUpdateStatus.never,
      );
      final legacy = BundledModuleUpdateResult.fromJson({
        'updated': true,
        'version': '1.0.16',
      });
      expect(legacy.status, BundledModuleUpdateStatus.updated);
      expect(legacy.currentVersion, '1.0.16');
    });
  });
}
