import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../direct_playback.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../settings/settings_rows.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/scan_input_dialog.dart';
import 'playback_handle.dart';
import 'playback_page.dart';

/// 本地文件 / 网址播放入口（设置 › 播放）。直连播放不写观看历史。
class DirectPlayView extends StatefulWidget {
  const DirectPlayView({super.key, required this.store});

  final LocalStore store;

  @override
  State<DirectPlayView> createState() => _DirectPlayViewState();
}

class _DirectPlayViewState extends State<DirectPlayView> {
  final _url = TextEditingController();
  final _title = TextEditingController();
  bool _busy = false;

  UrlPlayHistory get _history => UrlPlayHistory(widget.store.preferences);

  @override
  void dispose() {
    _url.dispose();
    _title.dispose();
    super.dispose();
  }

  void _say(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _play(DramaDetail detail) async {
    if (_busy) return;
    _busy = true;
    try {
      AppScope.of(context).backgroundPlayback?.stop();
      final handle = PlaybackHandle(
        repository: AppScope.of(context).repository,
        store: widget.store,
        detail: detail,
        index: 0,
        preopen: widget.store.playbackPreferences.preopens(
          television: AppScope.of(context).television,
        ),
        television: AppScope.of(context).television,
      );
      handle.session.start(0);
      await Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute<void>(
          builder: (_) => PlaybackPage(store: widget.store, handle: handle),
        ),
      );
    } finally {
      _busy = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _pickFiles() async {
    final List<PlatformFile> picked;
    try {
      picked = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: [...directVideoExtensions, ...directAudioExtensions],
        dialogTitle: tr('选择视频或音频文件'),
      );
    } on PlatformException catch (error) {
      _say(
        error.code == 'explorer_not_found'
            ? tr('当前设备没有系统文件管理器，无法选择本地文件')
            : tr('打开文件选择失败：{0}', [error.code]),
      );
      return;
    } catch (_) {
      _say(tr('打开文件选择失败，请重试'));
      return;
    }
    if (picked.isEmpty || !mounted) return;
    final files = [
      for (final file in picked)
        if (file.path case final path? when path.isNotEmpty)
          (path: path, name: file.name),
    ];
    if (files.isEmpty) {
      _say(tr('所选文件没有可播放的本地路径，请换一个文件'));
      return;
    }
    await _play(localFilesDetail(files));
  }

  Future<void> _playUrl([UrlPlayEntry? entry]) async {
    final url = normalizePlayUrl(entry?.url ?? _url.text);
    if (url == null) {
      _say(tr('请输入有效的 http/https 播放网址（支持 m3u8、mp4 等直链）'));
      return;
    }
    final title = entry?.title ?? _title.text.trim();
    await _history.add(url, title: title);
    if (!mounted) return;
    setState(() {});
    await _play(urlDetail(url, title: title));
  }

  @override
  Widget build(BuildContext context) {
    final history = _history.entries;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        SettingsCard(
          children: [
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16),
              leading: const Icon(Icons.folder_open_rounded),
              title: Text(tr('本地播放')),
              subtitle: Text(tr('选择视频/音频文件，可多选作选集连播')),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => unawaited(_pickFiles()),
            ),
          ],
        ),
        const SizedBox(height: 12),
        SettingsCard(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    tr('网址播放'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    tr('输入 m3u8、mp4 等直链地址直接播放'),
                    style: TextStyle(fontSize: 12, color: muted),
                  ),
                  const SizedBox(height: 12),
                  FormTextField(
                    controller: _url,
                    url: true,
                    // 309 TV 点字段只扫码无键盘入口；手机提交
                    // 回填走确定逻辑直接播放。
                    scanStore: widget.store,
                    scanTitle: tr('发送播放网址到糖果'),
                    scanHint: tr('粘贴 m3u8、mp4 等直链地址，点发送后电视自动播放。'),
                    scanPlaceholder: 'https://example.com/video.m3u8',
                    scanValidate: (text) => normalizePlayUrl(text) != null,
                    scanInvalidMessage: tr('播放网址不对，填 http 或 https 开头的直链地址'),
                    decoration: InputDecoration(
                      labelText: tr('播放网址'),
                      hintText: 'https://example.com/video.m3u8',
                      border: const OutlineInputBorder(),
                    ),
                    onSubmitted: (_) => unawaited(_playUrl()),
                  ),
                  const SizedBox(height: 12),
                  FormTextField(
                    controller: _title,
                    decoration: InputDecoration(
                      labelText: tr('标题（可选）'),
                      border: const OutlineInputBorder(),
                    ),
                    onSubmitted: (_) => unawaited(_playUrl()),
                  ),
                  const SizedBox(height: 12),
                  // 309 网址播放页面扫码钮（TV）：不用先点输入框，
                  // 手机扫码粘贴直链发送即播；键盘输入仍在上方。
                  if (AppScope.of(context).television) ...[
                    ScanInputButton(
                      store: widget.store,
                      filled: true,
                      title: tr('发送播放网址到糖果'),
                      hint: tr('粘贴 m3u8、mp4 等直链地址，点发送后电视自动播放。'),
                      placeholder: 'https://example.com/video.m3u8',
                      validate: (text) => normalizePlayUrl(text.trim()) != null,
                      invalidMessage: tr('播放网址不对，填 http 或 https 开头的直链地址'),
                      onSubmit: (text) async {
                        _url.text = text.trim();
                        return tr('已填入电视，开始播放');
                      },
                      onResult: (_) => unawaited(_playUrl()),
                    ),
                    const SizedBox(height: 12),
                  ],
                  FocusRing(
                    radius: 20,
                    child: FilledButton.icon(
                      onPressed: () => unawaited(_playUrl()),
                      icon: const Icon(Icons.play_arrow_rounded),
                      label: Text(tr('播放')),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        if (history.isNotEmpty) ...[
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Text(
                  tr('最近播放的网址'),
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              TextButton(
                onPressed: () async {
                  await _history.clear();
                  if (mounted) setState(() {});
                },
                child: Text(tr('清空')),
              ),
            ],
          ),
          SettingsCard(
            children: [
              for (final entry in history)
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                  leading: const Icon(Icons.link_rounded),
                  title: Text(
                    entry.title.isEmpty ? urlTitleOf(entry.url) : entry.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    entry.url,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline_rounded),
                    tooltip: tr('删除'),
                    onPressed: () async {
                      await _history.remove(entry.url);
                      if (mounted) setState(() {});
                    },
                  ),
                  onTap: () => unawaited(_playUrl(entry)),
                ),
            ],
          ),
        ],
      ],
    );
  }
}
