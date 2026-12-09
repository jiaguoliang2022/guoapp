import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../drama_feed.dart';
import '../../explore_feed.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../detail/detail_page.dart';
import '../explore/explore_page.dart';
import '../explore/source_actions.dart';
import '../shell/app_shell.dart';
import '../widgets/cover_image.dart';
import '../widgets/status_view.dart';
import 'v3_tokens.dart';

/// V3 首页：品牌头 + 16:9 Hero 卡 + 横滑 rail 内容带。
/// 数据沿用 ExploreFeed（推荐 tab + 榜单 tab）与本地追剧列表，不新建取数链路。
class V3Home extends StatefulWidget {
  const V3Home({super.key, required this.store});
  final LocalStore store;

  @override
  State<V3Home> createState() => V3HomeState();
}

class V3HomeState extends State<V3Home> {
  ExploreFeed? _explore;
  final _scroll = ScrollController();
  CatalogCategory? _rankTab;
  DramaFeed? _rankFeed;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _explore ??= ExploreFeed(AppScope.of(context).repository, widget.store);
  }

  @override
  void dispose() {
    _explore?.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void reselect() {
    if (!_scroll.hasClients) return;
    if (_scroll.offset <= 0) return;
    unawaited(
      _scroll.animateTo(0, duration: V3.long, curve: V3.ease),
    );
  }

  Future<void> refresh() async {
    if (_scroll.hasClients) _scroll.jumpTo(0);
    await _explore?.refresh();
  }

  void _open(Drama drama, {bool autoplay = false}) => openPage<void>(
    context,
    (_) => DetailPage(store: widget.store, drama: drama, autoplay: autoplay),
  );

  /// 榜单 rail 用一个榜单 tab 的 feed，首次拿到分类后异步创建，避免 build 里发请求。
  void _ensureRank(ExploreFeed explore) {
    final rankTab = explore.tabs
        .where((tab) => tab.id.startsWith('app:rank:'))
        .firstOrNull;
    if (rankTab == null || rankTab.id == _rankTab?.id) return;
    _rankTab = rankTab;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _rankTab?.id != rankTab.id) return;
      setState(() => _rankFeed = _explore!.feedOf(rankTab));
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_explore!, widget.store]),
    builder: (context, _) {
      final explore = _explore!;
      final form = AppScope.formFactorOf(context);
      final inset = V3.pageInset(form);
      final source = explore.source;
      if (source == null) {
        return Scaffold(
          backgroundColor: V3.bgPrimary,
          body: SafeArea(
            bottom: false,
            child: SourceSite.values.isEmpty
                ? StatusView(
                    title: tr('还没有安装站源'),
                    message: widget.store.profile.admin
                        ? tr('站源以模块的形式提供，请在 我的 › 模块 安装。')
                        : tr('请联系管理员安装站源模块。'),
                    icon: Icons.extension_off_rounded,
                  )
                : StatusView(
                    title: tr('暂无可用站源'),
                    message: tr('请在 我的 › 模块 中开启站源，或联系管理员开放权限。'),
                    icon: Icons.public_off_rounded,
                  ),
          ),
        );
      }
      _ensureRank(explore);
      final featured = _featured(explore);
      final recommend = explore.tabs.contains(recommendTab)
          ? explore.itemsIn(recommendTab)
          : const <Drama>[];
      final ranking = _rankFeed?.items ?? const <Drama>[];
      final following = widget.store.favorites.take(12).toList();
      final cardWidth = _cardWidth(form);
      return Scaffold(
        backgroundColor: V3.bgPrimary,
        body: SafeArea(
          bottom: false,
          child: RefreshIndicator(
            color: V3.accentSolid,
            backgroundColor: V3.bgSecondary,
            onRefresh: refresh,
            child: CustomScrollView(
              controller: _scroll,
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(inset, 10, inset - 6, 4),
                    child: _BrandBar(
                      onSearch: () => openSearch(context, widget.store, source),
                      onRefresh: refresh,
                    ),
                  ),
                ),
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(inset, 10, inset, 0),
                    child: _HeroCard(
                      drama: featured?.$1,
                      resume: featured?.$2,
                      onPlay: (drama) => _open(drama, autoplay: true),
                      onDetail: (drama) => _open(drama),
                      favorite: featured == null
                          ? false
                          : widget.store.isFavorite(featured.$1.id),
                      onFavorite: featured == null
                          ? null
                          : () => widget.store.toggleFavorite(featured.$1),
                    ),
                  ),
                ),
                for (final rail in [
                  (
                    title: tr('为你推荐'),
                    items: recommend,
                    rank: false,
                  ),
                  if (ranking.isNotEmpty)
                    (title: tr('热门榜单'), items: ranking, rank: true),
                  if (following.isNotEmpty)
                    (title: tr('追剧速递'), items: following, rank: false),
                ])
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(inset, 22, inset, 0),
                      child: _Rail(
                        title: rail.title,
                        items: rail.items,
                        rank: rail.rank,
                        width: cardWidth,
                        rankOf: rail.rank && _rankTab != null
                            ? (drama) => explore.rankIn(_rankTab!, drama)
                            : null,
                        onOpen: _open,
                        onAll: () => openPage<void>(
                          context,
                          (_) => ExplorePage(store: widget.store),
                        ),
                      ),
                    ),
                  ),
                SliverToBoxAdapter(
                  child: SizedBox(height: form == FormFactor.phone ? 104 : 24),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );

  double _cardWidth(FormFactor form) => switch (form) {
    FormFactor.phone => 132,
    FormFactor.pad => 150,
    FormFactor.television => 208,
    FormFactor.window => 168,
  };

  /// Hero 位：继续观看优先，其次推荐里第一张有封面的。
  (Drama, WatchEntry?)? _featured(ExploreFeed explore) {
    final resume = explore.resumeIn(explore.tabs.first);
    if (resume != null) return (resume.drama, resume);
    final lists = [
      explore.feed?.items ?? const <Drama>[],
      explore.itemsIn(recommendTab),
    ];
    for (final list in lists) {
      final drama = list.where((item) => item.cover.isNotEmpty).firstOrNull;
      if (drama != null) return (drama, null);
    }
    return null;
  }
}

class _BrandBar extends StatelessWidget {
  const _BrandBar({required this.onSearch, required this.onRefresh});
  final VoidCallback onSearch;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.center,
    children: [
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          ShaderMask(
            shaderCallback: (rect) => V3.accentGradient.createShader(rect),
            child: Text(
              tr('糖果'),
              style: TextStyle(
                fontSize: 34,
                fontWeight: FontWeight.w800,
                letterSpacing: 2,
                height: 1.1,
                color: Colors.white,
                fontFamilyFallback: const ['Noto Serif SC'],
              ),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            'CANDY SHORT',
            style: TextStyle(
              fontSize: 10,
              letterSpacing: 4.5,
              fontWeight: FontWeight.w500,
              color: V3.textTertiary,
            ),
          ),
        ],
      ),
      const Spacer(),
      _GlassIcon(icon: Icons.refresh_rounded, onTap: onRefresh),
      const SizedBox(width: 8),
      _GlassIcon(icon: Icons.search_rounded, onTap: onSearch),
    ],
  );
}

class _GlassIcon extends StatelessWidget {
  const _GlassIcon({required this.icon, required this.onTap});
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ClipOval(
    child: Material(
      color: V3.glass,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          width: 40,
          height: 40,
          child: Icon(icon, size: 21, color: V3.textPrimary),
        ),
      ),
    ),
  );
}

class _HeroCard extends StatelessWidget {
  const _HeroCard({
    required this.drama,
    required this.resume,
    required this.onPlay,
    required this.onDetail,
    required this.favorite,
    required this.onFavorite,
  });
  final Drama? drama;
  final WatchEntry? resume;
  final void Function(Drama drama) onPlay;
  final void Function(Drama drama) onDetail;
  final bool favorite;
  final VoidCallback? onFavorite;

  @override
  Widget build(BuildContext context) {
    final drama = this.drama;
    if (drama == null) {
      return AspectRatio(
        aspectRatio: 16 / 9,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: V3.bgSecondary,
            borderRadius: BorderRadius.circular(V3.radiusHero),
            border: Border.all(color: V3.borderDefault),
          ),
          child: Center(
            child: CircularProgressIndicator(color: V3.accentSolid),
          ),
        ),
      );
    }
    final total = drama.episodes;
    final progress = switch (resume) {
      final entry? when total > 0 => entry.episode / total,
      _ => null,
    };
    return ClipRRect(
      borderRadius: BorderRadius.circular(V3.radiusHero),
      child: AspectRatio(
        aspectRatio: 16 / 9,
        child: Stack(
          fit: StackFit.expand,
          children: [
            CoverImage(
              drama: drama,
              repository: AppScope.of(context).repository,
              placeholder: ColoredBox(color: V3.bgSecondary),
            ),
            const DecoratedBox(
              decoration: BoxDecoration(gradient: V3.scrim),
            ),
            Positioned.fill(
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: () => onDetail(drama),
                  splashColor: Colors.transparent,
                  highlightColor: Colors.white.withValues(alpha: 0.04),
                ),
              ),
            ),
            Positioned(
              left: 20,
              right: 20,
              bottom: 18,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    drama.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 26,
                      fontWeight: FontWeight.w800,
                      height: 1.15,
                      letterSpacing: -0.6,
                      color: Colors.white,
                    ),
                  ),
                  if (drama.description.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      drama.description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.45,
                        color: Colors.white.withValues(alpha: 0.78),
                      ),
                    ),
                  ],
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      _GradientPill(
                        icon: Icons.play_arrow_rounded,
                        label: resume == null ? tr('立即播放') : tr('继续观看'),
                        onTap: () => onPlay(drama),
                      ),
                      const SizedBox(width: 10),
                      _OutlinePill(
                        icon: favorite
                            ? Icons.check_rounded
                            : Icons.add_rounded,
                        label: favorite ? tr('已追剧') : tr('收藏'),
                        onTap: onFavorite,
                      ),
                    ],
                  ),
                  if (resume != null) ...[
                    const SizedBox(height: 14),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(999),
                      child: LinearProgressIndicator(
                        value: progress ?? 0,
                        minHeight: 3,
                        backgroundColor: Colors.white.withValues(alpha: 0.18),
                        valueColor: AlwaysStoppedAnimation(V3.accentSolid),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      tr('看到第 {0} 集 · 进度 {1}%', [
                        resume!.episode,
                        ((progress ?? 0) * 100).round(),
                      ]),
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.white.withValues(alpha: 0.62),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Rail extends StatelessWidget {
  const _Rail({
    required this.title,
    required this.items,
    required this.rank,
    required this.width,
    required this.onOpen,
    required this.onAll,
    this.rankOf,
  });
  final String title;
  final List<Drama> items;
  final bool rank;
  final double width;
  final void Function(Drama drama) onOpen;
  final VoidCallback onAll;
  final int? Function(Drama drama)? rankOf;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        children: [
          Text(title, style: V3.titleMd(context)),
          const Spacer(),
          InkWell(
            onTap: onAll,
            borderRadius: BorderRadius.circular(V3.radiusPill),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(tr('全部'), style: V3.caption(context)),
                  const SizedBox(width: 2),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 16,
                    color: V3.textTertiary,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
      const SizedBox(height: 12),
      SizedBox(
        height: width * 1.5,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: items.length,
          separatorBuilder: (_, _) => const SizedBox(width: 12),
          itemBuilder: (context, index) => _PosterCard(
            drama: items[index],
            width: width,
            rank: rank ? rankOf?.call(items[index]) : null,
            onTap: () => onOpen(items[index]),
          ),
        ),
      ),
    ],
  );
}

class _PosterCard extends StatelessWidget {
  const _PosterCard({
    required this.drama,
    required this.width,
    required this.onTap,
    this.rank,
  });
  final Drama drama;
  final double width;
  final VoidCallback onTap;
  final int? rank;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    child: ClipRRect(
      borderRadius: BorderRadius.circular(V3.radiusPoster),
      child: Stack(
        fit: StackFit.expand,
        children: [
          DramaCover(
            drama: drama,
            radius: V3.radiusPoster,
            details: false,
            exploreBlur: true,
          ),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.center,
                end: Alignment.bottomCenter,
                colors: [Color(0x00000000), Color(0xD9000000)],
              ),
            ),
          ),
          Positioned(
            left: 10,
            right: 10,
            bottom: 10,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  drama.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    height: 1.2,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  drama.category.isEmpty ? tr('短剧') : drama.category,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: Colors.white.withValues(alpha: 0.6),
                  ),
                ),
              ],
            ),
          ),
          if (rank case final rank?)
            Positioned(
              left: 8,
              top: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 7,
                  vertical: 2,
                ),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.55),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '#$rank',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: onTap,
              splashColor: Colors.transparent,
              highlightColor: Colors.white.withValues(alpha: 0.05),
            ),
          ),
        ],
      ),
    ),
  );
}

class _GradientPill extends StatelessWidget {
  const _GradientPill({
    required this.icon,
    required this.label,
    required this.onTap,
  });
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      gradient: V3.accentGradient,
      borderRadius: BorderRadius.circular(V3.radiusPill),
    ),
    child: Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(V3.radiusPill),
        child: SizedBox(
          height: 40,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 19, color: Colors.white),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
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

class _OutlinePill extends StatelessWidget {
  const _OutlinePill({
    required this.icon,
    required this.label,
    required this.onTap,
  });
  final IconData icon;
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.white.withValues(alpha: 0.06),
    shape: StadiumBorder(
      side: BorderSide(color: Colors.white.withValues(alpha: 0.22)),
    ),
    child: InkWell(
      onTap: onTap,
      customBorder: const StadiumBorder(),
      child: SizedBox(
        height: 40,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 18, color: Colors.white),
              const SizedBox(width: 6),
              Text(
                label,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
