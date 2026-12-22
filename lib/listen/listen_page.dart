import 'dart:async';

import 'package:flutter/material.dart';

import '../app_language.dart';
import '../local_store.dart';
import '../models.dart';
import '../ui/app_scope.dart';
import '../ui/player/audio_player_page.dart';
import '../ui/player/playback_handle.dart';
import '../ui/widgets/cover_image.dart';
import '../ui/widgets/focus_ring.dart';
import '../ui/widgets/group_card.dart';
import '../ui/widgets/page_header.dart';
import '../ui/widgets/tv_focus_sections.dart';

/// 听剧页：只留声音播短剧。复用现有音频播放页与后台播放链路——
/// 会话开启 listenOnly 后关视频轨、锁屏/后台继续、退出音频页
/// 停靠到后台小条；缩小到后台时状态栏媒体通知可播放/暂停/
/// 上下集/停止（MediaControls）。从这里点剧是用户当次主动
/// 选择听剧，不受全局「听书模式」开关（默认关）限制；
/// 正常播放返回详情页是否续播只认那个开关。
class ListenPage extends StatefulWidget {
  const ListenPage({super.key, required this.store});

  final LocalStore store;

  @override
  State<ListenPage> createState() => _ListenPageState();
}

class _ListenPageState extends State<ListenPage> {
  String? _loadingId;
  final _rowNodes = <String, FocusNode>{};
  final _emptyFocus = FocusNode(debugLabel: 'listen-empty');

  FocusNode _rowNode(String id) =>
      _rowNodes.putIfAbsent(id, () => FocusNode(debugLabel: 'listen-$id'));

  @override
  void dispose() {
    for (final node in _rowNodes.values) {
      node.dispose();
    }
    _emptyFocus.dispose();
    super.dispose();
  }

  Future<void> _listen(Drama drama) async {
    if (_loadingId != null) return;
    final store = widget.store;
    final scope = AppScope.of(context);
    setState(() => _loadingId = drama.id);
    PlaybackHandle? handle;
    try {
      final detail = await scope.repository.detail(drama);
      if (!mounted) return;
      if (detail.episodes.isEmpty) {
        throw StateError(tr('这部剧暂时没有可播放的集数'));
      }
      // 按观看记录续听：集号对上才续位置，看完则从头听。
      final watched = store.watched(drama.id);
      var index = 0;
      var position = 0.0;
      if (watched != null) {
        final found = detail.episodes.indexWhere(
          (episode) => episode.number == watched.episode,
        );
        if (found >= 0 && !watched.finished) {
          index = found;
          position = watched.position;
        }
      }
      final background = scope.backgroundPlayback;
      // 已有后台停靠的同一部剧直接接管，避免双开会话；
      // 停靠的是别的剧则先停掉，否则两边同时出声。
      final docked = background?.takeMatching(
        drama.id,
        episodeCount: detail.episodes.length,
      );
      if (docked == null) background?.stop();
      final current =
          docked ??
          PlaybackHandle(
            repository: scope.repository,
            store: store,
            detail: detail,
            index: index,
            position: position,
            preopen: false,
            television: scope.television,
          );
      handle = current;
      final session = current.session;
      session.setListenOnly(true);
      if (session.index != index) {
        session.start(index, position: position);
      } else if (session.paused) {
        session.setPlaying(true);
      } else {
        session.start(index, position: position);
      }
      if (!mounted) {
        current.dispose();
        handle = null;
        return;
      }
      setState(() => _loadingId = null);
      await Navigator.of(context, rootNavigator: true).push(
        MaterialPageRoute<void>(
          builder: (_) => AudioPlayerPage(store: store, handle: current),
        ),
      );
      // 退出音频页：还在播就停靠后台小条继续听，暂停/出错则释放。
      handle = null;
      if (current.session.usable &&
          !current.session.paused &&
          current.session.error == null &&
          background != null &&
          !store.locked) {
        background.dock(current);
      } else {
        current.dispose();
      }
    } catch (error) {
      handle?.dispose();
      if (!mounted) return;
      setState(() => _loadingId = null);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('$error')));
    }
  }

  @override
  Widget build(BuildContext context) {
    // TV 形态接页键逐格走（只在本页子树内，不串侧栏）；手机/
    // PC 不接，触摸与鼠标键盘原样。
    final television = AppScope.televisionOf(context);
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        if (!television) return KeyEventResult.ignored;
        // 显式分区：继续听逐行 → 追剧中逐行（单列段表），
        // 左边缘交外层、上下逐格、边缘停住。
        return tvSectionPageKey(context, event, leftEdgeIgnored: true);
      },
      child: _page(context, television),
    );
  }

  Widget _page(BuildContext context, bool television) {
    final store = widget.store;
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: ListenableBuilder(
          listenable: store,
          builder: (context, _) {
            final history = store.history.take(20).toList();
            final historyIds = {for (final entry in history) entry.drama.id};
            final favorites = [
              for (final drama in store.favorites)
                if (!historyIds.contains(drama.id)) drama,
            ].take(20).toList();
            return PageContentCap(
              child: ListView(
                padding: const EdgeInsets.only(bottom: 32),
                children: [
                  PageHeader(title: tr('听剧'), showBack: true),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 16,
                      children: [
                        Text(
                          tr(
                            '只留声音，不占屏幕：锁屏、切后台都能继续听，缩小后在状态栏通知和底部小条控制播放。进度与正常观看共用。',
                          ),
                          style: TextStyle(
                            fontSize: 13,
                            color: Theme.of(
                              context,
                            ).colorScheme.onSurfaceVariant,
                          ),
                        ),
                        if (history.isEmpty && favorites.isEmpty)
                          // TV 空态落点：无行可落时焦点停空态卡，
                          // 不掉 scope 让首键被自救吞；手机/PC 原样。
                          television
                              ? FocusRing(
                                  radius: 20,
                                  scale: 1,
                                  child: Focus(
                                    focusNode: _emptyFocus,
                                    autofocus: true,
                                    child: GroupCard(
                                      padding: const EdgeInsets.all(20),
                                      children: [
                                        Text(
                                          tr('先看一部剧，这里就能接着听。'),
                                          textAlign: TextAlign.center,
                                        ),
                                      ],
                                    ),
                                  ),
                                )
                              : GroupCard(
                                  padding: const EdgeInsets.all(20),
                                  children: [
                                    Text(
                                      tr('先看一部剧，这里就能接着听。'),
                                      textAlign: TextAlign.center,
                                    ),
                                  ],
                                ),
                        if (history.isNotEmpty) ...[
                          _title(tr('继续听')),
                          GroupCard(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                            children: [
                              for (final (index, entry) in history.indexed)
                                _ListenRow(
                                  store: store,
                                  drama: entry.drama,
                                  focusNode: _rowNode(entry.drama.id),
                                  // TV 首焦落第一行，六键进页即有落点。
                                  autofocus: television && index == 0,
                                  subtitle: entry.finished
                                      ? tr('已看完 · 从头听')
                                      : tr('听到第 {0} 集', [entry.episode]),
                                  loading: _loadingId == entry.drama.id,
                                  onTap: () => unawaited(_listen(entry.drama)),
                                ),
                            ],
                          ),
                        ],
                        if (favorites.isNotEmpty) ...[
                          _title(tr('追剧中')),
                          GroupCard(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                            children: [
                              for (final (index, drama) in favorites.indexed)
                                _ListenRow(
                                  store: store,
                                  drama: drama,
                                  focusNode: _rowNode(drama.id),
                                  autofocus:
                                      television &&
                                      history.isEmpty &&
                                      index == 0,
                                  subtitle: [
                                    SourceSite.byId(drama.source).name,
                                    if (drama.episodes > 0)
                                      tr('{0} 集', [drama.episodes]),
                                  ].join(' · '),
                                  loading: _loadingId == drama.id,
                                  onTap: () => unawaited(_listen(drama)),
                                ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _title(String text) => Text(
    text,
    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
  );
}

class _ListenRow extends StatelessWidget {
  const _ListenRow({
    required this.store,
    required this.drama,
    required this.subtitle,
    required this.loading,
    required this.onTap,
    this.autofocus = false,
    this.focusNode,
  });

  final LocalStore store;
  final Drama drama;
  final String subtitle;
  final bool loading;
  final VoidCallback onTap;
  final bool autofocus;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return FocusRing(
      radius: 12,
      child: InkWell(
        focusNode: focusNode,
        autofocus: autofocus,
        borderRadius: BorderRadius.circular(12),
        // loading 保焦（busy 口径）：onTap 置 null 会禁用正
        // 聚焦行、焦点掉回 scope，加载完也不自动还焦，TV
        // 六键像失联；改 noop 保焦，重复确认/点按无动作，
        // _listen 本就有 _loadingId 防重入。手机点按只有
        // 水波纹无动作，行尾转圈已明示加载中。
        onTap: loading ? () {} : onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            spacing: 12,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: SizedBox(
                  width: 36,
                  height: 48,
                  child: CoverImage(
                    drama: drama,
                    repository: AppScope.of(context).repository,
                    // TV 小封面不渲染重试钮，免得封面失败时重试
                    // 钮抢方向键落点；手机/PC 保留点按重试。
                    retryable: !AppScope.televisionOf(context),
                    placeholder: ColoredBox(
                      color: colors.surfaceContainerHighest,
                    ),
                  ),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2,
                  children: [
                    Text(
                      drama.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (loading)
                const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(Icons.headphones_rounded, color: colors.primary),
            ],
          ),
        ),
      ),
    );
  }
}
