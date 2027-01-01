import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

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

bool get _shouldStayOnTop {
  if (_miniShown) {
    return defaultTargetPlatform == TargetPlatform.windows
        ? miniWindowOnTop.value
        : true;
  }
  return windowOnTop.value ||
      windowOnTopWhilePlaying.value && _playingOwners.isNotEmpty;
}

Future<void> _applyWindowOnTop() async {
  if (!_desktop) return;
  final next = _shouldStayOnTop;
  if (next == _topMost) return;
  _topMost = next;
  try {
    await windowManager.setAlwaysOnTop(next);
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
  windowOnTop.value = always;
  windowOnTopWhilePlaying.value = always
      ? false
      : preferences.getBool(_playingKey) ?? false;
  miniWindowOnTop.value = preferences.getBool(_miniKey) ?? true;
  await applyWindowOnTop();
}

Future<void> setWindowOnTop(bool enabled) async {
  final preferences = await SharedPreferences.getInstance();
  await preferences.setBool(_key, enabled);
  windowOnTop.value = enabled;
  if (enabled && windowOnTopWhilePlaying.value) {
    await preferences.setBool(_playingKey, false);
    windowOnTopWhilePlaying.value = false;
  }
  await applyWindowOnTop();
}

Future<void> setWindowOnTopWhilePlaying(bool enabled) async {
  final preferences = await SharedPreferences.getInstance();
  await preferences.setBool(_playingKey, enabled);
  windowOnTopWhilePlaying.value = enabled;
  if (enabled && windowOnTop.value) {
    await preferences.setBool(_key, false);
    windowOnTop.value = false;
  }
  await applyWindowOnTop();
}

Future<void> setMiniWindowOnTop(bool enabled) async {
  final preferences = await SharedPreferences.getInstance();
  await preferences.setBool(_miniKey, enabled);
  miniWindowOnTop.value = enabled;
  await applyWindowOnTop();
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
