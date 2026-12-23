import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../music/music_models.dart';
import '../../music/music_player.dart';
import '../../music/music_store.dart';
import '../../music/platform_search.dart';
import '../app_scope.dart';
import '../settings/settings_rows.dart';
import '../shell/app_shell.dart';
import '../v3/v3_chips.dart';
import '../v3/v3_tokens.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/page_header.dart';
import '../widgets/paste_suffix_button.dart';
import '../widgets/tv_focus_sections.dart';
import 'music_player_page.dart';

/// 听歌页：搜索（歌曲/网易歌单）、本地歌单与收藏、落雪音源导入管理。
class MusicPage extends StatefulWidget {
  const MusicPage({super.key, required this.store});

  final LocalStore store;

  @override
  State<MusicPage> createState() => _MusicPageState();
}

class _MusicPageState extends State<MusicPage>
    with SingleTickerProviderStateMixin {
  late final MusicStore _music = MusicStore(widget.store);
  // 遥控形态切签动画归零（见 didChangeDependencies）：
  // TabBarView warp 300ms 期间不更新 children，ExcludeFocus
  // 是旧值，段表下键串到旧签内容、新签反被排除（焦点切签
  // 后下键没进内容实证）。形态决定动画时长，控制器随形态
  // 在 didChangeDependencies 建/重建，手机/PC 保留滑动动画。
  TabController? _tabsOrNull;
  bool? _tabsRemote;
  TabController get _tabs => _tabsOrNull!;
  final _keyword = TextEditingController();
  // 三 tab 首落点与删项还焦（296 P1）：此前音乐三页零初始
  // 焦点、删歌单/音源焦点掉 scope 或位置复用到下一项删除钮。
  final _searchFieldFocus = FocusNode(debugLabel: 'music-search-field');
  final _favoritesFocus = FocusNode(debugLabel: 'music-favorites');
  final _sourcesFirstFocus = FocusNode(debugLabel: 'music-sources-first');
  final _qualityFocus = FocusNode(debugLabel: 'music-quality');
  final _newPlaylistFocus = FocusNode(debugLabel: 'music-new-playlist');
  final _playlistFocus = RemovalFocus();
  final _scriptFocus = RemovalFocus();
  final _tabFocus = [
    for (var i = 0; i < 3; i++) FocusNode(debugLabel: 'music-tab-$i'),
  ];
  final _nodes = <String, FocusNode>{};

  FocusNode _node(String id) =>
      _nodes.putIfAbsent(id, () => FocusNode(debugLabel: 'music-$id'));
  var _lastTab = 0;

  bool get _remote {
    final form = AppScope.formFactorOf(context);
    // PC 全套照 TV：方向键段表同样生效（键盘模式）。
    return AppScope.tvLayoutOf(context) || form == FormFactor.pad;
  }

  String _platform = '';
  bool _playlistMode = false;
  bool _searching = false;
  String? _searchError;
  List<MusicSong> _results = [];
  List<RemotePlaylist> _remotePlaylists = [];

  MusicPlayer get _player => MusicPlayer.instance;
  AppRepository get _repository => AppScope.of(context).repository;

  @override
  void initState() {
    super.initState();
    unawaited(_music.load());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _player.bind(_repository, _music);
    final remote = _remote;
    if (_tabsOrNull == null || _tabsRemote != remote) {
      final old = _tabsOrNull;
      final index = old?.index ?? 0;
      old?.removeListener(_onTabChanged);
      old?.dispose();
      _tabsOrNull = TabController(
        length: 3,
        vsync: this,
        initialIndex: index,
        animationDuration: remote ? Duration.zero : kTabScrollDuration,
      );
      _tabsRemote = remote;
      _lastTab = index;
      _tabs.addListener(_onTabChanged);
    }
  }

  @override
  void dispose() {
    _tabsOrNull?.removeListener(_onTabChanged);
    _tabsOrNull?.dispose();
    _keyword.dispose();
    _searchFieldFocus.dispose();
    _favoritesFocus.dispose();
    _sourcesFirstFocus.dispose();
    _qualityFocus.dispose();
    _newPlaylistFocus.dispose();
    _playlistFocus.dispose();
    _scriptFocus.dispose();
    for (final node in _tabFocus) {
      node.dispose();
    }
    for (final node in _nodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  /// 切 tab 后旧 tab 内容被 ExcludeFocus 排除，焦点若在旧
  /// 内容里会掉回 scope：落到新 tab 首落点。焦点在 TabBar
  /// 上（方向键切 tab 的常态）不抢，下键进内容即可。
  void _onTabChanged() {
    if (_tabs.index == _lastTab) return;
    _lastTab = _tabs.index;
    if (!_remote) return;
    refocusIfLost(switch (_tabs.index) {
      1 => _favoritesFocus,
      // 非管理员导入钮真禁用，首落点改音质胶囊。
      2 => widget.store.profile.admin ? _sourcesFirstFocus : _qualityFocus,
      _ => _searchFieldFocus,
    });
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _search() async {
    final keyword = _keyword.text.trim();
    if (keyword.isEmpty || _searching) return;
    setState(() {
      _searching = true;
      _searchError = null;
    });
    try {
      if (_playlistMode) {
        _remotePlaylists = await PlatformSearch.searchPlaylists(
          keyword,
          platform: _platform,
        );
        _results = [];
      } else {
        _results = await PlatformSearch.search(keyword, platform: _platform);
        _remotePlaylists = [];
      }
      if (_results.isEmpty && _remotePlaylists.isEmpty) {
        _searchError = tr('没有找到结果');
      }
    } catch (_) {
      _searchError = tr('搜索失败，请检查网络后重试');
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    // TV/pad 遥控接页键逐格走（残留 P1：音乐主页此前无
    // handler，长列表靠全局遍历折叠处卡死、串相邻 tab）；
    // 手机/PC 窗口不接。搜索框左右移光标由 remotePageKey
    // 内 textFieldKeepsKey 保护。
    final form = AppScope.formFactorOf(context);
    final remote = AppScope.tvLayoutOf(context) || form == FormFactor.pad;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        if (!remote) return KeyEventResult.ignored;
        // 显式分区：页签行 → 当前签内容逐行（搜索行/胶囊
        // 行/歌曲行、歌单行、音源行）→ 迷你播放条行；
        // 左边缘交外层回侧栏。
        return tvSectionPageKey(context, event, leftEdgeIgnored: true);
      },
      child: Scaffold(
        backgroundColor: V3.bgPrimary,
        body: SafeArea(
          bottom: false,
          child: ListenableBuilder(
            listenable: Listenable.merge([_music, _player, _tabs]),
            builder: (context, _) => PageContentCap(
              child: Column(
                children: [
                  PageHeader(title: tr('听歌'), showBack: true),
                  // 遥控页签行焦点落哪签切哪签；手机/PC TabBar 不动。
                  if (remote)
                    TvTabRow(
                      labels: [tr('搜索'), tr('歌单'), tr('音源')],
                      index: _tabs.index,
                      focusNodes: _tabFocus,
                      expand: true,
                      labelColor: V3.textPrimary,
                      unselectedColor: V3.textTertiary,
                      indicatorColor: V3.accentSolid,
                      onSelect: (index) => _tabs.index = index,
                    )
                  else
                    TabBar(
                      controller: _tabs,
                      labelStyle: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                      unselectedLabelStyle: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                      ),
                      labelColor: V3.textPrimary,
                      unselectedLabelColor: V3.textTertiary,
                      indicatorColor: V3.accentSolid,
                      tabs: [
                        Tab(text: tr('搜索')),
                        Tab(text: tr('歌单')),
                        Tab(text: tr('音源')),
                      ],
                    ),
                  Expanded(
                    child: TabBarView(
                      controller: _tabs,
                      children: [
                        // 遥控形态相邻 tab 页会被预构建，不排除方向
                        // 键候选会串到屏外相邻页（下载页同口径）。
                        for (final (index, tab) in [
                          _searchTab(),
                          _playlistsTab(),
                          _sourcesTab(),
                        ].indexed)
                          if (remote)
                            ExcludeFocus(
                              excluding: index != _tabs.index,
                              child: tab,
                            )
                          else
                            tab,
                      ],
                    ),
                  ),
                  if (_player.hasCurrent) _miniBar(),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _miniBar() {
    final song = _player.current!;
    return InkWell(
      focusNode: _node('mini-bar'),
      onTap: () => openPage<void>(
        context,
        (_) => MusicPlayerPage(store: widget.store, music: _music),
      ),
      child: Container(
        margin: const EdgeInsets.fromLTRB(12, 6, 12, 12),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: V3.bgCard,
          borderRadius: BorderRadius.circular(V3.radiusCard),
          border: Border.all(color: V3.borderDefault),
        ),
        child: Row(
          children: [
            _cover(song.img, 44),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    song.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: V3.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    _player.error ?? song.singer,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: V3.textTertiary,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            // loading 期不把正聚焦的播放钮换成 spinner 拆焦：
            // 同一按钮换图标、busy 拦动作保焦（296 P1）。
            IconButton(
              focusNode: _node('mini-play'),
              icon: _player.loading
                  ? const SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(
                      _player.playing
                          ? Icons.pause_circle_filled
                          : Icons.play_circle_filled,
                      color: V3.accentSolid,
                      size: 36,
                    ),
              onPressed: _player.loading
                  ? () {}
                  : () => unawaited(_player.toggle()),
            ),
            IconButton(
              focusNode: _node('mini-next'),
              icon: const Icon(Icons.skip_next, color: V3.textSecondary),
              onPressed: () => unawaited(_player.next()),
            ),
          ],
        ),
      ),
    );
  }

  Widget _cover(String url, double size) => ClipRRect(
    borderRadius: BorderRadius.circular(10),
    child: url.isEmpty
        ? Container(
            width: size,
            height: size,
            color: V3.bgTertiary,
            child: const Icon(Icons.music_note, color: V3.textTertiary),
          )
        : Image.network(
            url,
            width: size,
            height: size,
            fit: BoxFit.cover,
            cacheWidth: (size * 3).round(),
            errorBuilder: (_, _, _) => Container(
              width: size,
              height: size,
              color: V3.bgTertiary,
              child: const Icon(Icons.music_note, color: V3.textTertiary),
            ),
          ),
  );

  // ---- 搜索 ----

  Widget _searchTab() => Column(
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Row(
          children: [
            Expanded(
              child: FormTextField(
                controller: _keyword,
                focusNode: _searchFieldFocus,
                autofocus: _remote,
                decoration: InputDecoration(
                  hintText: tr('搜索歌曲、歌手'),
                  prefixIcon: const Icon(Icons.search),
                  isDense: true,
                ),
                onSubmitted: (_) => unawaited(_search()),
              ),
            ),
            const SizedBox(width: 8),
            // busy 保焦：搜索中禁用正聚焦的搜索钮会掉焦。
            BusyButton(
              focusNode: _node('search-button'),
              busy: _searching,
              onPressed: () => unawaited(_search()),
              child: Text(_searching ? tr('搜索中') : tr('搜索')),
            ),
          ],
        ),
      ),
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(
          spacing: 8,
          children: [
            V3Chip(
              focusNode: _node('chip-songs'),
              label: tr('歌曲'),
              selected: !_playlistMode,
              onTap: () => setState(() => _playlistMode = false),
            ),
            V3Chip(
              focusNode: _node('chip-playlists'),
              label: tr('歌单'),
              selected: _playlistMode,
              onTap: () => setState(() => _playlistMode = true),
            ),
            const SizedBox(width: 8),
            V3Chip(
              focusNode: _node('chip-all'),
              label: tr('全部'),
              selected: _platform.isEmpty,
              onTap: () => setState(() => _platform = ''),
            ),
            for (final entry in musicPlatforms.entries)
              if (entry.key != 'mg')
                V3Chip(
                  focusNode: _node('chip-${entry.key}'),
                  label: entry.value,
                  selected: _platform == entry.key,
                  onTap: () => setState(() => _platform = entry.key),
                ),
          ],
        ),
      ),
      const SizedBox(height: 8),
      if (_searching) const LinearProgressIndicator(minHeight: 2),
      Expanded(child: _searchBody()),
    ],
  );

  Widget _searchBody() {
    // loading 不整页替换：旧结果保留（正聚焦的结果行不被
    // 拆），顶部细进度条提示；无旧结果才整页 spinner，
    // 此时焦点在搜索框/搜索钮上（busy 保焦）不悬空。
    if (_searching && _results.isEmpty && _remotePlaylists.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_searchError != null) {
      return Center(
        child: Text(
          _searchError!,
          style: const TextStyle(color: V3.textTertiary),
        ),
      );
    }
    if (_playlistMode) {
      if (_remotePlaylists.isEmpty) return _emptyHint();
      return ListView.builder(
        itemCount: _remotePlaylists.length,
        itemBuilder: (context, index) {
          final playlist = _remotePlaylists[index];
          return ListTile(
            key: ValueKey('remote-playlist-${playlist.source}-${playlist.id}'),
            focusNode: _node('remote-${playlist.source}-${playlist.id}'),
            leading: _cover(playlist.cover, 48),
            title: Text(
              playlist.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: V3.textPrimary),
            ),
            subtitle: Text(
              tr('{0} 首 · {1} · {2}', [
                playlist.count,
                musicPlatforms[playlist.source] ?? playlist.source,
                playlist.author,
              ]),
              style: const TextStyle(color: V3.textTertiary, fontSize: 12),
            ),
            onTap: () => unawaited(_openRemotePlaylist(playlist)),
          );
        },
      );
    }
    if (_results.isEmpty) return _emptyHint();
    return _songList(_results);
  }

  Widget _emptyHint() => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Text(
        _music.scripts.isEmpty ? tr('先到「音源」导入落雪音源脚本，再搜索播放') : tr('输入关键词搜索歌曲'),
        textAlign: TextAlign.center,
        style: const TextStyle(color: V3.textTertiary),
      ),
    ),
  );

  Future<void> _openRemotePlaylist(RemotePlaylist playlist) async {
    try {
      final songs = await PlatformSearch.playlistSongs(playlist);
      if (!mounted) return;
      if (songs.isEmpty) {
        _toast(tr('歌单加载失败'));
        return;
      }
      await openPage<void>(
        context,
        (_) => _PlaylistSongsPage(
          title: playlist.name,
          songs: songs,
          music: _music,
          player: _player,
          onSave: () {
            final created = _music.createPlaylist(playlist.name);
            for (final song in songs) {
              _music.addToPlaylist(created.id, song);
            }
            _toast(tr('已保存到我的歌单'));
          },
        ),
      );
    } catch (_) {
      _toast(tr('歌单加载失败'));
    }
  }

  Widget _songList(List<MusicSong> songs) => ListView.builder(
    itemCount: songs.length,
    itemBuilder: (context, index) => _songTile(
      songs[index],
      () => unawaited(_player.playQueue(songs, index)),
    ),
  );

  Widget _songTile(MusicSong song, VoidCallback onPlay) {
    final active = _player.current?.key == song.key;
    return ListTile(
      key: ValueKey('song-${song.key}'),
      focusNode: _node('song-${song.key}'),
      leading: _cover(song.img, 48),
      title: Text(
        song.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: active ? V3.accentSolid : V3.textPrimary,
          fontWeight: active ? FontWeight.w700 : FontWeight.w500,
        ),
      ),
      subtitle: Text(
        [
          song.singer,
          if (song.albumName.isNotEmpty) song.albumName,
          song.platformName,
          if (song.durationText.isNotEmpty) song.durationText,
        ].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: V3.textTertiary, fontSize: 12),
      ),
      trailing: TvPopupMenuButton<String>(
        focusNode: _node('song-menu-${song.key}'),
        icon: const Icon(Icons.more_vert, color: V3.textTertiary),
        onSelected: (value) {
          if (value == 'favorite') {
            _music.toggleFavorite(song);
            _toast(_music.isFavorite(song) ? tr('已收藏') : tr('已取消收藏'));
          } else if (value == 'playlist') {
            unawaited(_pickPlaylist(song));
          }
        },
        itemBuilder: (_) => [
          PopupMenuItem(
            value: 'favorite',
            child: Text(_music.isFavorite(song) ? tr('取消收藏') : tr('收藏')),
          ),
          PopupMenuItem(value: 'playlist', child: Text(tr('加入歌单'))),
        ],
      ),
      onTap: onPlay,
    );
  }

  Future<void> _pickPlaylist(MusicSong song) async {
    final chosen = await showModalBottomSheet<String>(
      context: context,
      builder: (context) {
        // 歌单多时原 Column 罗列溢出屏外、遥控够不到底部，
        // 且无 autofocus 打开不知焦点在哪（283 自审 P0
        // 同类）。限高可滚动列表 + 遥控形态 autofocus 首项
        // + remotePageKey 逐格（240 放宽/先滚再找，下键
        // 不在折叠处卡死）；手机/PC 触摸鼠标不变。
        final remote =
            AppScope.tvLayoutOf(context) ||
            AppScope.formFactorOf(context) == FormFactor.pad;
        return SafeArea(
          child: Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: (_, event) =>
                remote ? remotePageKey(context, event) : KeyEventResult.ignored,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.7,
              ),
              child: ListView(
                shrinkWrap: true,
                children: [
                  ListTile(
                    autofocus: remote,
                    leading: const Icon(Icons.add),
                    title: Text(tr('新建歌单')),
                    onTap: () => Navigator.pop(context, ''),
                  ),
                  for (final playlist in _music.playlists)
                    ListTile(
                      leading: const Icon(Icons.queue_music),
                      title: Text(playlist.name),
                      subtitle: Text(tr('{0} 首', [playlist.songs.length])),
                      onTap: () => Navigator.pop(context, playlist.id),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
    if (chosen == null || !mounted) return;
    var playlistId = chosen;
    if (playlistId.isEmpty) {
      final name = await _promptText(tr('新建歌单'), tr('歌单名称'));
      if (name == null || name.trim().isEmpty) return;
      playlistId = _music.createPlaylist(name.trim()).id;
    }
    _toast(
      _music.addToPlaylist(playlistId, song) ? tr('已加入歌单') : tr('歌单里已有这首歌'),
    );
  }

  Future<String?> _promptText(
    String title,
    String hint, {
    String initial = '',
    ValueChanged<String>? onChanged,
    bool scan = false,
  }) async {
    final controller = TextEditingController(text: initial);
    // 输入即自动保存（防抖落盘）：取消/导入失败也不用重打地址。
    Timer? debounce;
    void changed(String value) {
      if (onChanged == null) return;
      debounce?.cancel();
      debounce = Timer(
        const Duration(milliseconds: 500),
        () => onChanged(value),
      );
    }

    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: FormTextField(
          controller: controller,
          autofocus: true,
          url: onChanged != null,
          // TV 长链接扫码首选（310）：链接导入此前没传
          // scanStore，电视上只能遥控逐格打长地址；与影视
          // 配置/模块地址同口径手动输入+扫码钮。歌单名等
          // 短文本不传，不多出扫码钮。
          scanStore: scan ? widget.store : null,
          scanTitle: scan ? title : null,
          scanHint: scan
              ? tr('粘贴音源脚本链接，点发送后电视自动导入。仅导入信任的来源。')
              : null,
          scanPlaceholder: scan ? 'https://…' : null,
          decoration: InputDecoration(hintText: hint),
          onChanged: changed,
          onSubmitted: (value) => Navigator.pop(context, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: Text(tr('确定')),
          ),
        ],
      ),
    );
    debounce?.cancel();
    // 关弹窗时把最后输入 flush 落盘，不等防抖；清空也要
    // 落盘（296 P2 清空输入无法保存清除），不只存非空。
    onChanged?.call(controller.text);
    return result;
  }

  // ---- 歌单 ----

  Widget _playlistsTab() => ListView(
    padding: const EdgeInsets.symmetric(vertical: 8),
    children: [
      ListTile(
        focusNode: _favoritesFocus,
        leading: const Icon(Icons.favorite, color: V3.accentSolid),
        title: Text(tr('我的收藏'), style: const TextStyle(color: V3.textPrimary)),
        subtitle: Text(
          tr('{0} 首', [_music.favorites.length]),
          style: const TextStyle(color: V3.textTertiary, fontSize: 12),
        ),
        onTap: () => openPage<void>(
          context,
          (_) => _PlaylistSongsPage(
            title: tr('我的收藏'),
            songs: _music.favorites,
            music: _music,
            player: _player,
            favorites: true,
          ),
        ),
      ),
      for (final playlist in _music.playlists)
        ListTile(
          key: ValueKey('playlist-${playlist.id}'),
          focusNode: _playlistFocus.nodeFor(playlist.id),
          leading: const Icon(Icons.queue_music, color: V3.textSecondary),
          title: Text(
            playlist.name,
            style: const TextStyle(color: V3.textPrimary),
          ),
          subtitle: Text(
            tr('{0} 首', [playlist.songs.length]),
            style: const TextStyle(color: V3.textTertiary, fontSize: 12),
          ),
          trailing: IconButton(
            focusNode: _node('playlist-delete-${playlist.id}'),
            icon: const Icon(Icons.delete_outline, color: V3.textTertiary),
            onPressed: () {
              final ids = [for (final item in _music.playlists) item.id];
              _music.removePlaylist(playlist.id);
              // 落相邻歌单行（不是其删除钮），无存活落新建钮。
              _playlistFocus.refocusAfterRemoval(
                idsBefore: ids,
                removedId: playlist.id,
                fallback: _newPlaylistFocus,
              );
            },
          ),
          onTap: () => openPage<void>(
            context,
            (_) => _PlaylistSongsPage(
              title: playlist.name,
              songs: playlist.songs,
              music: _music,
              player: _player,
              playlistId: playlist.id,
            ),
          ),
        ),
      Padding(
        padding: const EdgeInsets.all(16),
        child: OutlinedButton.icon(
          focusNode: _newPlaylistFocus,
          icon: const Icon(Icons.add),
          label: Text(tr('新建歌单')),
          onPressed: () async {
            final name = await _promptText(tr('新建歌单'), tr('歌单名称'));
            if (name != null && name.trim().isNotEmpty) {
              _music.createPlaylist(name.trim());
            }
          },
        ),
      ),
    ],
  );

  // ---- 音源 ----

  Widget _sourcesTab() {
    final admin = widget.store.profile.admin;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          tr('兼容落雪音乐（LX Music）自定义音源脚本。脚本可访问任意公网网站，请只导入你信任的来源。'),
          style: const TextStyle(color: V3.textTertiary, fontSize: 14),
        ),
        const SizedBox(height: 12),
        Row(
          spacing: 8,
          children: [
            Expanded(
              child: FilledButton.icon(
                focusNode: _sourcesFirstFocus,
                icon: const Icon(Icons.content_paste),
                label: Text(tr('粘贴脚本')),
                onPressed: admin ? () => unawaited(_importPaste()) : null,
              ),
            ),
            Expanded(
              child: OutlinedButton.icon(
                focusNode: _node('import-link'),
                icon: const Icon(Icons.link),
                label: Text(tr('链接导入')),
                onPressed: admin ? () => unawaited(_importUrl()) : null,
              ),
            ),
            Expanded(
              child: OutlinedButton.icon(
                focusNode: _node('import-file'),
                icon: const Icon(Icons.folder_open),
                label: Text(tr('文件导入')),
                onPressed: admin ? () => unawaited(_importFile()) : null,
              ),
            ),
          ],
        ),
        if (!admin)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              tr('仅管理员可导入音源'),
              style: const TextStyle(color: V3.textTertiary, fontSize: 12),
            ),
          ),
        const SizedBox(height: 16),
        Row(
          children: [
            Text(tr('音质'), style: const TextStyle(color: V3.textPrimary)),
            const SizedBox(width: 12),
            for (final (index, quality) in musicQualities.indexed)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: V3Chip(
                  focusNode: index == 0
                      ? _qualityFocus
                      : _node('quality-$quality'),
                  label: quality,
                  selected: _music.quality == quality,
                  onTap: () => _music.setQuality(quality),
                ),
              ),
          ],
        ),
        const SizedBox(height: 16),
        if (_music.scripts.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Text(
              tr('还没有音源脚本'),
              textAlign: TextAlign.center,
              style: const TextStyle(color: V3.textTertiary),
            ),
          ),
        for (final script in _music.scripts)
          Card(
            key: ValueKey('script-${script.id}'),
            color: V3.bgCard,
            child: ListTile(
              focusNode: _scriptFocus.nodeFor(script.id),
              // 行本身可聚焦作删项还焦落点；点按/OK 切换
              // 启用与行尾开关同效（308 审计：此前空动作，
              // TV 落焦按 OK 无反应像死钮）。无 onTap 的
              // ListTile 不进焦点遍历，还焦会落空。
              onTap: () => _music.setScriptEnabled(script.id, !script.enabled),
              title: Text(
                script.name,
                style: const TextStyle(color: V3.textPrimary),
              ),
              subtitle: Text(
                [
                  if (script.version.isNotEmpty) 'v${script.version}',
                  if (script.author.isNotEmpty) script.author,
                  script.platformSummary,
                  if (script.sourceUrl.isNotEmpty) script.sourceUrl,
                ].join(' · '),
                style: const TextStyle(color: V3.textTertiary, fontSize: 12),
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Switch(
                    focusNode: _node('script-switch-${script.id}'),
                    value: script.enabled,
                    onChanged: (value) =>
                        _music.setScriptEnabled(script.id, value),
                  ),
                  IconButton(
                    focusNode: _node('script-delete-${script.id}'),
                    icon: const Icon(
                      Icons.delete_outline,
                      color: V3.textTertiary,
                    ),
                    onPressed: admin
                        ? () {
                            final ids = [
                              for (final item in _music.scripts) item.id,
                            ];
                            _music.removeScript(script.id);
                            _scriptFocus.refocusAfterRemoval(
                              idsBefore: ids,
                              removedId: script.id,
                              fallback: _sourcesFirstFocus,
                            );
                          }
                        : null,
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Future<void> _importScript(String script, {String sourceUrl = ''}) async {
    if (script.trim().isEmpty) return;
    try {
      final result = await _repository.lxInit(script);
      final info = result['info'] is Map
          ? Map<String, Object?>.from(result['info'] as Map)
          : const <String, Object?>{};
      _music.upsertScript(
        LxSourceScript(
          id: '${result['id']}',
          name: '${info['name'] ?? tr('未命名音源')}',
          version: '${info['version'] ?? ''}',
          author: '${info['author'] ?? ''}',
          description: '${info['description'] ?? ''}',
          script: script,
          sourceUrl: sourceUrl,
          sources: result['sources'] is Map
              ? {
                  for (final entry in (result['sources'] as Map).entries)
                    '${entry.key}': entry.value is Map
                        ? Map<String, Object?>.from(entry.value as Map)
                        : <String, Object?>{},
                }
              : const {},
        ),
      );
      _toast(tr('音源导入成功'));
    } catch (failure) {
      _toast(failure is AppFailure ? failure.message : '$failure');
    }
  }

  Future<void> _importPaste() async {
    final controller = TextEditingController();
    final script = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('粘贴音源脚本')),
        content: SizedBox(
          width: 520,
          child: FormTextField(
            controller: controller,
            autofocus: true,
            multiline: true,
            decoration: InputDecoration(
              hintText: tr('把落雪音源脚本全文粘贴到这里'),
              // PC/手机长文本可见粘贴钮（310）；TV 不进字段内小钮。
              suffixIcon: AppScope.of(context).television
                  ? null
                  : PasteSuffixButton(controller: controller, multiline: true),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: Text(tr('导入')),
          ),
        ],
      ),
    );
    if (script != null) await _importScript(script);
  }

  Future<void> _importUrl() async {
    final url = await _promptText(
      tr('链接导入'),
      tr('音源脚本链接'),
      initial: _music.lastSourceUrl,
      onChanged: _music.setLastSourceUrl,
      scan: true,
    );
    if (url == null || url.trim().isEmpty) return;
    // 确认即先保存地址，下载/导入失败下次打开还在。
    _music.setLastSourceUrl(url);
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 10);
      try {
        final request = await client.getUrl(Uri.parse(url.trim()));
        final response = await request.close().timeout(
          const Duration(seconds: 20),
        );
        final script = await response.transform(utf8.decoder).join();
        await _importScript(script, sourceUrl: url.trim());
      } finally {
        client.close(force: true);
      }
    } catch (_) {
      _toast(tr('下载音源脚本失败'));
    }
  }

  Future<void> _importFile() async {
    try {
      final file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: ['js', 'txt'],
      );
      if (file == null) return;
      final bytes = await file.readAsBytes();
      await _importScript(utf8.decode(bytes));
    } catch (_) {
      _toast(tr('读取音源文件失败'));
    }
  }
}

/// 歌单歌曲列表（本地歌单/收藏/平台歌单共用）。
/// 本地歌单/收藏听 MusicStore 派生当前歌曲：此前拿打开时
/// 的快照列表，删歌后页面不更新、焦点还停在已删行位置
/// 复用到下一首（296 P1）。平台歌单用传入快照。
class _PlaylistSongsPage extends StatefulWidget {
  const _PlaylistSongsPage({
    required this.title,
    required this.songs,
    required this.music,
    required this.player,
    this.playlistId,
    this.favorites = false,
    this.onSave,
  });

  final String title;
  final List<MusicSong> songs;
  final MusicStore music;
  final MusicPlayer player;
  final String? playlistId;
  final bool favorites;
  final VoidCallback? onSave;

  @override
  State<_PlaylistSongsPage> createState() => _PlaylistSongsPageState();
}

class _PlaylistSongsPageState extends State<_PlaylistSongsPage> {
  final _songFocus = RemovalFocus();
  final _playAllFocus = FocusNode(debugLabel: 'music-play-all');
  final _removeNodes = <String, FocusNode>{};
  final _emptyFocus = FocusNode(debugLabel: 'music-playlist-empty');
  final _saveFocus = FocusNode(debugLabel: 'music-playlist-save');

  List<MusicSong> get _songs {
    if (widget.favorites) return widget.music.favorites;
    final id = widget.playlistId;
    if (id != null) {
      for (final playlist in widget.music.playlists) {
        if (playlist.id == id) return playlist.songs;
      }
      return const [];
    }
    return widget.songs;
  }

  @override
  void dispose() {
    _songFocus.dispose();
    _emptyFocus.dispose();
    _saveFocus.dispose();
    _playAllFocus.dispose();
    for (final node in _removeNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final form = AppScope.formFactorOf(context);
    final remote = AppScope.tvLayoutOf(context) || form == FormFactor.pad;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        if (!remote) return KeyEventResult.ignored;
        // 显式分区：头行（保存/播放全部）→ 歌曲逐行。
        return tvSectionPageKey(context, event, leftEdgeIgnored: true);
      },
      child: Scaffold(
        backgroundColor: V3.bgPrimary,
        body: SafeArea(
          child: ListenableBuilder(
            listenable: Listenable.merge([widget.music, widget.player]),
            builder: (context, _) {
              final songs = _songs;
              return Column(
                children: [
                  PageHeader(
                    title: widget.title,
                    actions: [
                      if (widget.onSave != null)
                        IconButton(
                          focusNode: _saveFocus,
                          icon: const Icon(Icons.bookmark_add_outlined),
                          tooltip: tr('保存到我的歌单'),
                          onPressed: widget.onSave,
                        ),
                      if (songs.isNotEmpty)
                        IconButton(
                          focusNode: _playAllFocus,
                          icon: const Icon(Icons.play_arrow),
                          tooltip: tr('播放全部'),
                          onPressed: () =>
                              unawaited(widget.player.playQueue(songs, 0)),
                        ),
                    ],
                  ),
                  Expanded(
                    child: songs.isEmpty
                        // 空态落点：无歌曲行时焦点停空态文字，
                        // 不掉 scope 让方向键全死（296 P1）。
                        ? Center(
                            child: FocusRing(
                              radius: 12,
                              scale: 1,
                              child: Focus(
                                focusNode: _emptyFocus,
                                autofocus: remote,
                                child: Padding(
                                  padding: const EdgeInsets.all(8),
                                  child: Text(
                                    tr('歌单是空的'),
                                    style: const TextStyle(
                                      color: V3.textTertiary,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          )
                        : ListView.builder(
                            itemCount: songs.length,
                            itemBuilder: (context, index) {
                              final song = songs[index];
                              final active =
                                  widget.player.current?.key == song.key;
                              return ListTile(
                                key: ValueKey('playlist-song-${song.key}'),
                                focusNode: _songFocus.nodeFor(song.key),
                                // 遥控首焦落第一首；只首挂生效，
                                // 删歌还焦走 RemovalFocus 不抢。
                                autofocus: remote && index == 0,
                                leading: Text(
                                  '${index + 1}',
                                  style: const TextStyle(
                                    color: V3.textTertiary,
                                  ),
                                ),
                                title: Text(
                                  song.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: active
                                        ? V3.accentSolid
                                        : V3.textPrimary,
                                  ),
                                ),
                                subtitle: Text(
                                  '${song.singer} · ${song.platformName}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: V3.textTertiary,
                                    fontSize: 12,
                                  ),
                                ),
                                trailing: widget.playlistId == null
                                    ? null
                                    : IconButton(
                                        focusNode: _removeNodes.putIfAbsent(
                                          song.key,
                                          () => FocusNode(
                                            debugLabel:
                                                'music-remove-${song.key}',
                                          ),
                                        ),
                                        icon: const Icon(
                                          Icons.remove_circle_outline,
                                          color: V3.textTertiary,
                                        ),
                                        onPressed: () {
                                          final ids = [
                                            for (final item in songs) item.key,
                                          ];
                                          widget.music.removeFromPlaylist(
                                            widget.playlistId!,
                                            song,
                                          );
                                          _songFocus.refocusAfterRemoval(
                                            idsBefore: ids,
                                            removedId: song.key,
                                            fallback: _emptyFocus,
                                          );
                                        },
                                      ),
                                onTap: () => unawaited(
                                  widget.player.playQueue(songs, index),
                                ),
                              );
                            },
                          ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
