import 'package:duanju_app/app_device.dart';
import 'package:duanju_app/boss_key.dart';
import 'package:duanju_app/core_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _shortcut = BossKey(key: 'M', ctrl: true, alt: true);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final calls = <Object?>[];
  var registerResult = true;

  setUp(() {
    calls.clear();
    registerResult = true;
    bossKey.value = null;
    bossKeyEnabled.value = false;
    windowMaximizeKey.value = null;
    windowMaximizeKeyEnabled.value = false;
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AppDevice.channel, (call) async {
          if (call.method == 'setMaximizeKey') {
            calls.add(call.arguments);
            return call.arguments == null ? true : registerResult;
          }
          if (call.method == 'setBossKey') {
            calls.add(call.arguments);
            return call.arguments == null ? true : registerResult;
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AppDevice.channel, null);
  });

  test('saved maximize key defaults to enabled on restore', () async {
    SharedPreferences.setMockInitialValues({
      'windowMaximizeKey': _shortcut.encoded,
    });
    await restoreWindowMaximizeKey();
    expect(windowMaximizeKey.value?.encoded, _shortcut.encoded);
    expect(windowMaximizeKeyEnabled.value, isTrue);
    expect(calls, [
      {'key': 'M', 'ctrl': true, 'alt': true, 'shift': false, 'meta': false},
    ]);
  });

  test('disabled maximize key is preserved without registering', () async {
    SharedPreferences.setMockInitialValues({
      'windowMaximizeKey': _shortcut.encoded,
      'windowMaximizeKeyEnabled': false,
    });
    await restoreWindowMaximizeKey();
    expect(windowMaximizeKey.value?.encoded, _shortcut.encoded);
    expect(windowMaximizeKeyEnabled.value, isFalse);
    expect(calls, isEmpty);
  });

  test('setting and clearing maximize key updates native registration', () async {
    await setWindowMaximizeKey(_shortcut);
    expect(windowMaximizeKey.value?.encoded, _shortcut.encoded);
    expect(windowMaximizeKeyEnabled.value, isTrue);

    calls.clear();
    await setWindowMaximizeKey(null);
    expect(windowMaximizeKey.value, isNull);
    expect(windowMaximizeKeyEnabled.value, isFalse);
    expect(calls, [null]);
  });

  test('maximize key rejects an enabled boss key conflict', () async {
    await setBossKey(_shortcut);
    calls.clear();
    await expectLater(
      setWindowMaximizeKey(_shortcut),
      throwsA(isA<AppFailure>()),
    );
    expect(windowMaximizeKey.value, isNull);
    expect(calls, isEmpty);
  });

  test('boss key rejects an enabled maximize key conflict', () async {
    await setWindowMaximizeKey(_shortcut);
    calls.clear();
    await expectLater(
      setBossKey(_shortcut),
      throwsA(isA<AppFailure>()),
    );
    expect(bossKey.value, isNull);
    expect(calls, isEmpty);
  });

  test('failed maximize registration keeps previous state', () async {
    await setWindowMaximizeKey(const BossKey(key: 'M', ctrl: true));
    registerResult = false;
    await expectLater(
      setWindowMaximizeKey(const BossKey(key: 'N', ctrl: true)),
      throwsA(isA<AppFailure>()),
    );
    expect(windowMaximizeKey.value?.encoded, 'ctrl+M');
    expect(windowMaximizeKeyEnabled.value, isTrue);
  });
}
