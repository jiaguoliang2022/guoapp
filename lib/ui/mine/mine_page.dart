import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../download_converter.dart';
import '../../merge_queue.dart';
import '../../download_overview.dart';
import '../../follow_updater.dart';
import '../../listen/listen_page.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../remote/scan_push_page.dart';
import '../../reserve/reserve_page.dart';
import '../../stats/watch_stats_page.dart';
import '../app_scope.dart';
import '../detail/detail_page.dart';
import '../downloads/downloads_page.dart';
import '../follow/follow_page.dart';
import '../history/history_page.dart';
import '../modules/modules_page.dart';
import '../music/music_page.dart';
import '../shell/app_shell.dart';
import '../settings/settings_page.dart';
import '../swipe/swipe_feed_page.dart';
import '../settings/settings_sections.dart';
import '../widgets/bar_button.dart';
import '../widgets/drama_grid.dart';
import '../widgets/drama_tile.dart';
import '../widgets/focus_ring.dart';
import '../widgets/page_header.dart';
import '../widgets/tv_focus_sections.dart';
import '../widgets/group_card.dart';
import '../v3/v3_tokens.dart';

class MinePage extends StatelessWidget {
  const MinePage({
    super.key,
    required this.store,
    required this.downloads,
    required this.converter,
    required this.merges,
    required this.entryFocus,
    required this.onExitUp,
    this.followUpdater,
  });
  final LocalStore store;
  final DownloadOverview downloads;
  final DownloadConverter converter;
  final MergeQueue merges;
  final FocusNode entryFocus;
  final VoidCallback onExitUp;

  /// TV「追剧」瓷砖 push 追剧页时透传壳层更新器，
  /// 手动刷新钮与自动更新都保留（与原追剧 tab 同源）。
  final FollowUpdater? followUpdater;

  bool get _v3 => store.v3Ui;

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: _v3 ? V3.bgPrimary : null,
    body: SafeArea(
      bottom: false,
      child: ListenableBuilder(
        listenable: store,
        // 版式认 tvLayout：PC A 方案走 TV「我的」版式。
        builder: (context, _) => switch (AppScope.tvLayoutOf(context)
            ? FormFactor.television
            : AppScope.formFactorOf(context)) {
          FormFactor.phone => _phone(context),
          FormFactor.pad || FormFactor.window => _wide(context),
          FormFactor.television => _television(context),
        },
      ),
    ),
  );

  void _openHistory(BuildContext context) =>
      openPage<void>(context, (_) => HistoryPage(store: store));

  /// TV 追剧不再是 tab，入口收进「我的」瓷砖 push 打开
  /// （下载/设置已在侧栏，瓷砖不再重复一份）。
  void _openFollow(BuildContext context) => openPage<void>(
    context,
    (_) => FollowPage(store: store, updater: followUpdater),
  );

  /// 最近观看自动换源标注（与历史页同文案），未换源不显示。
  Widget? _historyNote({EdgeInsetsGeometry? padding}) {
    final note = store.historyAutoSwitchNote;
    if (note == null || store.history.isEmpty) return null;
    return Padding(
      padding: padding ?? EdgeInsets.zero,
      child: Row(
        spacing: 5,
        children: [
          const Icon(Icons.swap_horiz_rounded, size: 15),
          Flexible(child: Text(note, style: const TextStyle(fontSize: 13))),
        ],
      ),
    );
  }

  /// 下载页自带侧栏（302）：OK 切其他入口以 result 回来
  /// 分发（发现/我的切 tab、推荐/设置 push），普通返回
  /// 不动作、焦点由壳层还焦口径接管。
  Future<void> _openDownloads(BuildContext context) async {
    final destination = await openPage<TvSideDestination>(
      context,
      (_) => DownloadsPage(
        store: store,
        downloads: downloads,
        converter: converter,
        merges: merges,
      ),
    );
    if (!context.mounted) return;
    switch (destination) {
      case TvSideDestination.explore:
        AppShellState.of(context)?.selectTab(AppTab.explore);
      case TvSideDestination.mine:
        AppShellState.of(context)?.selectTab(AppTab.mine);
      case TvSideDestination.recommend:
        await openPage<void>(
          context,
          (_) => SwipeFeedPage(store: store),
          target: ('swipe-feed', null),
        );
      case TvSideDestination.settings:
        await openPage<void>(
          context,
          (_) => SettingsPage(store: store),
          target: ('settings', null),
        );
      case TvSideDestination.downloads || null:
        break;
    }
  }

  Widget _userCard(BuildContext context) =>
      _UserCard(store: store, v3: _v3, onTap: () => openUsers(context, store));

  void _openModules(BuildContext context) =>
      openPage<void>(context, (_) => ModulesPage(store: store));

  Future<void> _openSettings(BuildContext context, [SettingsGroup? group]) =>
      openPage<void>(
        context,
        (_) => SettingsPage(store: store, initialGroup: group),
        target: ('settings', group),
      );

  /// 页顶齿轮直达设置页（手机「我的」页顶栏；TV/PC 设置在
  /// 壳层侧栏，口径一致：齿轮=设置，「我的」=个人中心）。
  Widget _settingsGear(BuildContext context) => BarButton(
    icon: Icons.settings_outlined,
    tooltip: tr('设置'),
    onPressed: () => _openSettings(context),
  );

  void _openMusic(BuildContext context) =>
      openPage<void>(context, (_) => MusicPage(store: store));

  void _openListen(BuildContext context) =>
      openPage<void>(context, (_) => ListenPage(store: store));

  void _openReserve(BuildContext context) =>
      openPage<void>(context, (_) => ReservePage(store: store));

  void _openStats(BuildContext context) =>
      openPage<void>(context, (_) => WatchStatsPage(store: store));

  void _openScanPush(BuildContext context) =>
      openPage<void>(context, (_) => ScanPushPage(store: store));

  /// 入口分组（短剧之家「我的」）：我的 / 娱乐 / 设置，玻璃分组卡 +
  /// 彩色圆图标 + 行分隔；经典模式保持单卡列表。听歌在娱乐组；
  /// 影视配置不在这里，统一在模块页「影视配置」页签。
  Widget _entries(BuildContext context) {
    final phone = AppScope.formFactorOf(context) == FormFactor.phone;
    // V3 分组对齐参考图「设置」页：我的（我的下载/观看统计/本机用户）→
    // 播放（播放偏好/弹幕）→ 娱乐 → 设置。模块/预约等糖果
    // 独有入口保留在组内，手机与宽屏都有行入口。
    final groups = <(String, List<Widget>)>[
      (
        tr('我的'),
        [
          // V3 手机「我的」无最近观看排（靠底栏 tab）；关掉历史 tab
          // 后这里补入口，否则设置里承诺的「我的」里打开无处可点。
          if (_v3 && phone && !store.historyTab)
            _Entry(
              icon: Icons.history_rounded,
              title: tr('最近观看'),
              color: const Color(0xFF0EA5E9),
              v3: _v3,
              onTap: () => _openHistory(context),
            ),
          // 无下载权限也保留入口（标注无权限，点进去有明确说明），
          // 与用户编辑里「下载入口置灰」的说法一致，不让入口凭空消失。
          _Entry(
            icon: Icons.download_rounded,
            title: _v3 ? tr('我的下载') : tr('下载'),
            color: const Color(0xFF8B5CF6),
            v3: _v3,
            trailing: store.canDownload ? null : tr('无权限'),
            onTap: () => _openDownloads(context),
          ),
          _Entry(
            icon: Icons.show_chart_rounded,
            title: tr('观看统计'),
            color: const Color(0xFF38BDF8),
            v3: _v3,
            onTap: () => _openStats(context),
          ),
          // 宽屏顶部已有用户卡（同为打开本机用户），行入口只在手机保留。
          if (_v3 && phone)
            _Entry(
              icon: Icons.people_outline_rounded,
              title: tr('本机用户'),
              color: const Color(0xFFF59E0B),
              v3: _v3,
              trailing: store.profile.admin ? tr('管理员') : tr('普通用户'),
              onTap: () => openUsers(context, store),
            ),
          if (store.profile.admin)
            _Entry(
              icon: Icons.extension_outlined,
              title: tr('模块'),
              color: const Color(0xFF6366F1),
              v3: _v3,
              onTap: () => _openModules(context),
            ),
          _Entry(
            icon: Icons.notifications_active_outlined,
            title: tr('预约'),
            color: const Color(0xFFF59E0B),
            v3: _v3,
            onTap: () => _openReserve(context),
          ),
        ],
      ),
      if (_v3)
        (
          tr('播放'),
          [
            _Entry(
              icon: Icons.play_circle_outline_rounded,
              title: tr('播放偏好'),
              color: const Color(0xFF34C759),
              v3: _v3,
              onTap: () => _openSettings(context, SettingsGroup.playback),
            ),
            _Entry(
              icon: Icons.subtitles_outlined,
              title: tr('弹幕'),
              color: const Color(0xFFF97316),
              v3: _v3,
              trailing: store.playbackPreferences.danmaku ? tr('开') : tr('关'),
              onTap: () => _openSettings(context, SettingsGroup.danmaku),
            ),
          ],
        ),
      (
        tr('娱乐'),
        [
          _Entry(
            icon: Icons.music_note_outlined,
            title: tr('听歌'),
            color: const Color(0xFF34C759),
            v3: _v3,
            onTap: () => _openMusic(context),
          ),
          _Entry(
            icon: Icons.headphones_outlined,
            title: tr('听剧'),
            color: const Color(0xFFEC4899),
            v3: _v3,
            onTap: () => _openListen(context),
          ),
          _Entry(
            icon: Icons.qr_code_2_rounded,
            title: tr('扫码推送'),
            color: const Color(0xFF14B8A6),
            v3: _v3,
            onTap: () => _openScanPush(context),
          ),
        ],
      ),
      (
        tr('设置'),
        [
          _Entry(
            icon: Icons.settings_outlined,
            title: tr('设置'),
            color: const Color(0xFF6B7280),
            v3: _v3,
            onTap: () => _openSettings(context),
          ),
        ],
      ),
    ];
    if (!_v3) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [for (final (_, entries) in groups) ...entries],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (label, entries) in groups)
          if (entries.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 20, 0, 8),
              child: Text(
                label,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: V3.textTertiary,
                ),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(
                color: V3.glassCard,
                // 参考图分组卡圆角约 20（令牌 radiusCard 24 偏大）。
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: V3.glassCardBorder),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(20),
                child: Column(
                  children: [
                    for (final (index, entry) in entries.indexed) ...[
                      if (index > 0)
                        const Divider(
                          height: 1,
                          indent: 62,
                          color: V3.glassCardBorder,
                        ),
                      entry,
                    ],
                  ],
                ),
              ),
            ),
          ],
      ],
    );
  }

  Widget _poster(
    BuildContext context,
    WatchEntry entry,
    double? width, {
    FocusNode? focusNode,
  }) {
    final drama = entry.drama;
    final total = drama.displayEpisodes;
    return ProgressPoster(
      drama: drama,
      width: width,
      focusNode: focusNode,
      progress: total > 0 ? entry.episode / total : 0,
      caption: total > 0 && entry.episode >= total && entry.finished
          ? tr('已看完')
          : tr('看到第 {0} 集', [entry.episode]),
      tag: SourceSite.byId(drama.source).name,
      onTap: () => openPage<void>(
        context,
        (_) => DetailPage(store: store, drama: drama),
      ),
      contextActions: dramaContextActions(
        context,
        store,
        drama,
        onDetail: () => openPage<void>(
          context,
          (_) => DetailPage(store: store, drama: drama),
        ),
        onPlay: () => openPage<void>(
          context,
          (_) => DetailPage(store: store, drama: drama, autoplay: true),
        ),
      ),
    );
  }

  Widget _phone(BuildContext context) {
    if (_v3) {
      // 「我的」页：页顶标题+齿轮（直达设置）+ 分组玻璃卡
      // （最近观看与追剧是独立底栏 tab，预约在「我的」组内）。
      return ListView(
        // 悬浮底栏 64+上下 padding 16+系统安全区，再加间距，
        // 虚拟键机型最后一组入口不被底栏遮住（与发现页同式）。
        padding: EdgeInsets.only(
          bottom: 110 + ShellTabBar.bottomInsetOf(context),
        ),
        children: [
          PageHeader(title: tr('我的'), actions: [_settingsGear(context)]),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _entries(context),
          ),
        ],
      );
    }
    const width = 100.0;
    final history = store.history.take(20).toList();
    // 标题行锁定位置，不随内容滚动移位/消失。
    return Column(
      children: [
        PageHeader(title: tr('我的'), actions: [_settingsGear(context)]),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.only(bottom: 24),
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _userCard(context),
              ),
              SectionHeader(
                title: tr('最近观看'),
                action: tr('全部'),
                onAction: () => _openHistory(context),
              ),
              ?_historyNote(padding: const EdgeInsets.fromLTRB(16, 0, 16, 6)),
              const SizedBox(height: 6),
              if (history.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16),
                  child: _EmptyHistory(height: 150),
                )
              else
                SizedBox(
                  height: ProgressPoster.extentFor(context, width),
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: history.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 10),
                    itemBuilder: (context, index) =>
                        _poster(context, history[index], width),
                  ),
                ),
              const SizedBox(height: 16),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: _entries(context),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _wide(BuildContext context) {
    final desktop = AppScope.formFactorOf(context) == FormFactor.window;
    final side = desktop ? 360.0 : 340.0;
    final gap = desktop ? 32.0 : 28.0;
    final minimum = desktop ? 140.0 : 120.0;
    final columnGap = desktop ? 18.0 : 16.0;
    final body = _MineWideBody(
      page: this,
      desktop: desktop,
      side: side,
      gap: gap,
    );
    final layout = LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth - 48;
        final split = width >= side + gap + 400;
        final gridWidth = split ? width - side - gap : width;
        final columns = ((gridWidth + columnGap) / (minimum + columnGap))
            .floor()
            .clamp(1, 99);
        return _MineLayoutScope(split: split, columns: columns, child: body);
      },
    );
    // pad 遥控形态同样接页键逐格走（追剧 pad 已接、我的
    // pad 此前无 handler 靠全局遍历串侧栏）；window 鼠标
    // 键盘保持原样不接。
    if (desktop) return layout;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        return tvSectionPageKey(context, event, leftEdgeIgnored: true);
      },
      child: layout,
    );
  }

  Widget _television(BuildContext context) => _TelevisionMine(page: this);

  Widget _historyGrid(
    BuildContext context,
    int columns, {
    required bool desktop,
  }) {
    final columnGap = desktop ? 18.0 : 16.0;
    final rowGap = desktop ? 22.0 : 20.0;
    final history = store.history.take(columns * 2).toList();
    if (history.isEmpty) return const _EmptyHistory(height: 240);
    return Column(
      spacing: rowGap,
      children: [
        for (var start = 0; start < history.length; start += columns)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: columnGap,
            children: [
              for (var index = start; index < start + columns; index++)
                Expanded(
                  child: index < history.length
                      ? _poster(context, history[index], null)
                      : const SizedBox.shrink(),
                ),
            ],
          ),
      ],
    );
  }
}

/// TV「我的」显式分区（糖葫芦版式自写）：最近观看行
/// （≤6 海报 + 全部）/ 瓷砖行一（用户/[模块]/追剧/听歌）/
/// 瓷砖行二（扫码推送/听剧/预约/观看统计）三段节点表，
/// 方向键只走表：行内逐格、上下按列比例落相邻行、上边缘
/// 交壳层回顶栏、左边缘交壳层回侧栏、右/下边缘停住。
/// 无最近观看时首段为空、入口落用户瓷砖（壳层 entryFocus）。
class _TelevisionMine extends StatefulWidget {
  const _TelevisionMine({required this.page});
  final MinePage page;

  @override
  State<_TelevisionMine> createState() => _TelevisionMineState();
}

class _TelevisionMineState extends State<_TelevisionMine> {
  final _posterNodes = <String, FocusNode>{};
  final _allHistory = FocusNode(debugLabel: 'mine-all-history');
  final _entryNodes = <String, FocusNode>{};

  FocusNode _posterNode(String id) =>
      _posterNodes.putIfAbsent(id, () => FocusNode(debugLabel: 'mine-$id'));
  FocusNode _entryNode(String id) =>
      _entryNodes.putIfAbsent(id, () => FocusNode(debugLabel: 'mine-$id'));

  @override
  void dispose() {
    for (final node in _posterNodes.values) {
      node.dispose();
    }
    for (final node in _entryNodes.values) {
      node.dispose();
    }
    _allHistory.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final page = widget.page;
    final store = page.store;
    // 最近观看列数按内容宽算（卡宽目标 ~160，钳 5–10）：
    // 侧栏变窄后 1280 逻辑宽 6 列、1920 逻辑宽 9 列，
    // 不写死 7 列在宽屏留大卡/窄屏挤小卡。
    final screenWidth = MediaQuery.sizeOf(context).width;
    final contentWidth =
        screenWidth - televisionSideBarWidth(screenWidth) - 116;
    // PC 列数按内容宽断点、边距无 overscan；真 TV 原口径。
    final pcTv = AppScope.pcTvLayoutOf(context);
    final columns = pcTv
        ? pcTvGridColumns(contentWidth)
        : ((contentWidth + 20) / 175).floor().clamp(5, 10);
    const gap = 20.0;
    final inset = pcTv ? V3.pageInset(FormFactor.television) : televisionInset;
    final padding = EdgeInsets.fromLTRB(inset, 14, inset, 27);
    final history = store.history;
    final recent = history.take(columns - 1).toList();
    final admin = store.profile.admin;
    // 段表与版式同序登记，handler 只认表不猜几何。
    final sections = <List<FocusNode?>>[
      if (recent.isNotEmpty)
        [
          for (final (index, entry) in recent.indexed)
            index == 0 ? page.entryFocus : _posterNode(entry.drama.id),
          _allHistory,
        ],
      [
        recent.isEmpty ? page.entryFocus : _entryNode('user'),
        if (admin) _entryNode('modules'),
        _entryNode('follow'),
        _entryNode('music'),
      ],
      [
        _entryNode('remote'),
        _entryNode('listen'),
        _entryNode('reserve'),
        _entryNode('stats'),
      ],
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final tile =
            (constraints.maxWidth - padding.horizontal - gap * (columns - 1)) /
            columns;
        final body = SingleChildScrollView(
          padding: padding,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: constraints.maxHeight - padding.vertical,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              spacing: 22,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 14,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        tr('最近观看'),
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    ?page._historyNote(),
                    if (recent.isEmpty)
                      const _EmptyHistory(height: 200)
                    else
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: gap,
                        children: [
                          for (final (index, entry) in recent.indexed)
                            page._poster(
                              context,
                              entry,
                              tile,
                              focusNode: index == 0
                                  ? page.entryFocus
                                  : _posterNode(entry.drama.id),
                            ),
                          SizedBox(
                            width: tile,
                            child: _AllHistoryTile(
                              count: history.length,
                              focusNode: _allHistory,
                              onTap: () => page._openHistory(context),
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
                Row(
                  spacing: 20,
                  children: [
                    Expanded(
                      child: _TelevisionEntry(
                        icon: Icons.person_rounded,
                        primary: true,
                        v3: page._v3,
                        focusNode: recent.isEmpty
                            ? page.entryFocus
                            : _entryNode('user'),
                        title: store.profile.name,
                        subtitle: tr('{0} · 切换用户', [
                          store.profile.admin ? tr('管理员') : tr('普通用户'),
                        ]),
                        onTap: () => openUsers(context, store),
                      ),
                    ),
                    if (admin)
                      Expanded(
                        child: _TelevisionEntry(
                          icon: Icons.extension_outlined,
                          v3: page._v3,
                          color: const Color(0xFF8B5CF6),
                          focusNode: _entryNode('modules'),
                          title: tr('模块'),
                          subtitle: tr('Python / JS 运行时引擎'),
                          onTap: () => page._openModules(context),
                        ),
                      ),
                    Expanded(
                      child: _TelevisionEntry(
                        icon: Icons.bookmark_rounded,
                        v3: page._v3,
                        color: const Color(0xFFF97316),
                        focusNode: _entryNode('follow'),
                        title: tr('追剧'),
                        subtitle: tr('收藏的剧 · 有更新提醒'),
                        onTap: () => page._openFollow(context),
                      ),
                    ),
                    Expanded(
                      child: _TelevisionEntry(
                        icon: Icons.music_note_outlined,
                        v3: page._v3,
                        color: const Color(0xFF34C759),
                        focusNode: _entryNode('music'),
                        title: tr('听歌'),
                        subtitle: tr('落雪音源 · 歌单与歌词'),
                        onTap: () => page._openMusic(context),
                      ),
                    ),
                  ],
                ),
                Row(
                  spacing: 20,
                  children: [
                    Expanded(
                      child: _TelevisionEntry(
                        icon: Icons.qr_code_2_rounded,
                        v3: page._v3,
                        color: const Color(0xFF14B8A6),
                        focusNode: _entryNode('remote'),
                        title: tr('扫码推送'),
                        subtitle: tr('收配置/记录/脚本 · 推配置/记录'),
                        onTap: () => page._openScanPush(context),
                      ),
                    ),
                    Expanded(
                      child: _TelevisionEntry(
                        icon: Icons.headphones_outlined,
                        v3: page._v3,
                        color: const Color(0xFFEC4899),
                        focusNode: _entryNode('listen'),
                        title: tr('听剧'),
                        subtitle: tr('只留声音 · 后台继续'),
                        onTap: () => page._openListen(context),
                      ),
                    ),
                    Expanded(
                      child: _TelevisionEntry(
                        icon: Icons.notifications_active_outlined,
                        v3: page._v3,
                        color: const Color(0xFFF59E0B),
                        focusNode: _entryNode('reserve'),
                        title: tr('预约'),
                        subtitle: tr('下一季 · 更新提醒'),
                        onTap: () => page._openReserve(context),
                      ),
                    ),
                    Expanded(
                      child: _TelevisionEntry(
                        icon: Icons.bar_chart_rounded,
                        v3: page._v3,
                        color: const Color(0xFF38BDF8),
                        focusNode: _entryNode('stats'),
                        title: tr('观看统计'),
                        subtitle: tr('时长 · 偏爱 · 日历'),
                        onTap: () => page._openStats(context),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
        return Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, event) {
            return tvNodeTablePageKey(
              context,
              event,
              sections,
              onUpEdge: page.onExitUp,
              leftEdgeIgnored: true,
            );
          },
          child: body,
        );
      },
    );
  }
}

class _MineLayoutScope extends InheritedWidget {
  const _MineLayoutScope({
    required this.split,
    required this.columns,
    required super.child,
  });
  final bool split;
  final int columns;

  static _MineLayoutScope of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_MineLayoutScope>()!;

  @override
  bool updateShouldNotify(_MineLayoutScope oldWidget) =>
      split != oldWidget.split || columns != oldWidget.columns;
}

class _MineWideBody extends StatelessWidget {
  const _MineWideBody({
    required this.page,
    required this.desktop,
    required this.side,
    required this.gap,
  });
  final MinePage page;
  final bool desktop;
  final double side;
  final double gap;

  @override
  Widget build(BuildContext context) {
    final layout = _MineLayoutScope.of(context);
    final split = layout.split;
    const sectionPadding = EdgeInsets.fromLTRB(4, 12, 0, 0);
    final summary = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        page._userCard(context),
        const SizedBox(height: 16),
        page._entries(context),
      ],
    );
    final recent = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(
          title: tr('最近观看'),
          action: tr('全部'),
          onAction: () => page._openHistory(context),
          padding: split ? const EdgeInsets.only(left: 4) : sectionPadding,
        ),
        ?page._historyNote(
          padding: EdgeInsets.fromLTRB(split ? 4 : 20, 0, 0, 8),
        ),
        const SizedBox(height: 10),
        page._historyGrid(context, layout.columns, desktop: desktop),
      ],
    );
    return ListView(
      padding: const EdgeInsets.only(bottom: 32),
      children: [
        PageHeader(title: tr('我的')),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
          child: split
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: gap,
                  children: [
                    SizedBox(width: side, child: summary),
                    Expanded(child: recent),
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 12,
                  children: [summary, recent],
                ),
        ),
      ],
    );
  }
}

class _UserCard extends StatelessWidget {
  const _UserCard({required this.store, required this.onTap, this.v3 = false});
  final LocalStore store;
  final VoidCallback onTap;
  final bool v3;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final profile = store.profile;
    return FocusRing(
      radius: v3 ? V3.radiusCard : 20,
      child: Material(
        color: v3 ? V3.glassCard : colors.surfaceContainer,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(v3 ? V3.radiusCard : 20),
          side: v3
              ? const BorderSide(color: V3.glassCardBorder)
              : BorderSide.none,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          splashColor: v3 ? Colors.transparent : null,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              spacing: 14,
              children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: v3 ? V3.pillWhite : colors.primaryContainer,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.person_rounded,
                    size: 26,
                    color: v3 ? V3.onPillWhite : colors.onPrimaryContainer,
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 2,
                    children: [
                      Text(
                        profile.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        tr('{0} · 轻点切换用户', [
                          profile.admin ? tr('管理员') : tr('普通用户'),
                        ]),
                        style: TextStyle(
                          fontSize: 12,
                          color: v3 ? V3.textTertiary : colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  color: v3 ? V3.textTertiary : colors.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Entry extends StatelessWidget {
  const _Entry({
    required this.icon,
    required this.title,
    required this.onTap,
    this.color,
    this.v3 = false,
    this.trailing,
  });
  final IconData icon;
  final String title;
  final VoidCallback onTap;

  /// 行尾灰字（如「管理员」「开」），参考图设置行形态。
  final String? trailing;

  /// V3 彩色圆图标底色（短剧之家设置行）。
  final Color? color;
  final bool v3;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    if (v3) {
      return FocusRing(
        radius: V3.radiusCard,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            splashColor: Colors.transparent,
            highlightColor: Colors.white.withValues(alpha: 0.04),
            child: SizedBox(
              height: 56,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  spacing: 14,
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: color ?? V3.bgTertiary,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(icon, size: 18, color: Colors.white),
                    ),
                    Expanded(
                      child: Text(
                        title,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ),
                    if (trailing case final trailing?)
                      Text(
                        trailing,
                        style: const TextStyle(
                          fontSize: 14,
                          color: V3.textTertiary,
                        ),
                      ),
                    const Icon(
                      Icons.chevron_right_rounded,
                      size: 20,
                      color: V3.textTertiary,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    return FocusRing(
      radius: 20,
      child: Material(
        color: colors.surfaceContainer,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            height: 60,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                spacing: 14,
                children: [
                  Icon(icon, size: 22, color: colors.onSurfaceVariant),
                  Expanded(
                    child: Text(
                      title,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  Icon(
                    Icons.chevron_right_rounded,
                    color: colors.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AllHistoryTile extends StatelessWidget {
  const _AllHistoryTile({
    required this.count,
    required this.onTap,
    this.focusNode,
  });
  final int count;
  final VoidCallback onTap;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return FocusRing(
      radius: 16,
      child: Material(
        color: colors.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          focusNode: focusNode,
          onTap: onTap,
          child: AspectRatio(
            aspectRatio: 2 / 3,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: colors.secondaryContainer,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.chevron_right_rounded,
                    color: colors.onSecondaryContainer,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  tr('全部'),
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 2),
                Text(
                  tr('{0} 部', [count]),
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TelevisionEntry extends StatelessWidget {
  const _TelevisionEntry({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.primary = false,
    this.focusNode,
    this.v3 = false,
    this.color,
  });
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool primary;
  final FocusNode? focusNode;
  final bool v3;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return FocusRing(
      radius: v3 ? V3.radiusCard : 20,
      scale: 1,
      child: Material(
        color: v3 ? V3.glassCard : colors.surfaceContainer,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(v3 ? V3.radiusCard : 20),
          side: v3
              ? const BorderSide(color: V3.glassCardBorder)
              : BorderSide.none,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          focusNode: focusNode,
          focusColor: Colors.transparent,
          onTap: onTap,
          child: SizedBox(
            height: 84,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                spacing: 16,
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: v3
                          ? (primary ? V3.pillWhite : color ?? V3.bgTertiary)
                          : primary
                          ? colors.primaryContainer
                          : colors.secondaryContainer,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      icon,
                      size: primary ? 26 : 24,
                      color: v3
                          ? (primary ? V3.onPillWhite : Colors.white)
                          : primary
                          ? colors.onPrimaryContainer
                          : colors.onSecondaryContainer,
                    ),
                  ),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 2,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            color: v3
                                ? V3.textTertiary
                                : colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EmptyHistory extends StatelessWidget {
  const _EmptyHistory({required this.height});
  final double height;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      height: height,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        spacing: 8,
        children: [
          Icon(Icons.history_rounded, size: 32, color: colors.onSurfaceVariant),
          Text(
            tr('还没有观看记录'),
            style: TextStyle(fontSize: 14, color: colors.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}
