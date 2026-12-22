import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_language.dart';
import '../follow_notifications.dart';
import '../local_store.dart';
import '../models.dart';
import '../ui/app_scope.dart';
import '../ui/detail/detail_page.dart';
import '../ui/shell/app_shell.dart';
import '../ui/widgets/cover_image.dart';
import '../ui/widgets/focus_ring.dart';
import '../ui/widgets/group_card.dart';
import '../ui/widgets/page_header.dart';
import 'reservation_book.dart';

/// 预约页：下一季/更新预约。预约同时加入追剧，更新检查发现
/// 新集或新季后发本地通知（与追剧更新同一开关）。
class ReservePage extends StatefulWidget {
  const ReservePage({super.key, required this.store});

  final LocalStore store;

  @override
  State<ReservePage> createState() => _ReservePageState();
}

class _ReservePageState extends State<ReservePage> {
  /// TV 显式方向链节点：已预约行主体与候选预约钮各按
  /// 剧 id 一份。候选预约钮上键走显式链（见 _CandidateRow
  /// 的 onArrowUp），不再按几何落到同列的取消预约钮——
  /// 上键后顺手 OK 就误取消，正是 P2 要堵的误操作。
  /// 手机/PC 不挂节点，触摸鼠标原样。
  final _reservedNodes = <String, FocusNode>{};
  final _candidateNodes = <String, FocusNode>{};

  FocusNode _nodeFor(Map<String, FocusNode> nodes, String id) =>
      nodes.putIfAbsent(id, FocusNode.new);

  @override
  void dispose() {
    for (final node in _reservedNodes.values) {
      node.dispose();
    }
    for (final node in _candidateNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  ReservationBook get _book => ReservationBook(
    widget.store.preferences,
    profileId: widget.store.profile.id,
  );

  /// TV 预约/取消后原行或按钮被拆、焦点掉回 scope：下一帧
  /// 落回本页首个可见可聚焦项（已预约行/候选预约钮/空态
  /// 卡），六键不中断。焦点还在真实节点上就不抢。
  void _restoreFocusAfterChange() {
    if (!AppScope.televisionOf(context)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null && primary is! FocusScopeNode) return;
      focusFirstInContent(context);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _reserve(Drama drama) async {
    final store = widget.store;
    // 无痕站源不落预约账本，与不新增收藏一致。
    if (store.isIncognito(drama.source)) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('无痕模式下不保存预约，关闭无痕后再预约'))));
      return;
    }
    await _book.reserve(
      drama,
      expectedDate: DateTime.tryParse(drama.onlineDate),
    );
    await FollowNotifier.syncReservations(store, requestPermission: true);
    // 加入追剧，更新检查才会盯着它；已追剧则不动。
    if (!store.isFavorite(drama.id)) {
      await store.toggleFavorite(drama).catchError((Object _) {});
    }
    if (!mounted) return;
    setState(() {});
    _restoreFocusAfterChange();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(tr('已预约「{0}」，更新后会提醒你', [drama.title]))),
    );
  }

  Future<void> _cancel(WatchReservation item) async {
    await _book.cancel(item.id);
    await FollowNotifier.syncReservations(widget.store);
    if (!mounted) return;
    setState(() {});
    _restoreFocusAfterChange();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(tr('已取消预约「{0}」（追剧保留）', [item.drama.title]))),
    );
  }

  Future<void> _edit(WatchReservation item) async {
    var note = item.note;
    var expected = item.expectedDate;
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(
            item.drama.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: [
              Wrap(
                spacing: 8,
                children: [
                  for (final choice in ['等下一季', '完结再看', '更新提醒'])
                    ChoiceChip(
                      label: Text(tr(choice)),
                      selected: note == choice,
                      onSelected: (selected) =>
                          setDialogState(() => note = selected ? choice : ''),
                    ),
                ],
              ),
              OutlinedButton.icon(
                icon: const Icon(Icons.event_outlined),
                label: Text(
                  expected == null
                      ? tr('设置预计上线日期')
                      : tr('预计 {0}月{1}日上线', [expected!.month, expected!.day]),
                ),
                onPressed: () async {
                  final now = DateTime.now();
                  final picked = await showDatePicker(
                    context: context,
                    initialDate: expected ?? now.add(const Duration(days: 30)),
                    firstDate: now,
                    lastDate: now.add(const Duration(days: 365 * 3)),
                  );
                  if (picked != null) {
                    setDialogState(() => expected = picked);
                  }
                },
              ),
              if (expected != null)
                TextButton(
                  onPressed: () => setDialogState(() => expected = null),
                  child: Text(tr('清除预计日期')),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(tr('取消')),
            ),
            FilledButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr('保存')),
            ),
          ],
        ),
      ),
    );
    if (saved != true) return;
    // reserve 保留已有备注/日期语义不适合清空，这里直接重写条目。
    final book = _book;
    final items = [
      for (final entry in book.all)
        if (entry.id == item.id)
          entry.copyWith(
            note: note,
            expectedDate: expected,
            clearExpectedDate: expected == null,
            updatedAt: DateTime.now(),
          )
        else
          entry,
    ];
    await book.replaceAll(items);
    await FollowNotifier.syncReservations(widget.store);
    if (mounted) setState(() {});
  }

  String _statusOf(WatchReservation item) {
    final state = widget.store.following(item.id);
    if (state != null && state.hasUpdates) {
      return state.updateBadge ?? tr('已更新');
    }
    final expected = item.expectedDate;
    if (expected != null) {
      final now = DateTime.now();
      final days = DateTime(
        expected.year,
        expected.month,
        expected.day,
      ).difference(DateTime(now.year, now.month, now.day)).inDays;
      if (days > 0) return tr('预计 {0} 天后上线', [days]);
      if (days == 0) return tr('预计今天上线');
      return tr('预计日期已过，等待更新');
    }
    if (item.drama.releaseStatus == 'finished' ||
        item.drama.releaseStatus == 'completed') {
      return tr('已完结 · 等下一季');
    }
    return tr('等待更新');
  }

  @override
  Widget build(BuildContext context) {
    // TV 形态接页键逐格走（只在本页子树内，行尾备注/取消钮
    // 左右可达）；手机/PC 不接，触摸与鼠标键盘原样。
    final television = AppScope.televisionOf(context);
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) =>
          television ? remotePageKey(context, event) : KeyEventResult.ignored,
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
            final reserved = _book.active;
            final reservedIds = {for (final item in reserved) item.id};
            final candidates = <Drama>[];
            final seen = <String>{};
            for (final drama in [
              ...store.favoritesAll,
              for (final entry in store.historyAll) entry.drama,
            ]) {
              if (reservedIds.contains(drama.id) || !seen.add(drama.id)) {
                continue;
              }
              candidates.add(drama);
              if (candidates.length >= 30) break;
            }
            return PageContentCap(
              child: ListView(
                padding: const EdgeInsets.only(bottom: 32),
                children: [
                  PageHeader(title: tr('预约'), showBack: true),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 16,
                      children: [
                        Text(
                          tr(
                            '预约下一季或等更新：预约后自动加入追剧，有新集/新季上线时发通知提醒。提醒开关在设置里与追剧更新共用。',
                          ),
                          style: TextStyle(
                            fontSize: 13,
                            color: Theme.of(
                              context,
                            ).colorScheme.onSurfaceVariant,
                          ),
                        ),
                        if (reserved.isEmpty)
                          // TV 且无候选时空态卡是落点；有候选时首焦
                          // 直接落首个预约钮（见下），空态卡不抢。
                          television && candidates.isEmpty
                              ? FocusRing(
                                  radius: 20,
                                  scale: 1,
                                  child: Focus(
                                    autofocus: true,
                                    child: GroupCard(
                                      padding: const EdgeInsets.all(20),
                                      children: [
                                        Text(
                                          tr('还没有预约，从下面挑一部等下一季吧。'),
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
                                      tr('还没有预约，从下面挑一部等下一季吧。'),
                                      textAlign: TextAlign.center,
                                    ),
                                  ],
                                )
                        else
                          GroupCard(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                            children: [
                              for (final (index, item) in reserved.indexed)
                                _ReservedRow(
                                  store: store,
                                  item: item,
                                  focusNode: television
                                      ? _nodeFor(_reservedNodes, item.id)
                                      : null,
                                  autofocus: television && index == 0,
                                  status: _statusOf(item),
                                  onOpen: () => openPage<void>(
                                    context,
                                    (_) => DetailPage(
                                      store: store,
                                      drama: item.drama,
                                    ),
                                  ),
                                  onEdit: () => unawaited(_edit(item)),
                                  onCancel: () => unawaited(_cancel(item)),
                                ),
                            ],
                          ),
                        if (candidates.isNotEmpty) ...[
                          Text(
                            tr('从追剧与观看记录预约'),
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          GroupCard(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                            children: [
                              for (final (index, drama) in candidates.indexed)
                                _CandidateRow(
                                  store: store,
                                  drama: drama,
                                  focusNode: television
                                      ? _nodeFor(_candidateNodes, drama.id)
                                      : null,
                                  // 上键显式链：上一候选的预约钮；
                                  // 首个候选去末个已预约行主体
                                  // （不是行尾取消钮）；无已预约
                                  // 时无上项，停住不乱跳。
                                  onArrowUp: !television
                                      ? null
                                      : () {
                                          final target = index > 0
                                              ? _nodeFor(
                                                  _candidateNodes,
                                                  candidates[index - 1].id,
                                                )
                                              : reserved.isEmpty
                                              ? null
                                              : _nodeFor(
                                                  _reservedNodes,
                                                  reserved.last.id,
                                                );
                                          if (target != null &&
                                              focusNodeAttached(target)) {
                                            focusSync(target);
                                          }
                                        },
                                  autofocus:
                                      television &&
                                      reserved.isEmpty &&
                                      index == 0,
                                  onReserve: () => unawaited(_reserve(drama)),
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
}

class _ReservedRow extends StatelessWidget {
  const _ReservedRow({
    required this.store,
    required this.item,
    required this.status,
    required this.onOpen,
    required this.onEdit,
    required this.onCancel,
    this.autofocus = false,
    this.focusNode,
  });

  final LocalStore store;
  final WatchReservation item;
  final FocusNode? focusNode;
  final String status;
  final VoidCallback onOpen;
  final VoidCallback onEdit;
  final VoidCallback onCancel;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final updated = store.following(item.id)?.hasUpdates ?? false;
    return Row(
      spacing: 4,
      children: [
        Expanded(
          child: FocusRing(
            radius: 12,
            child: InkWell(
              autofocus: autofocus,
              focusNode: focusNode,
              borderRadius: BorderRadius.circular(12),
              onTap: onOpen,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  spacing: 12,
                  children: [
                    _Cover(store: store, drama: item.drama),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 2,
                        children: [
                          Text(
                            item.drama.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            [
                              if (item.note.isNotEmpty) tr(item.note),
                              status,
                            ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: updated
                                  ? colors.primary
                                  : colors.onSurfaceVariant,
                              fontWeight: updated
                                  ? FontWeight.w700
                                  : FontWeight.normal,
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
        // 行尾钮套焦点环：TV 右键逐格可达且落点可见（此前
        // 只有默认 focusColor，环口径与全站不一致）。
        FocusRing(
          radius: 999,
          scale: 1,
          child: IconButton(
            tooltip: tr('备注与预计日期'),
            icon: const Icon(Icons.event_note_outlined),
            onPressed: onEdit,
          ),
        ),
        FocusRing(
          radius: 999,
          scale: 1,
          child: IconButton(
            tooltip: tr('取消预约'),
            icon: const Icon(Icons.notifications_off_outlined),
            onPressed: onCancel,
          ),
        ),
      ],
    );
  }
}

class _CandidateRow extends StatelessWidget {
  const _CandidateRow({
    required this.store,
    required this.drama,
    required this.onReserve,
    this.autofocus = false,
    this.focusNode,
    this.onArrowUp,
  });

  final LocalStore store;
  final Drama drama;
  final VoidCallback onReserve;
  final bool autofocus;
  final FocusNode? focusNode;

  /// TV 上键显式去向（非空即 TV 形态）：回调里落焦到
  /// 合理相邻项；无论落没落成，上键都被吞掉，绝不
  /// 放行给几何最近邻落到同列取消预约钮。手机/PC 为
  /// null，不包键位层。
  final VoidCallback? onArrowUp;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        spacing: 12,
        children: [
          _Cover(store: store, drama: drama),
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
                  [
                    SourceSite.byId(drama.source).name,
                    drama.releaseLabel,
                    if (drama.episodeLabel.isNotEmpty) drama.episodeLabel,
                  ].join(' · '),
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          FocusRing(
            radius: 999,
            scale: 1,
            child: _arrowUpKey(
              FilledButton.tonalIcon(
                autofocus: autofocus,
                focusNode: focusNode,
                onPressed: onReserve,
                icon: const Icon(Icons.notifications_active_outlined, size: 18),
                label: Text(tr('预约')),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _arrowUpKey(Widget child) {
    final onArrowUp = this.onArrowUp;
    if (onArrowUp == null) return child;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        if (event is KeyUpEvent ||
            event.logicalKey != LogicalKeyboardKey.arrowUp) {
          return KeyEventResult.ignored;
        }
        onArrowUp();
        return KeyEventResult.handled;
      },
      child: child,
    );
  }
}

class _Cover extends StatelessWidget {
  const _Cover({required this.store, required this.drama});

  final LocalStore store;
  final Drama drama;

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(6),
    child: SizedBox(
      width: 36,
      height: 48,
      child: CoverImage(
        drama: drama,
        repository: AppScope.of(context).repository,
        // TV 小封面不渲染重试钮：候选行封面在行主体外，封面
        // 失败时重试钮会抢下键落点，六键逐格被它劫走；手机/
        // PC 触摸鼠标保留点按重试。
        retryable: !AppScope.televisionOf(context),
        placeholder: ColoredBox(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
        ),
      ),
    ),
  );
}
