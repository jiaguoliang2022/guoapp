import 'package:duanju_app/follow_notifications.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('test/follow_notifications');
  final shown = <Map<Object?, Object?>>[];
  var deliver = true;

  setUp(() {
    shown.clear();
    deliver = true;
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'showFollowUpdate') {
            shown.add(Map<Object?, Object?>.from(call.arguments as Map));
            return deliver;
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  FollowUpdateNotice notice(String key) => FollowUpdateNotice(
    key: key,
    dramaId: 'src:1',
    title: '测试剧',
    body: '更新了 1 集',
  );

  Future<FollowNotifier> notifier() async => FollowNotifier(
    await SharedPreferences.getInstance(),
    channel: channel,
    supported: true,
  );

  test('首次运行只记基线不弹历史积压，之后新更新只提醒一次', () async {
    final first = await notifier();
    await first.notifyUpdates([notice('a|episodes:10')], enabled: true);
    expect(shown, isEmpty);

    await first.notifyUpdates([
      notice('a|episodes:10'),
      notice('a|episodes:11'),
    ], enabled: true);
    expect(shown, hasLength(1));
    expect(shown.single['dramaId'], 'src:1');

    final second = await notifier();
    await second.notifyUpdates([notice('a|episodes:11')], enabled: true);
    expect(shown, hasLength(1));
  });

  test('开关关闭时静默记账，重新打开不补弹', () async {
    final first = await notifier();
    await first.notifyUpdates(const [], enabled: true);
    await first.notifyUpdates([notice('a|episodes:11')], enabled: false);
    await first.notifyUpdates([notice('a|episodes:11')], enabled: true);
    expect(shown, isEmpty);
  });

  test('发送失败不记账，下次检查补发', () async {
    final first = await notifier();
    await first.notifyUpdates(const [], enabled: true);
    deliver = false;
    await first.notifyUpdates([notice('a|season:src:2')], enabled: true);
    expect(shown, hasLength(1));
    deliver = true;
    await first.notifyUpdates([notice('a|season:src:2')], enabled: true);
    expect(shown, hasLength(2));
    await first.notifyUpdates([notice('a|season:src:2')], enabled: true);
    expect(shown, hasLength(2));
  });
}
