import 'dart:io';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_language.dart';

/// 一条待提醒的追剧更新：新集或新季上线。
class FollowUpdateNotice {
  const FollowUpdateNotice({
    required this.key,
    required this.dramaId,
    required this.title,
    required this.body,
  });

  /// 去重键，同一剧同一新集/新季只提醒一次。
  final String key;

  /// 点击通知要打开的剧 id；新季提醒指向新季的剧 id。
  final String dramaId;
  final String title;
  final String body;
}

/// 追剧更新本地通知。
///
/// 项目里没有 flutter_local_notifications，下载通知走的是前台服务，
/// 因此这里走安卓原生通知通道（独立渠道「追剧更新」），不引入新依赖。
/// 非安卓平台没有系统通知实现，只做去重落盘，更新仍在追剧页以角标呈现。
class FollowNotifier {
  FollowNotifier(this._preferences, {MethodChannel? channel, bool? supported})
    : _channel = channel ?? const MethodChannel('duanju/notifications'),
      _supported = supported ?? Platform.isAndroid;

  static const _seenKey = 'followNotifiedKeys';
  static const _seededKey = 'followNotifiedSeeded';
  static const _maxSeen = 500;
  static const _maxPerRun = 5;

  final SharedPreferences _preferences;
  final MethodChannel _channel;
  final bool _supported;

  /// 传入当前全部未读更新，内部过滤已提醒过的并落盘去重。
  ///
  /// 首次运行只把现有未读记为已提醒（基线），避免功能上线时把历史积压
  /// 一次性全弹出来；开关关闭时同样静默记账，重新打开不会补弹旧更新。
  Future<void> notifyUpdates(
    List<FollowUpdateNotice> current, {
    required bool enabled,
  }) async {
    final seen = _preferences.getStringList(_seenKey)?.toSet() ?? <String>{};
    final seeded = _preferences.getBool(_seededKey) ?? false;
    final fresh = [
      for (final notice in current)
        if (!seen.contains(notice.key)) notice,
    ];
    if (fresh.isEmpty && seeded) return;
    if (!seeded || !enabled || !_supported) {
      await _remember(seen, fresh);
      return;
    }
    final shown = fresh.take(_maxPerRun).toList();
    var delivered = true;
    for (final notice in shown) {
      delivered = await _show(notice) && delivered;
    }
    if (fresh.length > shown.length) {
      delivered =
          await _show(
            FollowUpdateNotice(
              key: 'summary',
              dramaId: '',
              title: tr('追剧更新'),
              body: tr('还有 {0} 部追的剧有更新，点开追剧页看看', [fresh.length - shown.length]),
            ),
          ) &&
          delivered;
    }
    // 通知权限被拒等发送失败时不记账，下次检查再试；其余情况落盘去重。
    if (delivered) await _remember(seen, fresh);
  }

  Future<void> _remember(
    Set<String> seen,
    List<FollowUpdateNotice> fresh,
  ) async {
    seen.addAll(fresh.map((notice) => notice.key));
    final kept = seen.length <= _maxSeen
        ? seen.toList()
        : seen.toList().sublist(seen.length - _maxSeen);
    await _preferences.setStringList(_seenKey, kept);
    await _preferences.setBool(_seededKey, true);
  }

  Future<bool> _show(FollowUpdateNotice notice) async {
    try {
      final shown = await _channel.invokeMethod<bool>('showFollowUpdate', {
        'id': notice.key.hashCode & 0x3fffffff,
        'title': notice.title,
        'body': notice.body,
        'dramaId': notice.dramaId,
      });
      return shown ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 取走点击通知带入的剧 id（冷启动与热启动都走这里），没有则返回 null。
  static Future<String?> takePendingDramaId() async {
    if (!Platform.isAndroid) return null;
    try {
      const channel = MethodChannel('duanju/notifications');
      final id = await channel.invokeMethod<String>('takePendingFollow');
      return id == null || id.isEmpty ? null : id;
    } catch (_) {
      return null;
    }
  }
}
