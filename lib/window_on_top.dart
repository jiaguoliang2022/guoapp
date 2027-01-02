import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'app_device.dart';

const _key = 'windowOnTop';
const _miniKey = 'miniWindowOnTop';
const _playingKey = 'windowOnTopWhilePlaying';

final windowOnTop = ValueNotifier(false);
final miniWindowOnTop = ValueNotifier(true);
final windowOnTopWhilePlaying = ValueNotifier(false);

final _playingOwners = <Object>{};
bool _miniShown = false;
bool? _topMost;
Future<void> _pending = Future<void>.value();

bool get _desktop => switch (defaultTargetPlatform) {
  TargetPlatform.windows ||
  TargetPlatform.macOS ||
  TargetPlatform.linux => true,
  _ => false,
};

bool get _miniPinnedBySetting => switch (defaultTargetPlatform) {
  TargetPlatform.windows => miniWindowOnTop.value,
  _ => true,
};

bool get miniWindowAlwaysOnTop {
  if (windowOnTopWhilePlaying.value) return _playingOwners.isNotEmpty;
  return _miniPinnedBySetting;
}

bool get _shouldStayOnTop {
  if (_miniShown) return miniWindowAlwaysOnTop;
  return windowOnTop.value ||
      windowOnTopWhilePlaying.value && _playingOwners.isNotEmpty;
}

Future<void> _applyWindowOnTop() async {
  if (!_desktop) return;
  final next = _shouldStayOnTop;
  if (next == _topMost) return;
  _topMost = next;
  try {
    if (_miniShown && defaultTargetPlatform == TargetPlatform.windows) {
      await AppDevice.channel.invokeMethod<void>('setMiniAlwaysOnTop', {
        'enabled': next,
      });
    } else {
      await windowManager.setAlwaysOnTop(next);
    }
  } catch (_) {
    _topMost = null;
  }
}

Future<void> applyWindowOnTop() {
  final next = _pending.then((_) => _applyWindowOnTop());
  _pending = next.catchError((Object _) {});
  return _pending;
}

Future<void> restoreWindowOnTop() async {
  final preferences = await SharedPreferences.getInstance();
  final always = preferences.getBool(_key) ?? false;
  final playing = always ? false : preferences.getBool(_playingKey) ?? false;
  windowOnTop.value = always;
  windowOnTopWhilePlaying.value = playing;
  miniWindowOnTop.value = preferences.getBool(_miniKey) ?? true;
  if (always && preferences.getBool(_playingKey) == true) {
    await preferences.setBool(_playingKey, false);
  }
  await applyWindowOnTop();
}

Future<void> setWindowOnTop(bool enabled) async {
  windowOnTop.value = enabled;
  if (enabled) windowOnTopWhilePlaying.value = false;
  await applyWindowOnTop();
  final preferences = await SharedPreferences.getInstance();
  if (enabled) await preferences.setBool(_playingKey, false);
  await preferences.setBool(_key, enabled);
}

Future<void> setWindowOnTopWhilePlaying(bool enabled) async {
  windowOnTopWhilePlaying.value = enabled;
  if (enabled) windowOnTop.value = false;
  await applyWindowOnTop();
  final preferences = await SharedPreferences.getInstance();
  if (enabled) await preferences.setBool(_key, false);
  await preferences.setBool(_playingKey, enabled);
}

Future<void> setMiniWindowOnTop(bool enabled) async {
  miniWindowOnTop.value = enabled;
  await applyWindowOnTop();
  final preferences = await SharedPreferences.getInstance();
  await preferences.setBool(_miniKey, enabled);
}

Future<void> setMiniWindowShown(bool shown) {
  if (_miniShown != shown) _topMost = null;
  _miniShown = shown;
  return applyWindowOnTop();
}

Future<void> syncWindowOnTopPlaying(Object owner, bool playing) {
  final changed = playing
      ? _playingOwners.add(owner)
      : _playingOwners.remove(owner);
  if (!changed) return Future<void>.value();
  return applyWindowOnTop();
}
