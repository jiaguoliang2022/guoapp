import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_language.dart';
import 'ui/app_scope.dart';
import 'ui/widgets/focus_ring.dart';
import 'ui/widgets/tv_focus_sections.dart';

/// 公告系统：Jordan 在 GitHub 仓库管理空间面板（与远程拉闸同一卡）
/// 发布，写入公开仓 docs/announcement.json，经 GitHub Pages 与 raw
/// 双源下发。软件启动时拉取，revision 比本地已读大才弹窗一次；
/// 点「知道了」记已读，同一条不再弹。设置 › 关于 › 公告可回看
/// 最新一条。拉取失败/格式错一律静默，绝不挡启动、绝不误弹。
///
/// 文件格式（面板写入方遵守）：
/// {"revision": <毫秒时间戳, 每次发布递增>, "title": "标题",
///  "body": "正文(可多行)", "publishedAt": "2026-12-17"}
/// 清空公告：title/body 置空并递增 revision，客户端不再展示。
class Announcement {
  const Announcement({
    required this.revision,
    required this.title,
    required this.body,
    this.publishedAt = '',
  });

  final int revision;
  final String title;
  final String body;
  final String publishedAt;

  bool get isEmpty => title.trim().isEmpty && body.trim().isEmpty;
}

Announcement? parseAnnouncement(Object? decoded) {
  if (decoded is! Map) return null;
  final revision = switch (decoded['revision']) {
    int value when value > 0 => value,
    num value when value > 0 && value == value.roundToDouble() => value.toInt(),
    String value => int.tryParse(value.trim()) ?? 0,
    _ => 0,
  };
  if (revision <= 0) return null;
  String text(Object? value, int limit) {
    if (value is! String) return '';
    final trimmed = value.trim();
    return trimmed.length > limit ? trimmed.substring(0, limit) : trimmed;
  }

  return Announcement(
    revision: revision,
    title: text(decoded['title'], 100),
    body: text(decoded['body'], 2000),
    publishedAt: text(decoded['publishedAt'], 32),
  );
}

typedef AnnouncementFetcher = Future<String?> Function(Uri url);

abstract final class Announcements {
  static const urls = [
    'https://jiaguoliang2022.github.io/guoapp/announcement.json',
    'https://raw.githubusercontent.com/jiaguoliang2022/guoapp/main/'
        'docs/announcement.json',
  ];

  static const _seenKey = 'announcement_seen_revision';

  /// 双源都拉，取 revision 最大的一条（防一源 CDN 停在旧公告）。
  static Future<Announcement?> fetchLatest({
    AnnouncementFetcher? fetcher,
  }) async => (await fetchLatestChecked(fetcher: fetcher)).announcement;

  /// 同 [fetchLatest]，但区分「拉取失败」与「确实没有公告」
  /// （310）：设置里手动回看时失败要明说，不能与暂无公告
  /// 混为一谈让用户以为作者没发。任一源成功解析即不算
  /// 失败（另一源挂了不误报）；双源都失败/超时/格式错
  /// 才算失败。启动检查仍走 fetchLatest 静默，不挡启动。
  static Future<({Announcement? announcement, bool failed})>
  fetchLatestChecked({AnnouncementFetcher? fetcher}) async {
    final fetch = fetcher ?? _fetch;
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final found = <Announcement>[];
    await Future.wait([
      for (final url in urls)
        () async {
          try {
            final uri = Uri.parse(
              url,
            ).replace(queryParameters: {'t': '$stamp'});
            final body = await fetch(uri);
            if (body == null) return;
            final parsed = parseAnnouncement(jsonDecode(body));
            if (parsed != null) found.add(parsed);
          } catch (_) {}
        }(),
    ]).timeout(const Duration(seconds: 4), onTimeout: () => []);
    if (found.isEmpty) return (announcement: null, failed: true);
    found.sort((a, b) => b.revision.compareTo(a.revision));
    return (announcement: found.first, failed: false);
  }

  static Future<int> seenRevision() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getInt(_seenKey) ?? 0;
    } catch (_) {
      return 0;
    }
  }

  static Future<void> markSeen(int revision) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (revision > (prefs.getInt(_seenKey) ?? 0)) {
        await prefs.setInt(_seenKey, revision);
      }
    } catch (_) {}
  }

  static Future<String?> _fetch(Uri url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 2500);
    try {
      final request = await client
          .getUrl(url)
          .timeout(const Duration(milliseconds: 3500));
      request.headers.set('User-Agent', 'CandyAnnouncement');
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      final response = await request.close().timeout(
        const Duration(milliseconds: 3500),
      );
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>().catchError((_) {});
        return null;
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(
        const Duration(milliseconds: 3500),
      )) {
        bytes.addAll(chunk);
        if (bytes.length > 64 * 1024) return null;
      }
      return utf8.decode(bytes);
    } finally {
      client.close(force: true);
    }
  }
}

var _announcementChecked = false;

/// 启动检查：有未读公告才弹窗，关掉记已读。只查一次，
/// 与更新横幅互不阻塞（公告先弹，更新横幅在后面挂）。
Future<void> checkAnnouncementAtStartup(BuildContext context) async {
  if (_announcementChecked) return;
  _announcementChecked = true;
  final latest = await Announcements.fetchLatest();
  if (latest == null || latest.isEmpty) return;
  if (latest.revision <= await Announcements.seenRevision()) return;
  if (!context.mounted) return;
  await showAnnouncementDialog(context, latest);
  await Announcements.markSeen(latest.revision);
}

/// 公告弹窗：TV 遥控「知道了」自动聚焦、方向/确认可操作；
/// 手机触摸、PC 鼠标同样可点。返回键可关（同样记已读）。
Future<void> showAnnouncementDialog(
  BuildContext context,
  Announcement announcement,
) {
  return showDialog<void>(
    context: context,
    builder: (context) {
      final form = AppScope.formFactorOf(context);
      final remote =
          form == FormFactor.television || form == FormFactor.pad;
      final body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            announcement.body,
            style: const TextStyle(fontSize: 15, height: 1.6),
          ),
          if (announcement.publishedAt.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              announcement.publishedAt,
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      );
      return AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.campaign_rounded, size: 22),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                announcement.title.isEmpty ? tr('公告') : announcement.title,
              ),
            ),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          // 长公告遥控可滚：TV/pad 正文区可聚焦（上键从
          // 「知道了」进正文、上下滚动、到底下键回按钮），
          // 此前正文不可聚焦，长公告下半截永远看不到
          // （296 P2）；手机/PC 恢复原滚动区，不多一个
          // 可聚焦正文框抢触摸/鼠标焦点。
          child: remote
              ? TvScrollText(maxHeight: 380, child: body)
              : ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 380),
                  child: SingleChildScrollView(child: body),
                ),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: FilledButton(
              autofocus: true,
              onPressed: () => Navigator.of(context).pop(),
              child: Text(tr('知道了')),
            ),
          ),
        ],
      );
    },
  );
}
