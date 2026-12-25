import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_device.dart';
import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../download_collections.dart';
import '../../download_converter.dart';
import '../../download_export.dart';
import '../../download_overview.dart';
import '../../local_store.dart';
import '../../merge_queue.dart';
import '../../models.dart';
import '../../source_modules.dart';
import '../app_scope.dart';
import '../shell/app_shell.dart';
import '../widgets/cover_image.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/status_view.dart';
import '../widgets/tv_focus_sections.dart';
import 'download_actions.dart';
import 'downloaded_drama_page.dart';

/// TV 下载页（301 对齐糖葫芦版式自写）：标题「下载任务」+
/// 右上筛选/批量/更多三钮，页签全部/下载中/已下载/
/// 已保留视频（+糖果自己的合并签，功能不删），搜索框
/// 剧名/站源/分类，计数「N 部短剧 · M 集」，合集列表，
/// 筛选弹窗（任务状态×剧集状态），批量底栏五动作，
/// 更多菜单四项，左侧自带六入口窄侧栏（壳层同款）。
/// television 与 PC A 方案（pcTvLayout）走本页；PC 双模：
/// 鼠标 hover/单击/右键菜单/滚轮 + 方向键段表，搜索真
/// 键盘；手机/pad/旧 PC 仍走 downloads_page 原版式不动。
///
/// 数据口径：合集=同剧全部任务（门控后可见，removing
/// 不列）；已保留视频=已完成且 archived（后端 archive/
/// restore 命令真实存在，此前 UI 无入口）；清理已完成
/// 保留视频=archive 全部已完成未保留，视频文件不动；
/// 导出走既有 exportDownload（Movies/剧名，删副本口径
/// 随设置 deleteAfterManualExport 不变）。

enum _Tab { all, downloading, downloaded, kept, merges }

enum _TaskFilter { all, unfinished, running, paused, failed, downloaded, kept }

enum _ReleaseFilter { all, ongoing, finished }

class _Collection {
  _Collection(this.drama, this.jobs);
  final Drama drama;
  final List<DownloadJob> jobs;

  List<DownloadJob> get completed => [
    for (final job in jobs)
      if (job.completed) job,
  ];
  List<DownloadJob> get kept => [
    for (final job in jobs)
      if (job.completed && job.archived) job,
  ];
  List<DownloadJob> get downloaded => [
    for (final job in jobs)
      if (job.completed && !job.archived) job,
  ];
  List<DownloadJob> get pending => [
    for (final job in jobs)
      if (!job.completed) job,
  ];
  List<DownloadJob> get active => [
    for (final job in jobs)
      if (job.active || job.converting) job,
  ];

  /// 可暂停集合（302 P1）：converting 后端 pause 无效，
  /// 暂停命令/钮可用态只认 job.active，不假报已暂停。
  List<DownloadJob> get pausable => [
    for (final job in jobs)
      if (job.active) job,
  ];
  List<DownloadJob> get resumable => [
    for (final job in jobs)
      if (job.resumable) job,
  ];
  int get bytes => completed.fold(0, (sum, job) => sum + job.bytes);
  int get latest =>
      jobs.fold(0, (max, job) => job.created > max ? job.created : max);
}

bool _ongoing(Drama drama) =>
    drama.releaseStatus == 'ongoing' ||
    drama.remark.contains('更新至') ||
    drama.remark.contains('未完结') ||
    drama.remark.contains('连载');

bool _finished(Drama drama) =>
    !_ongoing(drama) &&
    (drama.releaseStatus == 'finished' ||
        drama.releaseStatus == 'completed' ||
        drama.remark.contains('已完结') ||
        drama.remark.contains('完结') ||
        RegExp(r'^全\d+集').hasMatch(drama.remark.trim()));

class TvDownloadsPage extends StatefulWidget {
  const TvDownloadsPage({
    super.key,
    required this.store,
    required this.downloads,
    required this.converter,
    required this.merges,
  });
  final LocalStore store;
  final DownloadOverview downloads;
  final DownloadConverter converter;
  final MergeQueue merges;

  @override
  State<TvDownloadsPage> createState() => _TvDownloadsPageState();
}

class _TvDownloadsPageState extends State<TvDownloadsPage> {
  _Tab _tab = _Tab.all;
  _TaskFilter _taskFilter = _TaskFilter.all;
  _ReleaseFilter _releaseFilter = _ReleaseFilter.all;
  String _source = '';
  String _query = '';
  bool _batch = false;
  final _selected = <String>{};
  bool _busy = false;
  final _searchController = TextEditingController();

  // 显式焦点节点：头行三钮/全选、页签、搜索/清除、站源
  // 胶囊、合集行/行控制钮、合并行、批量底栏五钮。段表
  // 由 tvSectionPageKey 按行分区走（头→签→搜索→胶囊→
  // 列表→底栏），左边缘交外层（push 页停住不斜跳）。
  final _filterFocus = FocusNode(debugLabel: 'tv-downloads-filter');
  final _batchFocus = FocusNode(debugLabel: 'tv-downloads-batch');
  final _moreFocus = FocusNode(debugLabel: 'tv-downloads-more');
  final _selectAllFocus = FocusNode(debugLabel: 'tv-downloads-select-all');
  final _clearMergesFocus = FocusNode(debugLabel: 'tv-downloads-clear-merges');
  final _tabFocus = [
    for (final tab in _Tab.values)
      FocusNode(debugLabel: 'tv-downloads-tab-${tab.name}'),
  ];
  final _searchFocus = FocusNode(debugLabel: 'tv-downloads-search');
  final _searchClearFocus = FocusNode(debugLabel: 'tv-downloads-search-clear');
  final _chipNodes = <String, FocusNode>{};
  final _rowNodes = <String, FocusNode>{};
  final _rowControlNodes = <String, FocusNode>{};
  final _mergeNodes = <String, FocusNode>{};
  final _barNodes = [
    for (var i = 0; i < 5; i++) FocusNode(debugLabel: 'tv-downloads-bar-$i'),
  ];

  /// 最后聚焦合集行（异步消失落相邻，300 口径）：任务
  /// 完成/被删/归档/筛选后正聚焦行被拆且焦点悬空时，
  /// 落原位置相邻行，无存活行落当前页签；焦点已在真实
  /// 节点（底栏/头行/弹层）时不抢。
  (String, int)? _lastRow;
  var _guardScheduled = false;

  /// 最后聚焦合并行（任务 id+序号）：取消/完成/清除后
  /// 取消钮被拆、焦点悬空时落相邻未结束行，无存活行落
  /// 清除已结束钮/当前页签（305 F2，此前 merges 不在行
  /// 守卫内，取消后整页无高亮）。
  (int, int)? _lastMerge;
  var _mergeGuardScheduled = false;

  /// 自带窄侧栏（302 对齐糖葫芦，复用壳层 TvSideRail）：
  /// 内容左边缘回侧栏下载项，侧栏右键回当前页签，OK 切
  /// 其他入口以 result 回壳层分发不叠栈。
  final _railKey = GlobalKey<TvSideRailState>();
  Timer? _entryFocusTimer;

  /// 批量底栏最后聚焦钮序号（305）：动作后该钮变禁用
  /// （保留清勾选/暂停后无可暂停/导出删副本清勾选）时
  /// 焦点会掉 scope，守卫据此落最近可用钮/任务行，不停
  /// 灰钮不困死。焦点落到底栏外真实节点即清（弹层期
  /// 不清，导出/确认弹窗关后还要还焦底栏）。
  int? _lastBarIndex;
  var _barGuardScheduled = false;

  void _trackBarFocus() {
    final primary = FocusManager.instance.primaryFocus;
    if (primary == null ||
        primary is FocusScopeNode ||
        _barNodes.contains(primary) ||
        pageRouteCovered(context)) {
      return;
    }
    _lastBarIndex = null;
  }

  void _sideSelect(TvSideDestination destination) {
    // busy 期（批量命令/导出）侧栏 OK 不切页（302 风险），
    // 明说等待，不丢正在执行的动作上下文。
    if (_busy && destination != TvSideDestination.downloads) {
      showMessage(context, tr('正在处理下载任务，请稍候'));
      return;
    }
    if (destination == TvSideDestination.downloads) {
      _focusEntryLater();
      return;
    }
    // 批量态先退批量（与 BACK 同口径），不直接切页丢选择。
    if (_batch) {
      _toggleBatch();
      return;
    }
    Navigator.of(context).pop(destination);
  }

  FocusNode _nodeIn(Map<String, FocusNode> pool, String id) =>
      pool.putIfAbsent(id, () => FocusNode(debugLabel: 'tv-downloads-$id'));

  bool get _filterActive =>
      _taskFilter != _TaskFilter.all || _releaseFilter != _ReleaseFilter.all;

  /// push 首焦限时重试（305 B 同历史/追剧）：此前只靠
  /// 页签 autofocus 一次，路由转场/上一页还焦竞态顶掉
  /// 后整页无高亮。150ms×12 重试到焦点真进本页（侧栏
  /// /内容任一真实节点）为止，用户已移焦不抢。
  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_trackBarFocus);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      var attempts = 0;
      bool insidePage() {
        final primary = FocusManager.instance.primaryFocus;
        if (primary == null || primary is FocusScopeNode) return false;
        var inside = false;
        primary.context?.visitAncestorElements((element) {
          if (element == context) {
            inside = true;
            return false;
          }
          return true;
        });
        return inside;
      }

      void land() {
        if (!mounted || pageRouteCovered(context) || insidePage()) return;
        // 无下载权限时页签行不建：落头行更多钮（刷新记录
        // 可重试），不悬空重试到超时整页无高亮（305 F2）。
        for (final node in [_tabFocus[_tab.index], _moreFocus]) {
          if (focusNodeAttached(node) && node.canRequestFocus) {
            revealFocus(node);
            return;
          }
        }
      }

      land();
      _entryFocusTimer = Timer.periodic(const Duration(milliseconds: 150), (
        timer,
      ) {
        if (!mounted || ++attempts > 12 || insidePage()) {
          timer.cancel();
          return;
        }
        land();
      });
    });
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_trackBarFocus);
    _entryFocusTimer?.cancel();
    _searchController.dispose();
    for (final node in [
      _filterFocus,
      _batchFocus,
      _moreFocus,
      _selectAllFocus,
      _clearMergesFocus,
      ..._tabFocus,
      _searchFocus,
      _searchClearFocus,
      ..._barNodes,
    ]) {
      node.dispose();
    }
    for (final pool in [_chipNodes, _rowNodes, _rowControlNodes, _mergeNodes]) {
      for (final node in pool.values) {
        node.dispose();
      }
    }
    super.dispose();
  }

  /// 门控后可见任务（隐藏模块的下载不列，记录保留）。
  List<DownloadJob> get _visibleJobs {
    final gated = {for (final site in widget.store.gatedSources()) site.id};
    return [
      for (final job in widget.downloads.jobs)
        if (gated.contains(job.drama.source) && job.state != 'removing') job,
    ];
  }

  List<_Collection> get _collections {
    final byDrama = <String, List<DownloadJob>>{};
    for (final job in _visibleJobs) {
      (byDrama[job.drama.id] ??= []).add(job);
    }
    final collections =
        [
          for (final jobs in byDrama.values)
            _Collection(
              jobs.reduce((a, b) => b.created > a.created ? b : a).drama,
              jobs
                ..sort((a, b) => a.episode.number.compareTo(b.episode.number)),
            ),
        ]..sort((a, b) {
          final byLatest = b.latest.compareTo(a.latest);
          return byLatest != 0
              ? byLatest
              : a.drama.title.compareTo(b.drama.title);
        });
    return collections;
  }

  bool _tabMatches(_Collection item) => switch (_tab) {
    _Tab.all => item.jobs.isNotEmpty,
    _Tab.downloading => item.pending.isNotEmpty,
    _Tab.downloaded => item.downloaded.isNotEmpty,
    _Tab.kept => item.kept.isNotEmpty,
    _Tab.merges => false,
  };

  bool _taskMatches(_Collection item) => switch (_taskFilter) {
    _TaskFilter.all => true,
    _TaskFilter.unfinished => item.pending.isNotEmpty,
    _TaskFilter.running => item.active.isNotEmpty,
    _TaskFilter.paused => item.jobs.any((job) => job.state == 'paused'),
    _TaskFilter.failed => item.jobs.any((job) => job.state == 'failed'),
    _TaskFilter.downloaded => item.downloaded.isNotEmpty,
    _TaskFilter.kept => item.kept.isNotEmpty,
  };

  bool _releaseMatches(_Collection item) => switch (_releaseFilter) {
    _ReleaseFilter.all => true,
    _ReleaseFilter.ongoing => _ongoing(item.drama),
    _ReleaseFilter.finished => _finished(item.drama),
  };

  List<_Collection> get _visible {
    var items = [
      for (final item in _collections)
        if (_tabMatches(item) &&
            _taskMatches(item) &&
            _releaseMatches(item) &&
            (_source.isEmpty || item.drama.source == _source))
          item,
    ];
    if (_query.trim().isNotEmpty) {
      final hits = {
        for (final hit in searchDownloadedDramas([
          for (final item in items) DownloadedDrama(item.drama, const [], 0),
        ], _query))
          hit.drama.id,
      };
      items = [
        for (final item in items)
          if (hits.contains(item.drama.id)) item,
      ];
    }
    return items;
  }

  List<MergeTask> get _visibleMerges {
    final gated = {for (final site in widget.store.gatedSources()) site.id};
    var tasks = [
      for (final task in widget.merges.tasks.reversed)
        if (gated.contains(task.drama.source) &&
            (_source.isEmpty || task.drama.source == _source))
          task,
    ];
    if (_query.trim().isNotEmpty) {
      final hits = {
        for (final hit in searchDownloadedDramas([
          for (final task in tasks) DownloadedDrama(task.drama, const [], 0),
        ], _query))
          hit.drama.id,
      };
      tasks = [
        for (final task in tasks)
          if (hits.contains(task.drama.id)) task,
      ];
    }
    return tasks;
  }

  List<SourceSite> get _sources =>
      downloadSources(_visibleJobs, allowed: widget.store.gatedSources());

  int _countEpisodes(List<_Collection> items) => items.fold(
    0,
    (sum, item) =>
        sum +
        switch (_tab) {
          _Tab.downloading => item.pending.length,
          _Tab.downloaded => item.downloaded.length,
          _Tab.kept => item.kept.length,
          _ => item.jobs.length,
        },
  );

  void _scheduleRowGuard(List<_Collection> items) {
    final last = _lastRow;
    if (last == null || _guardScheduled) return;
    final ids = [for (final item in items) item.drama.id];
    final at = ids.indexOf(last.$1);
    if (at >= 0) {
      _lastRow = (last.$1, at);
      return;
    }
    _guardScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _guardScheduled = false;
      if (!mounted || pageRouteCovered(context)) return;
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null && primary is! FocusScopeNode) return;
      final now = _tab == _Tab.merges ? const <_Collection>[] : _visible;
      if (now.isNotEmpty) {
        final neighbor = now[last.$2.clamp(0, now.length - 1)];
        final node = _rowNodes[neighbor.drama.id];
        if (node != null && focusNodeAttached(node) && node.canRequestFocus) {
          _lastRow = (neighbor.drama.id, now.indexOf(neighbor));
          revealFocus(node);
          return;
        }
      }
      _lastRow = null;
      final tab = _tabFocus[_tab.index];
      if (focusNodeAttached(tab)) revealFocus(tab);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 合并行守卫：正聚焦任务取消/完成/被清除后取消钮拆掉、
  /// 焦点悬空时落原位置相邻未结束行（跳过已结束无节点
  /// 行），无存活行落清除已结束钮/当前页签；焦点已在真实
  /// 节点（头行清除钮等）不抢。
  void _scheduleMergeGuard(List<MergeTask> tasks) {
    final last = _lastMerge;
    if (last == null || _mergeGuardScheduled) return;
    final at = tasks.indexWhere((task) => task.id == last.$1);
    if (at >= 0 && !tasks[at].finished) {
      _lastMerge = (last.$1, at);
      return;
    }
    _mergeGuardScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _mergeGuardScheduled = false;
      if (!mounted || pageRouteCovered(context)) return;
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null && primary is! FocusScopeNode) return;
      final now = _tab == _Tab.merges ? _visibleMerges : const <MergeTask>[];
      // 原位置起向后、再向前找未结束且已构建的行。
      for (var distance = 0; distance < now.length; distance++) {
        for (final index in [last.$2 + distance, last.$2 - distance]) {
          if (index < 0 || index >= now.length) continue;
          final task = now[index];
          if (task.finished) continue;
          final node = _mergeNodes['merge-${task.id}'];
          if (node != null && focusNodeAttached(node) && node.canRequestFocus) {
            _lastMerge = (task.id, index);
            revealFocus(node);
            return;
          }
        }
      }
      _lastMerge = null;
      for (final node in [_clearMergesFocus, _tabFocus[_tab.index]]) {
        if (focusNodeAttached(node) && node.canRequestFocus) {
          revealFocus(node);
          return;
        }
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 进内容落点：当前页签优先，无权限页签未挂载时落头行
  /// 更多钮，不落未挂载节点悬空。
  void _focusEntryLater() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      for (final node in [_tabFocus[_tab.index], _moreFocus]) {
        if (focusNodeAttached(node) && node.canRequestFocus) {
          revealFocus(node);
          return;
        }
      }
    });
  }

  void _focusLater(FocusNode node) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && focusNodeAttached(node) && node.canRequestFocus) {
        revealFocus(node);
      }
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (error) {
      if (mounted) showMessage(context, error.toString());
    } finally {
      await widget.downloads.refresh();
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 批量控制命令（pause/resume/archive/restore/remove）：
  /// 真实执行+失败逐项反馈，成功报处理集数。
  Future<DownloadBatchResult> _controlJobs(
    String command,
    List<DownloadJob> jobs, {
    required String done,
  }) async {
    if (jobs.isEmpty) return const DownloadBatchResult();
    var outcome = const DownloadBatchResult();
    await _run(() async {
      final result = outcome = await controlDownloadJobs(
        AppScope.of(context).repository,
        command,
        [for (final job in jobs) job.id],
      );
      if (!mounted) return;
      showMessage(
        context,
        result.failures.isEmpty
            ? tr('{0}（{1} 集）', [done, result.completed.length])
            : tr('{0} 集未能处理：{1}', [
                result.failures.length,
                result.failures.values.first,
              ]),
      );
    });
    return outcome;
  }

  /// 批量动作后保留勾选：只留含失败集的合集重试（302 P2
  /// 失败清勾选无法重试），成功/已消失的清掉。
  void _retainFailedSelection(
    List<_Collection> selected,
    DownloadBatchResult result,
  ) {
    setState(() {
      _selected
        ..clear()
        ..addAll([
          for (final item in selected)
            if (item.jobs.any((job) => result.failures.containsKey(job.id)))
              item.drama.id,
        ]);
    });
  }

  List<_Collection> _selectedItems(List<_Collection> items) => [
    for (final item in items)
      if (_selected.contains(item.drama.id)) item,
  ];

  void _selectTab(_Tab tab) {
    if (tab == _tab) return;
    setState(() {
      _tab = tab;
      _selected.clear();
      if (tab == _Tab.merges) _batch = false;
    });
  }

  void _toggleBatch() {
    _lastBarIndex = null;
    if (_batch) {
      setState(() {
        _batch = false;
        _selected.clear();
      });
      _focusLater(_batchFocus);
      return;
    }
    setState(() {
      _batch = true;
      _selected.clear();
    });
    // 进批量落首行方便逐项勾选；空列表底栏五钮全禁用
    // 跳过焦点链，落回批量钮本身不困焦（再按退出批量）。
    final items = _visible;
    if (items.isNotEmpty) {
      final node = _nodeIn(_rowNodes, items.first.drama.id);
      _focusLater(node);
    } else {
      _focusLater(_batchFocus);
    }
  }

  void _toggleSelected(_Collection item) => setState(() {
    if (!_selected.remove(item.drama.id)) _selected.add(item.drama.id);
  });

  Future<void> _openFilter() async {
    final result = await showDialog<(_TaskFilter, _ReleaseFilter)>(
      context: context,
      builder: (_) => _FilterDialog(task: _taskFilter, release: _releaseFilter),
    );
    if (!mounted) return;
    if (result != null) {
      setState(() {
        _taskFilter = result.$1;
        _releaseFilter = result.$2;
        _selected.clear();
      });
    }
    // 应用/取消/返回都还焦筛选钮。
    _focusLater(_filterFocus);
  }

  Future<void> _openMore() async {
    final jobs = _visibleJobs;
    final action = await showDialog<String>(
      context: context,
      builder: (_) => _MoreMenu(
        canPause: jobs.any((job) => job.active),
        canResume: jobs.any((job) => job.resumable),
        canClear: jobs.any((job) => job.completed && !job.archived),
      ),
    );
    if (!mounted) return;
    // 菜单关后先还焦更多钮，确认弹窗首焦随后接管。
    _focusLater(_moreFocus);
    if (action != null) await _moreAction(action);
  }

  Future<void> _moreAction(String action) async {
    // 确认弹窗首焦接管，关后再还焦更多钮。
    final jobs = _visibleJobs;
    switch (action) {
      case 'pause-all':
        final active = [
          for (final job in jobs)
            if (job.active) job,
        ];
        if (active.isEmpty) {
          showMessage(context, tr('没有正在下载的任务'));
          return;
        }
        await _controlJobs('pause', active, done: tr('已全部暂停'));
      case 'resume-all':
        final resumable = [
          for (final job in jobs)
            if (job.resumable) job,
        ];
        if (resumable.isEmpty) {
          showMessage(context, tr('没有可继续的任务'));
          return;
        }
        await _controlJobs('resume', resumable, done: tr('已全部继续'));
      case 'clear-completed':
        final targets = [
          for (final job in jobs)
            if (job.completed && !job.archived) job,
        ];
        if (targets.isEmpty) {
          showMessage(context, tr('没有已完成可清理的任务'));
          return;
        }
        if (!await confirmRemoval(
              context,
              title: tr('清理已完成任务，保留视频？'),
              message: tr('共 {0} 集将移入「已保留视频」，视频文件保留，可在该页签取消保留。', [
                targets.length,
              ]),
              action: tr('清理'),
            ) ||
            !mounted) {
          _focusLater(_moreFocus);
          return;
        }
        await _controlJobs('archive', targets, done: tr('已清理，视频已保留'));
        if (mounted) _focusLater(_moreFocus);
      case 'refresh':
        await widget.downloads.refresh();
        if (mounted) showMessage(context, tr('记录已刷新'));
    }
  }

  Future<void> _batchPause(List<_Collection> items) => _controlJobs('pause', [
    for (final item in _selectedItems(items)) ...item.pausable,
  ], done: tr('已暂停'));

  Future<void> _batchResume(List<_Collection> items) => _controlJobs('resume', [
    for (final item in _selectedItems(items)) ...item.resumable,
  ], done: tr('已继续'));

  Future<void> _batchKeep(List<_Collection> items) async {
    final selected = _selectedItems(items);
    final toKeep = [for (final item in selected) ...item.downloaded];
    final toRestore = [for (final item in selected) ...item.kept];
    final DownloadBatchResult result;
    if (toKeep.isNotEmpty) {
      result = await _controlJobs('archive', toKeep, done: tr('视频已保留'));
    } else if (toRestore.isNotEmpty) {
      result = await _controlJobs('restore', toRestore, done: tr('已取消保留'));
    } else {
      return;
    }
    if (!mounted) return;
    // 保留/取消保留后合集可能离开当前页签：成功清勾选、
    // 失败保留勾选重试，焦点由行守卫落相邻存活行。
    _retainFailedSelection(selected, result);
  }

  Future<void> _batchDelete(List<_Collection> items) async {
    final selected = _selectedItems(items);
    final jobs = [for (final item in selected) ...item.jobs];
    if (jobs.isEmpty) return;
    if (!await confirmRemoval(
          context,
          title: tr('删除 {0} 部剧？', [selected.length]),
          message: tr('共 {0} 集，任务与视频文件会一起删除。', [jobs.length]),
          action: tr('删除'),
        ) ||
        !mounted) {
      _focusLater(_barNodes[4]);
      return;
    }
    final deletedAt = items.indexWhere(
      (item) => _selected.contains(item.drama.id),
    );
    final result = await _controlJobs('remove', jobs, done: tr('已删除'));
    if (!mounted) return;
    _retainFailedSelection(selected, result);
    // 删后落原位置相邻存活行（302 P2 不跳首行）；无存活
    // 落当前页签（不困在底栏已灰的删除钮上）。
    final now = _visible;
    if (now.isNotEmpty) {
      final neighbor = now[deletedAt.clamp(0, now.length - 1)];
      _focusLater(_nodeIn(_rowNodes, neighbor.drama.id));
    } else {
      _focusLater(_tabFocus[_tab.index]);
    }
  }

  Future<void> _batchExport(List<_Collection> items) async {
    final selected = _selectedItems(items);
    final jobs = [for (final item in selected) ...item.completed];
    if (jobs.isEmpty || _busy) return;
    // busy 同步置位（302 P2）：等权限期间连按不双开导出。
    setState(() => _busy = true);
    final repository = AppScope.of(context).repository;
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context, rootNavigator: true);
    try {
      // PC 无存储权限申请：直接写系统下载文件夹。
      if (!desktopPlatform && !await AppDevice.requestVideoExport()) {
        throw AppFailure(tr('未获得存储权限，无法导出'));
      }
    } catch (error) {
      if (mounted) setState(() => _busy = false);
      messenger.showSnackBar(SnackBar(content: Text('$error')));
      return;
    }
    if (!mounted) return;
    final delete = widget.store.deleteAfterManualExport;
    final exported = ValueNotifier(0);
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => PopScope(
          canPop: false,
          child: AlertDialog(
            title: Text(tr(desktopPlatform ? '导出到下载文件夹' : '导出到 Movies')),
            content: Focus(
              autofocus: true,
              child: ValueListenableBuilder(
                valueListenable: exported,
                builder: (context, count, _) => Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 16,
                  children: [
                    Text(tr('已导出 {0} / {1} 集', [count, jobs.length])),
                    LinearProgressIndicator(
                      value: jobs.isEmpty ? 0 : count / jobs.length,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final failures = <String>[];
    final failedJobIds = <String>{};
    String? exportedPath;
    for (final job in jobs) {
      try {
        if (desktopPlatform) {
          exportedPath = await exportDownloadDesktop(
            repository,
            job,
            delete: delete,
          );
        } else {
          await exportDownload(repository, job, delete: delete);
        }
        exported.value++;
      } catch (error) {
        failures.add('$error');
        failedJobIds.add(job.id);
      }
    }
    navigator.pop();
    exported.dispose();
    await widget.downloads.refresh();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          failures.isEmpty
              ? desktopPlatform && exportedPath != null
                    ? tr('已导出 {0} 集到 {1}', [
                        exported.value,
                        exportedPath.substring(
                          0,
                          exportedPath.lastIndexOf(RegExp(r'[/\\]')),
                        ),
                      ])
                    : tr('已导出 {0} 集到 Movies', [exported.value])
              : tr('{0} 集未能导出：{1}', [failures.length, failures.first]),
        ),
      ),
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (delete) {
      // 导出删副本后成功清勾选，失败保留勾选重试。
      _retainFailedSelection(
        selected,
        DownloadBatchResult(failures: {for (final id in failedJobIds) id: ''}),
      );
    }
    _focusLater(_barNodes[0]);
  }

  Future<void> _openCollection(_Collection item) async {
    if (item.completed.isNotEmpty) {
      await openPage<void>(
        context,
        (_) => DownloadedDramaPage(
          store: widget.store,
          downloads: widget.downloads,
          merges: widget.merges,
          drama: item.drama,
        ),
        target: ('downloaded', item.drama.id),
      );
      // 从已下载剧页返回还焦原行（行已消失则守卫落相邻）。
      if (mounted) _focusLater(_nodeIn(_rowNodes, item.drama.id));
      return;
    }
    // 只有未完成任务：OK 直接暂停/继续整部（单集控制
    // 在行尾钮按部聚合，逐集状态在行内摘要可见）。
    if (item.pausable.isNotEmpty) {
      unawaited(_controlJobs('pause', item.pausable, done: tr('已暂停')));
    } else if (item.resumable.isNotEmpty) {
      unawaited(_controlJobs('resume', item.resumable, done: tr('已继续')));
    }
  }

  /// PC 照 TV 版式（双模输入）；真 TV 为 false，右键菜单/
  /// hover 只在 PC 启用，遥控路径零变化。
  bool get _pcTv => AppScope.pcTvLayoutOf(context);

  /// PC 右键菜单（合集行）：暂停/继续/保留/删除复用批量
  /// 同款命令与确认，不另造动作；无对应状态的项不出现。
  Future<void> _showRowMenu(_Collection item, Offset position) async {
    _nodeIn(_rowNodes, item.drama.id).requestFocus();
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(position.dx, position.dy, 0, 0),
        Offset.zero & overlay.size,
      ),
      items: [
        PopupMenuItem(value: 'open', enabled: !_busy, child: Text(tr('打开'))),
        if (item.pausable.isNotEmpty)
          PopupMenuItem(
            value: 'pause',
            enabled: !_busy,
            child: Text(tr('暂停下载')),
          ),
        if (item.resumable.isNotEmpty)
          PopupMenuItem(
            value: 'resume',
            enabled: !_busy,
            child: Text(
              item.jobs.any((job) => job.state == 'failed')
                  ? tr('重试下载')
                  : tr('继续下载'),
            ),
          ),
        if (item.downloaded.isNotEmpty)
          PopupMenuItem(value: 'keep', enabled: !_busy, child: Text(tr('保留视频')))
        else if (item.kept.isNotEmpty)
          PopupMenuItem(
            value: 'restore',
            enabled: !_busy,
            child: Text(tr('取消保留')),
          ),
        PopupMenuItem(value: 'delete', enabled: !_busy, child: Text(tr('删除'))),
      ],
    );
    if (action == null || !mounted) return;
    switch (action) {
      case 'open':
        await _openCollection(item);
      case 'pause':
        await _controlJobs('pause', item.pausable, done: tr('已暂停'));
      case 'resume':
        await _controlJobs('resume', item.resumable, done: tr('已继续'));
      case 'keep':
        await _controlJobs('archive', item.downloaded, done: tr('视频已保留'));
      case 'restore':
        await _controlJobs('restore', item.kept, done: tr('已取消保留'));
      case 'delete':
        if (!await confirmRemoval(
              context,
              title: tr('删除《{0}》？', [item.drama.title]),
              message: tr('共 {0} 集，任务与视频文件会一起删除。', [item.jobs.length]),
              action: tr('删除'),
            ) ||
            !mounted) {
          _focusLater(_nodeIn(_rowNodes, item.drama.id));
          return;
        }
        await _controlJobs('remove', item.jobs, done: tr('已删除'));
    }
  }

  /// 当前列表首个已构建行节点（合集/合并）：深滚后首行
  /// 已卸载、合并首行已结束无取消钮时只认首行会吞键，
  /// 扫到第一个真挂载可聚焦行落过去（305 F2）；全无
  /// 已构建行返回 null，调用方停住不吞出假落点。
  FocusNode? _firstBuiltRowNode() {
    final nodes = _tab == _Tab.merges
        ? [
            for (final task in _visibleMerges)
              if (!task.finished) _mergeNodes['merge-${task.id}'],
          ]
        : [for (final item in _visible) _rowNodes[item.drama.id]];
    for (final node in nodes) {
      if (node != null && focusNodeAttached(node) && node.canRequestFocus) {
        return node;
      }
    }
    return null;
  }

  /// 批量底栏首个可用钮（禁用钮 canRequestFocus 为假跳过）。
  FocusNode? _firstBarNode() {
    for (final node in _barNodes) {
      if (focusNodeAttached(node) && node.canRequestFocus) return node;
    }
    return null;
  }

  /// 列表行上下显式逐行（305 B）：首行上键落站源胶囊
  /// 首格/搜索框，其余上/下逐行落相邻行主节点，末行
  /// 下键交行分区（批量底栏）。头部钉住后深滚缓存行与
  /// 头部全局坐标重叠，收集分行会并行误落，故列表竖移
  /// 不走收集表。非上下键不接。
  KeyEventResult? _rowVerticalKey(
    int index,
    int count,
    FocusNode? Function(int index) nodeAt,
    KeyEvent event,
  ) {
    if (event is KeyUpEvent || pageRouteCovered(context)) return null;
    final up = event.logicalKey == LogicalKeyboardKey.arrowUp;
    final down = event.logicalKey == LogicalKeyboardKey.arrowDown;
    if (!up && !down) return null;
    void land(FocusNode? node) {
      if (node != null && focusNodeAttached(node) && node.canRequestFocus) {
        revealFocus(node);
      }
    }

    bool usable(FocusNode? node) =>
        node != null && focusNodeAttached(node) && node.canRequestFocus;

    if (up) {
      // 跳过无节点行（合并已结束行无取消钮）：逐行向上找
      // 第一个真挂载可聚焦行，全无才回胶囊/搜索框，不吞键。
      for (var i = index - 1; i >= 0; i--) {
        if (usable(nodeAt(i))) {
          land(nodeAt(i));
          return KeyEventResult.handled;
        }
      }
      land(
        _sources.length > 1 && _tab != _Tab.merges
            ? _chipNodes['chip-']
            : _searchFocus,
      );
      return KeyEventResult.handled;
    }
    for (var i = index + 1; i < count; i++) {
      if (usable(nodeAt(i))) {
        land(nodeAt(i));
        return KeyEventResult.handled;
      }
    }
    // 下方无可聚焦行：批量态显式落底栏首个可用钮（底栏
    // 段表化，不走收集式分行，深滚缓存行与底栏重叠会误
    // 落）；底栏全禁用停在任务行。合并页无底栏停住。
    // 非批量合集交行分区（下方无其它段，停住口径不变）。
    if (_batch && _tab != _Tab.merges) {
      land(_firstBarNode());
      return KeyEventResult.handled;
    }
    if (_tab == _Tab.merges) return KeyEventResult.handled;
    return null;
  }

  /// 批量底栏显式段表（305 F2）：左右逐可用钮（禁用跳
  /// 过）、左边缘回自带侧栏、上键落末个已构建任务行、
  /// 下键停住。不走收集式分行——深滚缓存行全局坐标与
  /// 钉住底栏重叠，收集表会把缓存行并进底栏行误落。
  /// null=焦点不在底栏，本表不接。
  KeyEventResult? _barKey(KeyEvent event) {
    if (event is KeyUpEvent || pageRouteCovered(context)) return null;
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.arrowLeft &&
        key != LogicalKeyboardKey.arrowRight &&
        key != LogicalKeyboardKey.arrowUp &&
        key != LogicalKeyboardKey.arrowDown) {
      return null;
    }
    final primary = FocusManager.instance.primaryFocus;
    if (primary == null || !_barNodes.contains(primary)) return null;
    final nodes = [
      for (final node in _barNodes)
        if (focusNodeAttached(node) && node.canRequestFocus) node,
    ];
    final at = nodes.indexOf(primary);
    if (at < 0) return null;
    void land(FocusNode? node) {
      if (node != null && focusNodeAttached(node) && node.canRequestFocus) {
        revealFocus(node);
      }
    }

    switch (key) {
      case LogicalKeyboardKey.arrowLeft:
        if (at == 0) {
          _railKey.currentState?.focusSelected();
        } else {
          land(nodes[at - 1]);
        }
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowRight:
        if (at < nodes.length - 1) land(nodes[at + 1]);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        // 末个已构建行（深滚时末行未卸载才算，缓存行不算
        // 假落点）；无已构建行落当前页签。
        FocusNode? target;
        for (final item in _visible.reversed) {
          final node = _rowNodes[item.drama.id];
          if (node != null && focusNodeAttached(node) && node.canRequestFocus) {
            target = node;
            break;
          }
        }
        land(target ?? _tabFocus[_tab.index]);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
        return KeyEventResult.handled;
      default:
        return null;
    }
  }

  /// 头部三行显式节点段表（305 B 同历史页；头行/页签/
  /// 搜索本已钉在列表上方不随滚动）：头行钮逐格、页签
  /// 逐格、搜索↔清除逐格，上下在三行间显式往返
  /// （头行下→选中页签、页签上→头行首钮、页签下→
  /// 搜索、搜索上→选中页签），左边缘回自带侧栏；
  /// 搜索下键交行分区进站源胶囊/列表。null=不接。
  KeyEventResult? _headKey(KeyEvent event) {
    if (event is KeyUpEvent) return null;
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.arrowLeft &&
        key != LogicalKeyboardKey.arrowRight &&
        key != LogicalKeyboardKey.arrowUp &&
        key != LogicalKeyboardKey.arrowDown) {
      return null;
    }
    if (pageRouteCovered(context) || textFieldKeepsKey(key)) return null;
    List<FocusNode> row(List<FocusNode> nodes) => [
      for (final node in nodes)
        if (focusNodeAttached(node) && node.canRequestFocus) node,
    ];
    final header = row([
      _selectAllFocus,
      _clearMergesFocus,
      _filterFocus,
      _batchFocus,
      _moreFocus,
    ]);
    final tabs = row(_tabFocus);
    final search = row([_searchFocus, _searchClearFocus]);
    final chips = _sources.length > 1 && _tab != _Tab.merges
        ? row([
            for (final id in ['', for (final site in _sources) site.id])
              ?_chipNodes['chip-$id'],
          ])
        : const <FocusNode>[];
    final primary = FocusManager.instance.primaryFocus;
    if (primary == null) return null;
    final (nodes, at) = switch ((
      header.indexOf(primary),
      tabs.indexOf(primary),
      search.indexOf(primary),
      chips.indexOf(primary),
    )) {
      (final i, _, _, _) when i >= 0 => (header, i),
      (_, final i, _, _) when i >= 0 => (tabs, i),
      (_, _, final i, _) when i >= 0 => (search, i),
      (_, _, _, final i) when i >= 0 => (chips, i),
      _ => (const <FocusNode>[], -1),
    };
    if (at < 0) return null;
    void land(FocusNode? node) {
      if (node != null && focusNodeAttached(node) && node.canRequestFocus) {
        revealFocus(node);
      }
    }

    switch (key) {
      case LogicalKeyboardKey.arrowLeft:
        if (at == 0) {
          _railKey.currentState?.focusSelected();
        } else {
          land(nodes[at - 1]);
        }
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowRight:
        if (at < nodes.length - 1) land(nodes[at + 1]);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        if (identical(nodes, tabs)) {
          land(header.firstOrNull);
        } else if (identical(nodes, search)) {
          land(_tabFocus[_tab.index]);
        } else if (identical(nodes, chips)) {
          land(_searchFocus);
        }
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
        if (identical(nodes, header)) {
          // 无权限页签未挂载：land 空转停在头行，不落未
          // 挂载页签悬空（下方只有空态说明）。
          land(_tabFocus[_tab.index]);
          return KeyEventResult.handled;
        }
        if (identical(nodes, tabs)) {
          land(_searchFocus);
          return KeyEventResult.handled;
        }
        // 搜索/胶囊下键显式落胶囊首格/列表首行：头部钉
        // 住后深滚列表缓存行与头部重叠，收集分行不可靠。
        if (identical(nodes, search) && chips.isNotEmpty) {
          land(chips.first);
          return KeyEventResult.handled;
        }
        land(_firstBuiltRowNode());
        return KeyEventResult.handled;
      default:
        return null;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.store,
      widget.downloads,
      widget.converter,
      widget.merges,
    ]),
    builder: (context, _) {
      final available = widget.downloads.available;
      // 站源筛选残留自清（302 P1）：该站源任务删光后
      // _source 不在站源列表自动清零，不滤成空无清除入口。
      if (_source.isNotEmpty && !_sources.any((site) => site.id == _source)) {
        _source = '';
      }
      final items = _tab == _Tab.merges ? const <_Collection>[] : _visible;
      // 勾选剪枝（302 P1 幽灵勾选）：只留当前可见合集，
      // 任务消失/筛选变化后计数与底栏可用态不虚报。
      if (_batch) {
        _selected.retainAll([for (final item in items) item.drama.id]);
      }
      if (available && _tab != _Tab.merges) _scheduleRowGuard(items);
      if (available && _tab == _Tab.merges) {
        _scheduleMergeGuard(_visibleMerges);
      }
      return PopScope(
        canPop: !_batch,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _batch) _toggleBatch();
        },
        child: Scaffold(
          body: Row(
            children: [
              TvSideRail(
                key: _railKey,
                store: widget.store,
                downloads: widget.downloads,
                pcTv: _pcTv,
                selected: TvSideDestination.downloads,
                onSelect: _sideSelect,
                onEnterContent: _focusEntryLater,
              ),
              Expanded(
                // 分区表只收内容子树（contentContext）：传整页
                // context 会把侧栏钮编进同一行，左键落侧栏相邻
                // 项而非当前项（302 风险：分区与 rail 隔离）。
                child: Builder(
                  builder: (contentContext) => Focus(
                    canRequestFocus: false,
                    skipTraversal: true,
                    onKeyEvent: (_, event) =>
                        _headKey(event) ??
                        _barKey(event) ??
                        tvSectionPageKey(
                          contentContext,
                          event,
                          onLeftEdge: () =>
                              _railKey.currentState?.focusSelected(),
                        ),
                    child: SafeArea(
                      bottom: false,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _header(context, items),
                          if (!available)
                            Expanded(
                              child: StatusView(
                                title: tr('当前用户没有下载权限'),
                                icon: Icons.lock_outline_rounded,
                              ),
                            )
                          else ...[
                            _tabRow(context),
                            _searchRow(context),
                            _countLine(context, items),
                            if (_sources.length > 1 && _tab != _Tab.merges)
                              _sourceChips(context),
                            Expanded(
                              child: _tab == _Tab.merges
                                  ? _mergeList(context)
                                  : _collectionList(context, items),
                            ),
                            if (_batch && _tab != _Tab.merges)
                              _batchBar(context, items),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );

  Widget _headerButton({
    required FocusNode focusNode,
    required String tooltip,
    required IconData icon,
    required VoidCallback onPressed,
    bool badge = false,
    bool autofocus = false,
  }) {
    final colors = Theme.of(context).colorScheme;
    // key 按焦点节点身份：进批量插入全选钮时同类型
    // FocusRing 按位置错位复用会把批量钮描边残留在筛选
    // 图标上（305 基线双白边），有 key 状态跟钮走。
    return FocusRing(
      key: ValueKey('tv-downloads-header-${focusNode.debugLabel}'),
      radius: 12,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          IconButton(
            focusNode: focusNode,
            autofocus: autofocus,
            tooltip: tooltip,
            onPressed: onPressed,
            icon: Icon(icon, size: 26),
          ),
          if (badge)
            Positioned(
              right: 6,
              top: 6,
              child: Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: colors.error,
                  shape: BoxShape.circle,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _header(BuildContext context, List<_Collection> items) {
    final merges = _tab == _Tab.merges;
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 14, 20, 6),
      child: Row(
        spacing: 8,
        children: [
          Expanded(
            child: Semantics(
              header: true,
              child: Text(
                _batch ? tr('已选 {0} 项', [_selected.length]) : tr('下载任务'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 30,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ),
          if (_batch && !merges)
            FocusRing(
              key: const ValueKey('tv-downloads-header-select-all'),
              radius: 20,
              child: TextButton(
                focusNode: _selectAllFocus,
                onPressed: () => setState(() {
                  final all = {for (final item in items) item.drama.id};
                  if (_selected.length == all.length) {
                    _selected.clear();
                  } else {
                    _selected
                      ..clear()
                      ..addAll(all);
                  }
                }),
                child: Text(
                  items.isNotEmpty && _selected.length == items.length
                      ? tr('取消全选')
                      : tr('全选'),
                ),
              ),
            ),
          if (merges)
            _headerButton(
              focusNode: _clearMergesFocus,
              tooltip: tr('清除已结束'),
              icon: Icons.clear_all_rounded,
              onPressed: _visibleMerges.any((task) => task.finished)
                  ? () {
                      widget.merges.clearFinished();
                      showMessage(context, tr('已清除结束的合并任务'));
                    }
                  : () => showMessage(context, tr('没有已结束的合并任务')),
            )
          else ...[
            _headerButton(
              focusNode: _filterFocus,
              tooltip: _filterActive ? tr('筛选（已生效）') : tr('筛选'),
              icon: Icons.filter_list_rounded,
              badge: _filterActive,
              onPressed: () => unawaited(_openFilter()),
            ),
            _headerButton(
              focusNode: _batchFocus,
              tooltip: _batch ? tr('退出批量') : tr('批量勾选'),
              icon: _batch ? Icons.check_box_rounded : Icons.checklist_rounded,
              onPressed: _toggleBatch,
            ),
          ],
          _headerButton(
            focusNode: _moreFocus,
            tooltip: tr('更多'),
            icon: Icons.more_vert_rounded,
            onPressed: () => unawaited(_openMore()),
          ),
        ],
      ),
    );
  }

  Widget _tabRow(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final labels = [tr('全部'), tr('下载中'), tr('已下载'), tr('已保留视频'), tr('合并')];
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 8, 28, 0),
      child: Row(
        spacing: 10,
        children: [
          for (final tab in _Tab.values)
            Semantics(
              selected: tab == _tab,
              child: FocusRing(
                radius: 12,
                scale: 1,
                child: Material(
                  color: tab == _tab
                      ? colors.error.withValues(alpha: .22)
                      : colors.surfaceContainer,
                  borderRadius: BorderRadius.circular(12),
                  child: InkWell(
                    focusNode: _tabFocus[tab.index],
                    autofocus: tab == _tab,
                    hoverColor: _pcTv
                        ? colors.onSurface.withValues(alpha: .08)
                        : null,
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => _selectTab(tab),
                    onFocusChange: (focused) {
                      if (focused) _selectTab(tab);
                    },
                    child: Container(
                      height: 46,
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      alignment: Alignment.center,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 6,
                        children: [
                          if (tab == _tab)
                            Icon(
                              Icons.check_rounded,
                              size: 18,
                              color: colors.error,
                            ),
                          Text(
                            labels[tab.index],
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: tab == _tab
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              color: tab == _tab
                                  ? colors.error
                                  : colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _searchRow(BuildContext context) {
    final searching = _query.trim().isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 14, 28, 0),
      child: FocusRing(
        radius: 999,
        child: FormTextField(
          controller: _searchController,
          focusNode: _searchFocus,
          onChanged: (value) => setState(() {
            _query = value;
            _selected.clear();
          }),
          decoration: InputDecoration(
            hintText: tr('搜索剧名、站源或分类'),
            prefixIcon: const Icon(Icons.search_rounded, size: 22),
            suffixIcon: searching
                ? IconButton(
                    focusNode: _searchClearFocus,
                    tooltip: tr('清除搜索'),
                    icon: const Icon(Icons.clear_rounded, size: 18),
                    onPressed: () {
                      _searchController.clear();
                      setState(() {
                        _query = '';
                        _selected.clear();
                      });
                      _focusLater(_searchFocus);
                    },
                  )
                : null,
            filled: true,
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 20,
              vertical: 14,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(999),
              borderSide: BorderSide.none,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(999),
              borderSide: BorderSide.none,
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(999),
              borderSide: BorderSide.none,
            ),
          ),
        ),
      ),
    );
  }

  Widget _countLine(BuildContext context, List<_Collection> items) {
    final colors = Theme.of(context).colorScheme;
    final text = _tab == _Tab.merges
        ? tr('合并任务 {0} 个', [_visibleMerges.length])
        : tr('{0} 部短剧 · {1} 集', [items.length, _countEpisodes(items)]);
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 10, 28, 0),
      child: Text(
        _filterActive && _tab != _Tab.merges ? '$text · ${tr('已筛选')}' : text,
        style: TextStyle(fontSize: 14, color: colors.onSurfaceVariant),
      ),
    );
  }

  Widget _sourceChips(BuildContext context) {
    Widget chip(String id, String label) => Semantics(
      selected: _source == id,
      child: FocusRing(
        radius: 999,
        child: ChoiceChip(
          key: ValueKey('tv-download-source-$id'),
          focusNode: _nodeIn(_chipNodes, 'chip-$id'),
          label: Text(label),
          showCheckmark: false,
          selected: _source == id,
          onSelected: (_) => setState(() {
            _source = id;
            _selected.clear();
          }),
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 10, 28, 0),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          chip('', tr('全部站源')),
          for (final site in _sources) chip(site.id, site.name),
        ],
      ),
    );
  }

  String _emptyTitle() {
    if (_query.trim().isNotEmpty) return tr('没有搜到的下载');
    if (_filterActive || _source.isNotEmpty) return tr('当前筛选下没有下载');
    return switch (_tab) {
      _Tab.all => tr('还没有下载任务'),
      _Tab.downloading => tr('没有正在下载的剧集'),
      _Tab.downloaded => tr('没有下载完成的剧集'),
      _Tab.kept => tr('还没有保留的视频'),
      _Tab.merges => tr('没有合并任务'),
    };
  }

  Widget _emptyView(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final hint = missingSourceHint(
      AppScope.of(context).repository.missingSourceDownloads(),
      tr('集下载'),
    );
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 14,
          children: [
            Icon(Icons.download_rounded, size: 72, color: colors.error),
            Text(
              _emptyTitle(),
              style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700),
            ),
            Text(
              hint ?? tr('在剧集详情选择下载，或调整筛选查看已保留的视频。'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 15, color: colors.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  String _statusSummary(_Collection item) {
    final parts = <String>[];
    final downloading = item.jobs
        .where((job) => job.state == 'downloading' || job.converting)
        .length;
    final queued = item.jobs.where((job) => job.state == 'queued').length;
    final paused = item.jobs.where((job) => job.state == 'paused').length;
    final failed = item.jobs.where((job) => job.state == 'failed').length;
    if (downloading > 0) parts.add(tr('下载中 {0} 集', [downloading]));
    if (queued > 0) parts.add(tr('等待 {0} 集', [queued]));
    if (paused > 0) parts.add(tr('已暂停 {0} 集', [paused]));
    if (failed > 0) parts.add(tr('失败 {0} 集', [failed]));
    if (item.downloaded.isNotEmpty) {
      parts.add(tr('已下载 {0} 集', [item.downloaded.length]));
    }
    if (item.kept.isNotEmpty) {
      parts.add(tr('已保留视频 {0} 集', [item.kept.length]));
    }
    if (item.completed.isNotEmpty) parts.add(formatBytes(item.bytes));
    return parts.join(' · ');
  }

  Widget _collectionList(BuildContext context, List<_Collection> items) {
    if (items.isEmpty) return _emptyView(context);
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(28, 14, 28, 28),
      itemCount: items.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, index) {
        final item = items[index];
        return Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, event) =>
              _rowVerticalKey(
                index,
                items.length,
                (i) => _rowNodes[items[i].drama.id],
                event,
              ) ??
              KeyEventResult.ignored,
          onFocusChange: (focused) {
            if (focused) _lastRow = (item.drama.id, index);
          },
          child: _collectionRow(context, item),
        );
      },
    );
  }

  Widget _collectionRow(BuildContext context, _Collection item) {
    final colors = Theme.of(context).colorScheme;
    final selected = _batch ? _selected.contains(item.drama.id) : null;
    final activeJobs = item.jobs.where((job) => job.active).toList();
    final progressJobs = item.active;
    final progress = progressJobs.isEmpty
        ? null
        : progressJobs.fold<double>(
                0,
                (sum, job) =>
                    sum +
                    (job.converting
                        ? (widget.converter.progressOf(job.id) ?? job.progress)
                        : job.progress),
              ) /
              progressJobs.length;
    final meta = [
      SourceSite.byId(item.drama.source).name,
      if (item.drama.category.isNotEmpty) item.drama.category,
      if (_ongoing(item.drama))
        tr('连载中')
      else if (_finished(item.drama))
        tr('已完结'),
    ].join(' · ');
    return Semantics(
      label: '${item.drama.title}，${_statusSummary(item)}',
      checked: selected,
      child: FocusRing(
        radius: 16,
        child: Material(
          // 已选标识用主题红边+淡红底（同页签选中口径），
          // 不用白色粗边：白边是焦点环专属，已选行白边与
          // 底栏真焦点同屏时分不清谁聚焦（305 基线三重
          // 白边）。勾选框+红边+淡底三重标识不靠焦点色。
          color: selected == true
              ? colors.error.withValues(alpha: .12)
              : colors.surfaceContainer,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: selected == true
                ? BorderSide(color: colors.error, width: 2)
                : BorderSide.none,
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            focusNode: _nodeIn(_rowNodes, item.drama.id),
            hoverColor: _pcTv ? colors.onSurface.withValues(alpha: .06) : null,
            onSecondaryTapDown: _pcTv
                ? (details) =>
                      unawaited(_showRowMenu(item, details.globalPosition))
                : null,
            onTap: _batch
                ? () => _toggleSelected(item)
                : () => unawaited(_openCollection(item)),
            onLongPress: _batch
                ? null
                : () => setState(() {
                    _batch = true;
                    _selected
                      ..clear()
                      ..add(item.drama.id);
                  }),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                spacing: 16,
                children: [
                  if (selected case final checked?)
                    ExcludeFocus(
                      child: Checkbox(
                        value: checked,
                        onChanged: (_) => _toggleSelected(item),
                      ),
                    ),
                  SizedBox(
                    width: 54,
                    height: 76,
                    child: DramaCover(
                      drama: item.drama,
                      radius: 8,
                      details: false,
                    ),
                  ),
                  Expanded(
                    child: ExcludeSemantics(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 6,
                        children: [
                          Text(
                            item.drama.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          Text(
                            meta,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                          if (progress != null)
                            LinearProgressIndicator(
                              value: progress.clamp(0, 1),
                              minHeight: 4,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          Text(
                            _statusSummary(item),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (!_batch && activeJobs.isNotEmpty)
                    FocusRing(
                      radius: 20,
                      child: IconButton.filledTonal(
                        focusNode: _nodeIn(_rowControlNodes, item.drama.id),
                        tooltip: tr('暂停'),
                        onPressed: _busy
                            ? () {}
                            : () => unawaited(
                                _controlJobs(
                                  'pause',
                                  activeJobs,
                                  done: tr('已暂停'),
                                ),
                              ),
                        icon: const Icon(Icons.pause_rounded),
                      ),
                    )
                  else if (!_batch && item.resumable.isNotEmpty)
                    FocusRing(
                      radius: 20,
                      child: IconButton.filledTonal(
                        focusNode: _nodeIn(_rowControlNodes, item.drama.id),
                        tooltip: item.jobs.any((job) => job.state == 'failed')
                            ? tr('重试')
                            : tr('继续'),
                        onPressed: _busy
                            ? () {}
                            : () => unawaited(
                                _controlJobs(
                                  'resume',
                                  item.resumable,
                                  done: tr('已继续'),
                                ),
                              ),
                        icon: Icon(
                          item.jobs.any((job) => job.state == 'failed') &&
                                  !item.jobs.any((job) => job.state == 'paused')
                              ? Icons.refresh_rounded
                              : Icons.play_arrow_rounded,
                        ),
                      ),
                    )
                  else if (!_batch)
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

  Widget _mergeList(BuildContext context) {
    final tasks = _visibleMerges;
    if (tasks.isEmpty) return _emptyView(context);
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(28, 14, 28, 28),
      itemCount: tasks.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (context, index) {
        final task = tasks[index];
        final colors = Theme.of(context).colorScheme;
        final running = task.state == MergeState.running;
        final state = switch (task.state) {
          MergeState.queued => tr('等待合并'),
          MergeState.running =>
            task.progress != null
                ? '${task.status} ${(task.progress! * 100).floor()}%'
                : task.status,
          MergeState.done => tr('已完成'),
          MergeState.failed => tr('失败'),
          MergeState.cancelled => tr('已取消'),
        };
        return Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, event) =>
              _rowVerticalKey(
                index,
                tasks.length,
                (i) => _mergeNodes['merge-${tasks[i].id}'],
                event,
              ) ??
              KeyEventResult.ignored,
          onFocusChange: (focused) {
            if (focused) _lastMerge = (task.id, index);
          },
          child: Material(
            color: colors.surfaceContainer,
            borderRadius: BorderRadius.circular(16),
            clipBehavior: Clip.antiAlias,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                spacing: 16,
                children: [
                  SizedBox(
                    width: 54,
                    height: 76,
                    child: DramaCover(
                      drama: task.drama,
                      radius: 8,
                      details: false,
                    ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 6,
                      children: [
                        Text(
                          task.fileName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        LinearProgressIndicator(
                          value: switch (task.state) {
                            MergeState.running => task.progress,
                            MergeState.done => 1,
                            _ => 0,
                          },
                          minHeight: 4,
                          borderRadius: BorderRadius.circular(2),
                          color: running ? null : colors.outline,
                        ),
                        Text(
                          [
                            state,
                            if (task.message.isNotEmpty) task.message,
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (!task.finished)
                    FocusRing(
                      radius: 20,
                      child: IconButton.filledTonal(
                        focusNode: _nodeIn(_mergeNodes, 'merge-${task.id}'),
                        tooltip: tr('取消合并'),
                        onPressed: () => widget.merges.cancel(task),
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// 底栏正聚焦钮变禁用/弹窗关后焦点悬空的落点守卫
  /// （305）：落最近可用底栏钮，五钮全禁用落首行，无行
  /// 落当前页签。焦点在底栏外真实节点（用户已移走）或
  /// 本页被弹层盖住时不抢；未选全禁用时下键由段表停在
  /// 任务行（禁用钮不在焦点链），不靠守卫。
  void _scheduleBarGuard(List<bool> enabled, List<_Collection> items) {
    if (_barGuardScheduled || _lastBarIndex == null) return;
    final primary = FocusManager.instance.primaryFocus;
    final at = primary == null ? -1 : _barNodes.indexOf(primary);
    final dangling = primary == null || primary is FocusScopeNode;
    if (!dangling && (at < 0 || enabled[at])) return;
    _barGuardScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _barGuardScheduled = false;
      if (!mounted || !_batch || pageRouteCovered(context)) return;
      final last = _lastBarIndex;
      if (last == null) return;
      final now = FocusManager.instance.primaryFocus;
      final nowAt = now == null ? -1 : _barNodes.indexOf(now);
      final nowDangling = now == null || now is FocusScopeNode;
      if (!nowDangling && (nowAt < 0 || enabled[nowAt])) return;
      _lastBarIndex = null;
      // 最近可用钮（同距优先右侧，暂停后继续在右手边）。
      int? target;
      for (var distance = 0; distance < _barNodes.length; distance++) {
        for (final index in [last + distance, last - distance]) {
          if (index >= 0 && index < enabled.length && enabled[index]) {
            target = index;
            break;
          }
        }
        if (target != null) break;
      }
      final node = target != null
          ? _barNodes[target]
          : items.isNotEmpty
          ? _nodeIn(_rowNodes, items.first.drama.id)
          : _tabFocus[_tab.index];
      if (focusNodeAttached(node) && node.canRequestFocus) {
        revealFocus(node);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Widget _batchBar(BuildContext context, List<_Collection> items) {
    final colors = Theme.of(context).colorScheme;
    final selected = _selectedItems(items);
    final hasCompleted = selected.any((item) => item.completed.isNotEmpty);
    final hasActive = selected.any((item) => item.pausable.isNotEmpty);
    final hasResumable = selected.any((item) => item.resumable.isNotEmpty);
    final toKeep = selected.any((item) => item.downloaded.isNotEmpty);
    final toRestore = !toKeep && selected.any((item) => item.kept.isNotEmpty);
    // 未选/不适用灰显且真禁用跳过焦点链（305 基线：灰色
    // 继续/重试仍可聚焦描边，与任务行/筛选残留同屏分不清
    // 真焦点）；标题已选计数+灰显说明原因，段表下键停在
    // 任务行、左右只走可用钮。busy 保焦拦动作不禁用正
    // 聚焦钮（可用钮 busy 期 onPressed 非空）。
    final actions = <(String, bool, VoidCallback)>[
      (tr('导出已选'), hasCompleted, () => unawaited(_batchExport(items))),
      (tr('暂停'), hasActive, () => unawaited(_batchPause(items))),
      (tr('继续 / 重试'), hasResumable, () => unawaited(_batchResume(items))),
      (
        toRestore ? tr('取消保留') : tr('保留视频'),
        toKeep || toRestore,
        () => unawaited(_batchKeep(items)),
      ),
      (tr('删除'), selected.isNotEmpty, () => unawaited(_batchDelete(items))),
    ];
    _scheduleBarGuard([for (final action in actions) action.$2], items);
    return Container(
      color: colors.surfaceContainerHigh,
      padding: const EdgeInsets.fromLTRB(28, 10, 28, 16),
      // 窄逻辑宽（侧栏占位后）五钮等比缩不溢出（302 风险）。
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          spacing: 28,
          children: [
            for (final (index, (label, enabled, action)) in actions.indexed)
              FocusRing(
                key: ValueKey('tv-downloads-bar-ring-$index'),
                radius: 12,
                child: TextButton(
                  focusNode: _barNodes[index],
                  onFocusChange: (focused) {
                    if (focused) _lastBarIndex = index;
                  },
                  onPressed: !enabled
                      ? null
                      : _busy
                      ? () {}
                      : action,
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                      color: enabled
                          ? colors.onSurface
                          : colors.onSurfaceVariant.withValues(alpha: .45),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 筛选弹窗：任务状态×剧集状态单选胶囊，取消不改、
/// 应用生效；首焦落当前任务状态选中项，方向键段表
/// （任务胶囊行→剧集胶囊行→取消/应用），返回=取消。
class _FilterDialog extends StatefulWidget {
  const _FilterDialog({required this.task, required this.release});
  final _TaskFilter task;
  final _ReleaseFilter release;

  @override
  State<_FilterDialog> createState() => _FilterDialogState();
}

class _FilterDialogState extends State<_FilterDialog> {
  late _TaskFilter _task = widget.task;
  late _ReleaseFilter _release = widget.release;
  final _taskNodes = [
    for (final value in _TaskFilter.values)
      FocusNode(debugLabel: 'tv-downloads-filter-task-${value.name}'),
  ];
  final _releaseNodes = [
    for (final value in _ReleaseFilter.values)
      FocusNode(debugLabel: 'tv-downloads-filter-release-${value.name}'),
  ];
  final _cancelFocus = FocusNode(debugLabel: 'tv-downloads-filter-cancel');
  final _applyFocus = FocusNode(debugLabel: 'tv-downloads-filter-apply');

  @override
  void dispose() {
    for (final node in [
      ..._taskNodes,
      ..._releaseNodes,
      _cancelFocus,
      _applyFocus,
    ]) {
      node.dispose();
    }
    super.dispose();
  }

  Widget _chip<T>({
    required String label,
    required bool selected,
    required FocusNode focusNode,
    required VoidCallback onTap,
    bool autofocus = false,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      child: FocusRing(
        radius: 12,
        scale: 1,
        child: Material(
          color: selected
              ? colors.surfaceContainerHighest
              : colors.surfaceContainer,
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            focusNode: focusNode,
            autofocus: autofocus,
            borderRadius: BorderRadius.circular(12),
            onTap: onTap,
            child: Container(
              height: 48,
              padding: const EdgeInsets.symmetric(horizontal: 18),
              alignment: Alignment.center,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6,
                children: [
                  if (selected) const Icon(Icons.check_rounded, size: 18),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected
                          ? colors.onSurface
                          : colors.onSurfaceVariant,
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

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final taskLabels = [
      tr('全部任务'),
      tr('未完成'),
      tr('进行中'),
      tr('已暂停'),
      tr('失败'),
      tr('已下载'),
      tr('已保留视频'),
    ];
    final releaseLabels = [tr('全部'), tr('连载中'), tr('已完结')];
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      // 任务胶囊确定两行（3+4，302 P2 此前 Wrap 两行但
      // 段表一行）；胶囊不等宽，上下按几何中心落最近列，
      // 不用节点表比例映射（会落偏一格）。
      onKeyEvent: (_, event) =>
          tvSectionPageKey(context, event, leftEdgeIgnored: true),
      child: Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(36, 30, 36, 28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 14,
              children: [
                Text(
                  tr('筛选下载合集'),
                  style: const TextStyle(
                    fontSize: 28,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                Text(
                  tr('任务状态'),
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                for (final row in [
                  _TaskFilter.values.sublist(0, 3),
                  _TaskFilter.values.sublist(3),
                ])
                  Row(
                    spacing: 10,
                    children: [
                      for (final value in row)
                        _chip(
                          label: taskLabels[value.index],
                          selected: value == _task,
                          focusNode: _taskNodes[value.index],
                          autofocus: value == widget.task,
                          onTap: () => setState(() => _task = value),
                        ),
                    ],
                  ),
                const SizedBox(height: 6),
                Text(
                  tr('剧集状态'),
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Row(
                  spacing: 10,
                  children: [
                    for (final value in _ReleaseFilter.values)
                      _chip(
                        label: releaseLabels[value.index],
                        selected: value == _release,
                        focusNode: _releaseNodes[value.index],
                        onTap: () => setState(() => _release = value),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  spacing: 18,
                  children: [
                    FocusRing(
                      radius: 20,
                      child: TextButton(
                        focusNode: _cancelFocus,
                        onPressed: () => Navigator.pop(context),
                        child: Text(
                          tr('取消'),
                          style: TextStyle(fontSize: 17, color: colors.error),
                        ),
                      ),
                    ),
                    FocusRing(
                      radius: 999,
                      child: FilledButton(
                        focusNode: _applyFocus,
                        style: FilledButton.styleFrom(
                          backgroundColor: colors.error,
                          foregroundColor: colors.onError,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 36,
                            vertical: 16,
                          ),
                        ),
                        onPressed: () =>
                            Navigator.pop(context, (_task, _release)),
                        child: Text(
                          tr('应用'),
                          style: const TextStyle(fontSize: 17),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 更多菜单（右上四项面板，照糖葫芦版式自写）：框架
/// PopupMenuItem 无焦点节点/首焦，遥控 OK 无效，故自写
/// 显式段表面板——首焦第一个可用项，上下逐项，返回关
/// 菜单还焦更多钮；不可用项灰显仍可聚焦，按下由调用方
/// 给真实原因反馈，不困焦不假装执行。
class _MoreMenu extends StatefulWidget {
  const _MoreMenu({
    required this.canPause,
    required this.canResume,
    required this.canClear,
  });
  final bool canPause;
  final bool canResume;
  final bool canClear;

  @override
  State<_MoreMenu> createState() => _MoreMenuState();
}

class _MoreMenuState extends State<_MoreMenu> {
  final _nodes = [
    for (var i = 0; i < 4; i++)
      FocusNode(debugLabel: 'tv-downloads-more-item-$i'),
  ];

  @override
  void dispose() {
    for (final node in _nodes) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final items = <(String, String, bool)>[
      ('pause-all', tr('全部暂停'), widget.canPause),
      ('resume-all', tr('全部继续'), widget.canResume),
      ('clear-completed', tr('清理已完成任务，保留视频'), widget.canClear),
      ('refresh', tr('刷新记录'), true),
    ];
    final firstEnabled = items.indexWhere((item) => item.$3);
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => tvNodeTablePageKey(context, event, [
        for (final node in _nodes) [node],
      ], leftEdgeIgnored: true),
      child: Dialog(
        alignment: Alignment.topRight,
        insetPadding: const EdgeInsets.fromLTRB(24, 72, 24, 24),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (index, (value, label, enabled)) in items.indexed)
                  FocusRing(
                    radius: 12,
                    scale: 1,
                    child: Material(
                      type: MaterialType.transparency,
                      child: InkWell(
                        focusNode: _nodes[index],
                        autofocus: index == firstEnabled,
                        onTap: () => Navigator.pop(context, value),
                        child: Container(
                          height: 64,
                          padding: const EdgeInsets.symmetric(horizontal: 26),
                          alignment: Alignment.centerLeft,
                          child: Text(
                            label,
                            style: TextStyle(
                              fontSize: 19,
                              color: enabled
                                  ? colors.onSurface
                                  : colors.onSurfaceVariant.withValues(
                                      alpha: .45,
                                    ),
                            ),
                          ),
                        ),
                      ),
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
