import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../app_update.dart';
import '../../local_store.dart';
import '../../playback_preferences.dart';
import '../../resource_settings_editor.dart';
import '../app_scope.dart';
import '../shell/app_shell.dart';
import '../theme/app_skin.dart';
import '../theme/motion.dart';
import '../users/users_view.dart';
import '../v3/v3_tokens.dart';
import '../widgets/bar_button.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';
import '../widgets/page_header.dart';
import '../widgets/tv_focus_sections.dart';
import 'appearance_settings.dart';
import 'settings_rows.dart';
import 'settings_sections.dart';

typedef _Subpage = ({String title, WidgetBuilder body});

/// 每组上次详情具体项描述符：详情可聚焦项序号 + 项标题。
/// 切组后旧详情节点被拆、focusedChild 失效，靠它在新详情
/// 里解析回同一项（标题对账、序号消歧/兜底无标题项）。
typedef _DetailResume = ({int index, String? label});

void openUsers(BuildContext context, LocalStore store) => openPage<void>(
  context,
  (context) => settingsSplit(context)
      ? SettingsPage(store: store, initialGroup: SettingsGroup.users)
      : Scaffold(
          appBar: GlassAppBar(title: SettingsGroup.users.label),
          body: ListView(
            padding: EdgeInsets.fromLTRB(
              16,
              6,
              16,
              24 + MediaQuery.paddingOf(context).bottom,
            ),
            children: [
              UsersView(
                store: store,
                open: (title, body) => _openFullPage(context, title, body),
              ),
            ],
          ),
        ),
  target: ('settings', SettingsGroup.users),
);

Future<void> openProxySettings(BuildContext context, LocalStore store) =>
    openPage<void>(context, (_) => _ProxySettingsPage(store: store));

class _ProxySettingsPage extends StatefulWidget {
  const _ProxySettingsPage({required this.store});
  final LocalStore store;

  @override
  State<_ProxySettingsPage> createState() => _ProxySettingsPageState();
}

class _ProxySettingsPageState extends State<_ProxySettingsPage> {
  ResourceSettingsEditor? _editor;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _editor ??= ResourceSettingsEditor(
      AppScope.of(context).repository,
      widget.store,
    )..load();
  }

  @override
  void dispose() {
    _editor?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Theme(
    data: glassOverlayTheme(context),
    child: Scaffold(
      appBar: GlassAppBar(title: SettingsGroup.proxy.label),
      body: ListView(
        padding: EdgeInsets.fromLTRB(
          16,
          6,
          16,
          24 + MediaQuery.paddingOf(context).bottom,
        ),
        children: [
          SettingsSection(
            group: SettingsGroup.proxy,
            store: widget.store,
            editor: _editor!,
            open: (title, body) => _openFullPage(context, title, body),
          ),
        ],
      ),
    ),
  );
}

void _openFullPage(BuildContext context, String title, WidgetBuilder body) =>
    openPage<void>(
      context,
      (context) => _GuardedFullPage(title: title, body: body),
      // 同为 Theme 包裹页，按标题区分目标，快速点不同子页不吞。
      target: ('settings-full', title),
    );

/// 未保存确认弹窗（分栏切组/关子页与手机子页返回共用同款）：
/// 初始落「取消」防误丢，方向键选钮、确认键（空格/回车/OK）
/// 激活、返回/ESC 取消，六键可操作。返回 true 才丢弃离开。
Future<bool> _showDiscardConfirm(BuildContext context, String title) async {
  final discard = await showDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(tr('有未保存的内容')),
      content: Text(tr('「{0}」里有还没保存的输入，离开会丢弃。', [title])),
      actions: [
        FocusRing(
          radius: 20,
          child: FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(tr('取消')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: TextButton(
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(tr('丢弃并离开')),
          ),
        ),
      ],
    ),
  );
  return discard == true;
}

/// 遍历元素树，剪掉隐藏子树（子页开着时的底层 section、
/// PaneSwitcher 旧内容），定位/快照不抓隐藏项。
void _walkVisibleElements(Element root, bool Function(Element) visit) {
  void walk(Element element) {
    final widget = element.widget;
    if ((widget is Offstage && widget.offstage) ||
        (widget is ExcludeFocus && widget.excluding)) {
      return;
    }
    if (!visit(element)) return;
    element.visitChildElements(walk);
  }

  walk(root);
}

List<EditableTextState> _editableStatesUnder(Element root) {
  final states = <EditableTextState>[];
  _walkVisibleElements(root, (element) {
    if (element.widget is EditableText && element is StatefulElement) {
      final state = element.state;
      if (state is EditableTextState) states.add(state);
    }
    return true;
  });
  return states;
}

/// 手机子页守卫页：界面与原整页零改动（同 Theme/Scaffold/
/// GlassAppBar/body），只多挂自有注册表 scope + PopScope +
/// 打开时文本快照。返回（返回键/手势/顶栏返回钮）时有未
/// 保存先弹同款确认（初始落取消），干净直接退；子页保存后
/// 程序化 maybePop 时判据已干净（显式判据按已保存值比对，
/// 如 WebDAV/用户编辑），不误拦。无显式判据的子页比对
/// 快照，晚出现的非空字段也算未保存（宁可多问，不静默丢）。
class _GuardedFullPage extends StatefulWidget {
  const _GuardedFullPage({required this.title, required this.body});
  final String title;
  final WidgetBuilder body;

  @override
  State<_GuardedFullPage> createState() => _GuardedFullPageState();
}

class _GuardedFullPageState extends State<_GuardedFullPage> {
  final _registry = SettingsDetailRegistry();
  Map<EditableTextState, String>? _snapshot;
  var _allowPop = false;
  var _confirmShowing = false;

  @override
  void initState() {
    super.initState();
    // 首帧后拍文本快照作未保存兜底判据（显式判据子页不走
    // 快照，见 _dirty）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _snapshot = {
        for (final state in _editableStatesUnder(context as Element))
          state: state.textEditingValue.text,
      };
    });
  }

  bool get _dirty {
    if (_registry.hasDirtyChecker) return _registry.hasUnsavedText;
    final snapshot = _snapshot;
    if (snapshot == null) return false;
    for (final state in _editableStatesUnder(context as Element)) {
      final before = snapshot[state];
      final now = state.textEditingValue.text;
      if (before == null ? now.isNotEmpty : before != now) return true;
    }
    return false;
  }

  void _pop() {
    // 先放行再 pop：丢弃确认/干净直退/保存后程序化 pop 都
    // 不被自己的 PopScope 二次拦截。
    if (mounted) setState(() => _allowPop = true);
    Navigator.of(context).pop();
  }

  Future<void> _requestPop() async {
    if (_allowPop || !_dirty) {
      _pop();
      return;
    }
    if (_confirmShowing) return;
    _confirmShowing = true;
    try {
      if (await _showDiscardConfirm(context, widget.title) && mounted) {
        _pop();
      }
    } finally {
      _confirmShowing = false;
    }
  }

  @override
  Widget build(BuildContext context) => Theme(
    data: glassOverlayTheme(context),
    child: PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_requestPop());
      },
      child: SettingsDetailScope(
        registry: _registry,
        child: Scaffold(
          appBar: GlassAppBar(title: widget.title),
          // Builder 让 body 的 context 落在 Theme+注册表 scope
          // 之内，与原整页 body(context) 的继承环境一致。
          body: Builder(builder: widget.body),
        ),
      ),
    ),
  );
}

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.store, this.initialGroup});
  final LocalStore store;

  /// 深链直达的分组；为空时手机先显示分组列表、宽屏默认外观分组。
  final SettingsGroup? initialGroup;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  ResourceSettingsEditor? _editor;
  final _groupsScope = FocusScopeNode(
    debugLabel: 'settings-groups',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final _detailScope = FocusScopeNode(
    debugLabel: 'settings-detail',
    traversalEdgeBehavior: TraversalEdgeBehavior.parentScope,
  );
  final _groupFocus = [for (final _ in SettingsGroup.values) FocusNode()];
  final _searchFocus = FocusNode(debugLabel: 'settings-search');
  final _clearFocus = FocusNode(debugLabel: 'settings-search-clear');

  /// 高级折叠展开行焦点（309）：进左栏上下链，常用组之后、
  /// 高级组之前；OK/右键/点按展开或收起高级组。
  final _advancedToggleFocus = FocusNode(
    debugLabel: 'settings-advanced-toggle',
  );

  /// 高级组是否展开：默认折叠；深链直达高级组时初始展开，
  /// 搜索选中/切到高级组自动展开（见 _commitGroup），
  /// 不让折叠变成死路。
  late var _advancedExpanded = widget.initialGroup?.advancedTier ?? false;

  /// 搜索结果行焦点节点（按结果序号复用，页销毁时统一释放；
  /// 结果变少时多余节点只是不在树上，不逐个 dispose 免得
  /// 拆掉正挂着的节点）。SettingsTile 不收 focusNode，遥控
  /// 形态结果行自建 ListTile 挂这些节点，链路才确定。
  final _resultFocus = <FocusNode>[];
  final _groupScroll = ScrollController();
  final _resultScroll = ScrollController();
  late var _group = widget.initialGroup ?? SettingsGroup.playback;

  /// 手机深链直达的分组；返回先回分组列表，再返回才离开设置。
  late SettingsGroup? _phoneGroup = widget.initialGroup;
  _Subpage? _subpage;
  FocusNode? _opener;
  var _detailFocused = false;

  /// 每组上次离开详情时的具体项：跨组切走再切回、右键进
  /// 详情落回该项，不再只落语义首项。切组前在 _commitGroup
  /// 保存（子页开着存入口 opener），解析见 _resolveDetailResume。
  final _detailResume = <SettingsGroup, _DetailResume>{};

  /// 详情注册表：锚点（搜索定位/首落点）与子页未保存判据。
  final _registry = SettingsDetailRegistry();

  /// 分组高亮跟焦点走、详情落定再切：连按上下路过分组时
  /// 只动高亮（ValueNotifier 只重建分组列），停稳 140ms 才
  /// 真切组重建详情，不逐格重建/丢焦点；右键/OK/点按立即
  /// 落定，不吞键。140ms 小于真机连按间隔感知、又能吞掉
  /// 路过分组的重建。
  late final _highlight = ValueNotifier<SettingsGroup>(_group);
  SettingsGroup? _pendingGroup;
  Timer? _groupTimer;
  Timer? _locateTimer;

  /// 未保存拦截弹窗在途：防连按/连点重复弹。弹窗关闭后
  /// 路由还焦到触发分组会再触发 onFocus，靠它+下方抑制
  /// 分组防取消后立刻重弹（死循环）。
  var _guardShowing = false;
  SettingsGroup? _suppressGuardGroup;

  /// 子页打开时的文本快照（无显式判据的子页兜底，如用户
  /// 编辑/本地播放）：切组/关子页前比对，变了先确认。
  Map<EditableTextState, String>? _subpageSnapshot;

  /// 详情焦点曾丢失到 scope（控件被拆/禁用等）：返回键先回
  /// 分组不直接退出设置，与详情持焦时同口径。
  var _detailLost = false;

  /// 已放行退页（BACK 直退/PC 返回钮）：PopScope 据此放行，
  /// 连按 BACK 不双退把下层页也退掉。
  var _leavingSettings = false;
  Timer? _detailRetry;
  final _search = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    // 深链直达高级组：折叠层已初始展开，但该组行可能在
    // 左栏屏外未构建、autofocus 落空；首帧滚到该行落焦。
    if (widget.initialGroup?.advancedTier ?? false) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_keyNav || !settingsSplit(context)) return;
        _focusLeftNode(_groupFocus[_group.index], _groupChainNodes);
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _editor ??= ResourceSettingsEditor(
      AppScope.of(context).repository,
      widget.store,
    )..load();
  }

  @override
  void dispose() {
    _detailRetry?.cancel();
    _groupTimer?.cancel();
    _locateTimer?.cancel();
    _highlight.dispose();
    _editor?.dispose();
    _search.dispose();
    _groupsScope.dispose();
    _detailScope.dispose();
    for (final node in _groupFocus) {
      node.dispose();
    }
    _searchFocus.dispose();
    _clearFocus.dispose();
    _advancedToggleFocus.dispose();
    for (final node in _resultFocus) {
      node.dispose();
    }
    _groupScroll.dispose();
    _resultScroll.dispose();
    super.dispose();
  }

  /// TV 与平板遥控形态同一套焦点规则；PC 窗口/手机不动。
  bool get _remote =>
      AppScope.of(context).television ||
      AppScope.formFactorOf(context) == FormFactor.pad;

  /// PC A 方案全套照 TV：版式两栏同 TV、方向键走同一段表，
  /// 但输入双模——鼠标单击/滚轮、真键盘打字搜索照旧，
  /// 遥控专属（左边缘退页、BACK 一次直退、字母键盘）不进 PC。
  bool get _pcTv => AppScope.pcTvLayoutOf(context);

  /// 方向键段表/落焦定位启用：遥控形态 + PC 照 TV 版式。
  bool get _keyNav => _remote || _pcTv;

  /// postFrame 落焦必须强制调度一帧：同分组选搜索结果等
  /// 无 setState 的路径画面静止，回调会一直等不到帧，
  /// 焦点停在结果行右键像没反应（287 设置审计实证）。
  void _postFrame(VoidCallback callback) {
    WidgetsBinding.instance.addPostFrameCallback((_) => callback());
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  String _summary(SettingsGroup group) {
    final store = widget.store;
    final scope = AppScope.of(context);
    return switch (group) {
      SettingsGroup.appearance =>
        displayModes[platformDisplayMode(store.displayMode)] ?? '',
      SettingsGroup.playback => tr('听歌、听剧、倍速、清晰度与解码'),
      SettingsGroup.danmaku => tr('字号、颜色、显示区域与屏蔽词'),
      SettingsGroup.bindings =>
        Platform.isWindows
            ? tr('老板键、窗口最大化、小窗贴边与播放器键位')
            : Platform.isMacOS
            ? tr('老板键、窗口最大化与播放器键位')
            : tr('播放器键位与鼠标控制'),
      SettingsGroup.download =>
        Platform.isAndroid ? tr('默认画质、同时下载数量、自动导出') : tr('默认画质、VIP 集、同时下载数量'),
      SettingsGroup.storage => tr('下载目录、清理缓存、删除全部数据'),
      SettingsGroup.modules => tr('安装、启用/停用、删除站源模块'),
      SettingsGroup.backup => tr('备份恢复、WebDAV 同步、换机迁移与扫码推送'),
      SettingsGroup.proxy => tr('连接方式、代理地址'),
      SettingsGroup.users => tr('当前：{0}', [store.profile.name]),
      SettingsGroup.advanced => tr('观看统计、重置播放设置、重置全部设置'),
      SettingsGroup.about =>
        scope.version.isEmpty
            ? tr('版本未知')
            : tr('版本 {0}', [formatDisplayVersion(scope.version)]),
    };
  }

  /// 当前形态可见的常用组（折叠层外，顺序即枚举序）。
  List<SettingsGroup> get _commonGroups => [
    for (final group in SettingsGroup.values)
      if (!group.advancedTier &&
          group.visibleFor(television: AppScope.of(context).television))
        group,
  ];

  /// 当前形态可见的高级组（折叠层内；展开后才进分组列）。
  List<SettingsGroup> get _advancedGroups => [
    for (final group in SettingsGroup.values)
      if (group.advancedTier &&
          group.visibleFor(television: AppScope.of(context).television))
        group,
  ];

  /// 左栏链节点序：常用组 -> 高级展开行 ->（展开时）高级组。
  List<FocusNode> get _groupChainNodes => [
    for (final group in _commonGroups) _groupFocus[group.index],
    _advancedToggleFocus,
    if (_advancedExpanded)
      for (final group in _advancedGroups) _groupFocus[group.index],
  ];

  /// 回左栏当前分组的落点：当前组在高级折叠层且已收起时
  /// 分组行不在树上，落展开行，不悬空、不吞键。
  FocusNode get _currentGroupNode =>
      focusNodeAttached(_groupFocus[_group.index])
      ? _groupFocus[_group.index]
      : _advancedToggleFocus;

  /// 展开/收起高级组（展开行 OK/右键/点按共用）。收起时
  /// 取消待切的高级组、高亮回当前组；左栏焦点正停在被
  /// 收起的高级组上则回展开行，详情焦点不动。
  void _toggleAdvanced() {
    final expanding = !_advancedExpanded;
    if (!expanding) {
      if (_pendingGroup?.advancedTier ?? false) _cancelPendingGroup();
      if (_highlight.value.advancedTier) _highlight.value = _group;
    }
    setState(() => _advancedExpanded = expanding);
    if (!expanding) {
      final primary = FocusManager.instance.primaryFocus;
      final at = _groupFocus.indexOf(primary ?? _advancedToggleFocus);
      if (at >= 0 && SettingsGroup.values[at].advancedTier) {
        _postFrame(() => focusSync(_advancedToggleFocus));
      }
    }
  }

  /// 焦点落展开行：不切组。取消路过分组的待切防抖、高亮
  /// 回当前组，停在展开行时详情不偷偷换组。
  void _onAdvancedToggleFocus() {
    _cancelPendingGroup();
    _highlight.value = _group;
  }

  List<SettingsSearchEntry> get _searchResults {
    // 多词查询按词 AND 匹配（「倍速 重置」不应无结果）；
    // 当前形态不可见的分组（如手机上的控制）不出现在结果里，
    // 否则点进去是与分组列表不一致的隐藏页。
    final terms = _query
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((term) => term.isNotEmpty)
        .toList();
    if (terms.isEmpty) return const [];
    final television = AppScope.of(context).television;
    return [
      for (final entry in settingsSearchIndex)
        if (entry.group.visibleFor(television: television) &&
            settingsSearchEntryVisible(
              entry,
              television: television,
              pcTvLayout: AppScope.pcTvLayoutOf(context),
              androidExoEngine:
                  widget.store.playbackPreferences.androidEngine ==
                  AndroidPlayerEngine.exoplayer,
              proxyMode: _editor?.settings?.proxyMode,
              canDownload: widget.store.canDownload,
              profileProtected: widget.store.profile.protected,
            ) &&
            terms.every(
              (term) =>
                  entry.title.toLowerCase().contains(term) ||
                  entry.keywords.toLowerCase().contains(term) ||
                  entry.group.label.toLowerCase().contains(term),
            ))
          entry,
    ];
  }

  Widget _searchField() => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: FormTextField(
      focusNode: _searchFocus,
      controller: _search,
      onChanged: (value) => setState(() {
        _query = value;
      }),
      decoration: InputDecoration(
        hintText: tr('搜索设置，如：倍速、详情页、重置'),
        prefixIcon: const Icon(Icons.search_rounded),
        suffixIcon: _query.isEmpty
            ? null
            : Focus(
                canRequestFocus: false,
                skipTraversal: true,
                child: FocusRing(
                  radius: 999,
                  scale: 1,
                  child: IconButton(
                    focusNode: _clearFocus,
                    icon: const Icon(Icons.clear_rounded),
                    tooltip: tr('清除'),
                    onPressed: _clearSearch,
                  ),
                ),
              ),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide(
            color: Theme.of(context).colorScheme.onSurface,
            width: 2,
          ),
        ),
      ),
    ),
  );

  FocusNode _resultNodeAt(int index) {
    while (_resultFocus.length <= index) {
      _resultFocus.add(
        FocusNode(debugLabel: 'settings-result-${_resultFocus.length}'),
      );
    }
    return _resultFocus[index];
  }

  void _clearSearch() {
    final wasClearFocused = FocusManager.instance.primaryFocus == _clearFocus;
    setState(() {
      _search.clear();
      _query = '';
    });
    // 焦点原在清除钮上（遥控 OK）时拆掉后回搜索框不停在
    // scope；触摸清除不抢焦点（平板不弹键盘，手机/PC 同）。
    if (wasClearFocused) {
      _postFrame(() => focusSync(_searchFocus));
    }
  }

  /// 搜索选结果：切到所在分组后落焦/滚动到具体设置项，
  /// 不再只进分组让用户自己找。子页开着且有未保存先拦截
  /// （取消回结果行）；手机走 _openGroup 原样、PC 只切组，
  /// 定位只在遥控形态（手机/PC 不动）。
  Future<void> _pickSearchResult(SettingsSearchEntry entry) async {
    final restore = FocusManager.instance.primaryFocus;
    if (!await _selectImmediate(
      entry.group,
      closeSubpage: true,
      restoreFocus: restore,
    )) {
      return;
    }
    if (_keyNav && mounted) _locateEntry(entry, restore);
  }

  /// 遥控形态搜索结果行：与 SettingsTile 同尺寸同配色，但挂
  /// 自有焦点节点进左栏上下链（SettingsTile 内部节点拿不到，
  /// 结果行此前遥控根本选不了）。
  Widget _remoteResultTile(
    SettingsSearchEntry entry,
    int index,
    void Function(SettingsSearchEntry) onPick,
  ) {
    final dark = glassDarkOf(context);
    final skin = appSkinOf(context);
    final tertiary = dark ? V3.textTertiary : skin.tertiaryText;
    return Theme(
      data: Theme.of(context).copyWith(focusColor: Colors.transparent),
      child: FocusRing(
        radius: 20,
        scale: 1,
        child: ListTile(
          focusNode: _resultNodeAt(index),
          minTileHeight: 68,
          contentPadding: const EdgeInsets.fromLTRB(16, 4, 12, 4),
          horizontalTitleGap: 14,
          leading: SettingsIconBadge(
            icon: entry.group.icon,
            color: entry.group.color,
          ),
          title: Text(
            entry.title,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w500,
              color: dark ? V3.textPrimary : skin.primaryText,
            ),
          ),
          subtitle: Text(
            entry.group.label,
            style: TextStyle(fontSize: 13, color: tertiary),
          ),
          trailing: Icon(
            Icons.chevron_right_rounded,
            size: 18,
            color: tertiary,
          ),
          onTap: () => onPick(entry),
        ),
      ),
    );
  }

  Widget _searchResultsCard({
    required void Function(SettingsSearchEntry) onPick,
    bool remote = false,
  }) {
    final results = _searchResults;
    if (_query.trim().isEmpty) return const SizedBox.shrink();
    final card = SettingsCard(
      children: results.isEmpty
          ? [
              SettingsTile(
                title: tr('没有找到相关设置'),
                subtitle: tr('换个词试试，或到「高级」里重置'),
              ),
            ]
          : remote
          ? [
              for (final (index, entry) in results.indexed)
                _remoteResultTile(entry, index, onPick),
            ]
          : [
              for (final entry in results)
                SettingsTile(
                  icon: entry.group.icon,
                  iconColor: entry.group.color,
                  title: entry.title,
                  subtitle: entry.group.label,
                  onTap: () => onPick(entry),
                ),
            ],
    );
    if (!remote) {
      return Padding(padding: const EdgeInsets.only(bottom: 12), child: card);
    }
    // 遥控形态结果区限高可滚动：此前卡片在左栏非滚动区，
    // 结果多时溢出屏外够不到、还挤掉分组列。限高后逐格下键
    // 靠 focusSync 的 ensureVisible 把行滚入；分组列仍占
    // Expanded 剩余高度可滚。手机/PC 走上面原样不变。
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: (MediaQuery.sizeOf(context).height * 0.42)
                .clamp(180.0, 460.0)
                .toDouble(),
          ),
          child: ScrollConfiguration(
            behavior: ScrollConfiguration.of(
              context,
            ).copyWith(scrollbars: false),
            child: ListView(
              controller: _resultScroll,
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              children: [card],
            ),
          ),
        ),
      ),
    );
  }

  Widget _section(SettingsGroup group) => SettingsSection(
    group: group,
    store: widget.store,
    editor: _editor!,
    open: _open,
  );

  void _open(String title, WidgetBuilder body) {
    if (!settingsSplit(context)) {
      _openFullPage(context, title, body);
      return;
    }
    _opener = FocusManager.instance.primaryFocus;
    setState(() => _subpage = (title: title, body: body));
    _postFrame(() {
      // 子页首帧后拍文本快照作未保存兜底判据（显式判据
      // 子页不走快照，见 _subpageDirty）。
      _subpageSnapshot = {
        for (final state in _editableStates())
          state: state.textEditingValue.text,
      };
      _focusDetail();
    });
  }

  void _closeSubpage() {
    final opener = _opener;
    _opener = null;
    _suppressGuardGroup = null;
    _subpageSnapshot = null;
    setState(() => _subpage = null);
    if (!_keyNav) return;
    _postFrame(() {
      // detach 不清 context，只看 context 会落空（282 审计 P2）；
      // 入口已不在树上就回当前分组，不停在 scope。
      if (focusNodeAttached(opener)) {
        revealFocus(opener!);
      } else {
        focusSync(_currentGroupNode);
      }
    });
  }

  /// 关子页（返回键/子页返回钮）：有未保存文本先确认，
  /// 取消停在子页原落点，不静默丢。
  Future<void> _requestCloseSubpage() async {
    if (await _confirmDiscardSubpage() && mounted && _subpage != null) {
      _closeSubpage();
    }
  }

  /// 离开设置（遥控 BACK 一次直退/PC 返回钮）：子页有未
  /// 保存先确认，确认丢弃或干净才退整页，不先挪焦点回
  /// 分组/搜索框让用户多按一次（豆包二轮 P1）。
  Future<void> _requestLeaveSettings() async {
    if (_leavingSettings) return;
    if (await _confirmDiscardSubpage() && mounted) {
      setState(() => _leavingSettings = true);
      Navigator.pop(context);
    }
  }

  // ---- 切组：连按防抖 + 未保存拦截 ----

  void _cancelPendingGroup() {
    _groupTimer?.cancel();
    _groupTimer = null;
    _pendingGroup = null;
  }

  /// 真切组：重建详情、关子页（调用方已过未保存拦截）。
  void _commitGroup(SettingsGroup group) {
    // 切组前先存当前组上次具体项：详情即将重建、旧节点被
    // 拆，切回本组靠描述符解析，不靠已失效的 focusedChild。
    _saveDetailResume();
    _cancelPendingGroup();
    _suppressGuardGroup = null;
    _highlight.value = group;
    // 切到高级组（搜索直达/点按/方向键落定）自动展开折叠
    // 层，当前组行始终在左栏可见、可回落。
    if (group == _group && _subpage == null) {
      if (group.advancedTier && !_advancedExpanded) {
        setState(() => _advancedExpanded = true);
      }
      return;
    }
    setState(() {
      _group = group;
      if (group.advancedTier) _advancedExpanded = true;
      _subpage = null;
      _opener = null;
      _subpageSnapshot = null;
    });
  }

  /// 分组获焦（遥控上下连按）：高亮立即跟焦，详情停稳
  /// 140ms 再切，路过分组不逐格重建详情/丢焦点；子页有
  /// 未保存文本时不排队、直接拦截确认（取消回当前分组）。
  void _onGroupFocus(SettingsGroup group) {
    _highlight.value = group;
    if (_guardShowing) return;
    if (group == _group) {
      _cancelPendingGroup();
      return;
    }
    if (_subpage != null && _subpageDirty()) {
      _cancelPendingGroup();
      // 取消后路由还焦到本组不再重弹；用户再按方向离开
      // 本组即解除抑制，右键/OK 仍会拦截（见按键链）。
      if (group == _suppressGuardGroup) return;
      _suppressGuardGroup = group;
      unawaited(_guardedSwitch(group));
      return;
    }
    _pendingGroup = group;
    _groupTimer?.cancel();
    _groupTimer = Timer(const Duration(milliseconds: 140), () {
      if (!mounted) return;
      _pendingGroup = null;
      _commitGroup(group);
    });
  }

  Future<void> _guardedSwitch(SettingsGroup group) async {
    _suppressGuardGroup = group;
    if (await _confirmDiscardSubpage(restoreFocus: _currentGroupNode)) {
      if (mounted) _commitGroup(group);
    } else if (mounted) {
      _highlight.value = _group;
    }
  }

  /// 点按分组：PC 鼠标立即切；遥控形态（TV OK 激活与
  /// 平板触摸都走 onTap）与获焦同走防抖落定——OK 时按键链
  /// 已立即落定并进详情，onTap 再来只会同组取消待切，不会
  /// 抢在按键链前切组让详情落点落空。子页未保存同样拦截，
  /// 同组点按保持子页（原行为）。
  void _onGroupTap(SettingsGroup group) {
    if (_remote) {
      _onGroupFocus(group);
      return;
    }
    unawaited(_selectImmediate(group, restoreFocus: _currentGroupNode));
  }

  /// 立即切组（点按/搜索选结果）：过未保存拦截才切；
  /// closeSubpage 时同组也关子页（搜索定位到分组内具体项）。
  Future<bool> _selectImmediate(
    SettingsGroup group, {
    bool closeSubpage = false,
    FocusNode? restoreFocus,
  }) async {
    _cancelPendingGroup();
    if (group == _group && !closeSubpage) {
      _highlight.value = group;
      return true;
    }
    if (_subpage != null &&
        !await _confirmDiscardSubpage(restoreFocus: restoreFocus)) {
      _suppressGuardGroup = group;
      if (mounted) _highlight.value = _group;
      return false;
    }
    if (!mounted) return false;
    _commitGroup(group);
    return true;
  }

  /// 子页有没有未保存文本：显式判据（WebDAV/换机迁移，
  /// 按已保存值比对）优先；无判据子页（用户编辑/本地
  /// 播放等）比对打开时快照，晚出现的非空字段也算未保存
  /// （宁可多问一次，不静默丢）。
  bool _subpageDirty() {
    if (_subpage == null) return false;
    if (_registry.hasDirtyChecker) return _registry.hasUnsavedText;
    final snapshot = _subpageSnapshot;
    if (snapshot == null) return false;
    for (final state in _editableStates()) {
      final before = snapshot[state];
      final now = state.textEditingValue.text;
      if (before == null ? now.isNotEmpty : before != now) return true;
    }
    return false;
  }

  /// 未保存拦截确认：无未保存直接放行；有则弹窗，取消
  /// （含返回/ESC）停原地并还焦，丢弃才放行。六键可操作：
  /// 方向键选钮、确认键（空格/回车/OK）激活、返回取消，
  /// 初始落「取消」防误丢。restoreFocus 为取消时还焦处，
  /// 不传则回弹窗前落点、再不行回当前分组。
  Future<bool> _confirmDiscardSubpage({FocusNode? restoreFocus}) async {
    final subpage = _subpage;
    if (subpage == null || !_subpageDirty()) return true;
    if (_guardShowing) return false;
    _guardShowing = true;
    final previous = FocusManager.instance.primaryFocus;
    try {
      if (await _showDiscardConfirm(context, subpage.title)) return true;
      if (mounted && _keyNav) {
        // 下一帧再还焦：路由关闭的自动还焦（回触发分组）
        // 先发生并被 _guardShowing/_suppressGuardGroup 吞掉，
        // 再落到指定还焦处，不被自动还焦顶掉或重弹。
        final restore = restoreFocus ?? previous;
        _postFrame(() {
          if (!mounted) return;
          if (focusNodeAttached(restore)) {
            revealFocus(restore!);
          } else {
            focusSync(_currentGroupNode);
          }
        });
      }
      return false;
    } finally {
      // 下一帧才解除：弹窗关闭还焦触发的 onFocus 在本帧
      // 内不重复拦截（见 _onGroupFocus）。
      _postFrame(() => _guardShowing = false);
    }
  }

  // ---- 详情首落点与具体项定位 ----

  /// 详情可聚焦项（结构序）：不按 canRequestFocus 过滤——
  /// 子页开着时底层 opener 被 ExcludeFocus 连带 canRequest
  /// 为假，保存描述符仍要数得到它；解析时再单独验可聚焦。
  /// [hidden] 为真取隐藏层（子页开着时的底层 section）。
  List<FocusNode> _detailFocusables({bool hidden = false}) => [
    for (final node in _detailScope.descendants)
      if (node is! FocusScopeNode &&
          !node.skipTraversal &&
          focusNodeAttached(node) &&
          _isHiddenFocus(node) == hidden)
        node,
  ];

  /// 焦点项标题：子树首个非空 Text（行标题/chip 标签），
  /// 无 Text 时退 Tooltip/Semantics 标签（编辑图标钮等）；
  /// 滑杆等无标题项返回 null，靠序号解析。
  String? _focusItemLabel(FocusNode node) {
    final context = node.context;
    if (context == null) return null;
    String? label;
    String? fallback;
    void walk(Element element) {
      if (label != null) return;
      final widget = element.widget;
      if (widget is Text) {
        final text = (widget.data ?? widget.textSpan?.toPlainText() ?? '')
            .trim();
        if (text.isNotEmpty) {
          label = text;
          return;
        }
      } else if (widget is Tooltip && (widget.message?.isNotEmpty ?? false)) {
        fallback ??= widget.message;
      } else if (widget is Semantics &&
          (widget.properties.label?.isNotEmpty ?? false)) {
        fallback ??= widget.properties.label;
      }
      element.visitChildElements(walk);
    }

    walk(context as Element);
    return label ?? fallback;
  }

  /// 切组前保存当前组上次具体项：子页开着存入口 opener
  /// （切回本组子页已关，落回入口而不是子页里的项），否则
  /// 存详情恢复位 focusedChild。节点不在详情结构序里（如
  /// opener 是分组列/搜索结果、恢复位已拆）就不覆盖旧
  /// 描述符——路过一组没进详情，切回仍保留更早的具体项。
  void _saveDetailResume() {
    final node = _subpage != null ? _opener : _detailScope.focusedChild;
    if (node == null || !focusNodeAttached(node)) return;
    final candidates = _detailFocusables(hidden: _subpage != null);
    final index = candidates.indexOf(node);
    if (index < 0) return;
    _detailResume[_group] = (index: index, label: _focusItemLabel(node));
  }

  /// 按描述符解析当前组上次具体项：有标题先按标题对账
  /// （同名多项取序号最近者消歧），标题找不到说明该项已
  /// 消失/未构建，交语义首项不乱落序号位；无标题项
  /// （滑杆等）按序号落，序号位已不可聚焦同样交语义首项。
  /// 子页开着不解析（落点应在子页，不回底层入口）。
  FocusNode? _resolveDetailResume() {
    if (_subpage != null) return null;
    final resume = _detailResume[_group];
    if (resume == null) return null;
    final candidates = _detailFocusables();
    if (resume.label case final label?) {
      FocusNode? best;
      var bestDistance = 1 << 30;
      for (final (index, node) in candidates.indexed) {
        if (!node.canRequestFocus || _focusItemLabel(node) != label) {
          continue;
        }
        final distance = (index - resume.index).abs();
        if (distance < bestDistance) {
          bestDistance = distance;
          best = node;
        }
      }
      return best;
    }
    if (resume.index < 0 || resume.index >= candidates.length) return null;
    final node = candidates[resume.index];
    return node.canRequestFocus ? node : null;
  }

  /// 进详情落点语义统一：活恢复位（详情内上次落点仍在树
  /// 上）优先，其次跨组描述符解析回上次具体项，再当前值/
  /// 语义首项（见 _preferredDetailFocus），最后遍历首项。
  /// 不再无意义落首 chip/首图标钮。
  FocusNode? _enterDetailTarget() {
    final last = _detailScope.focusedChild;
    // 切分组后 focusedChild 还指着上一组已拆掉的节点：
    // 只看 canRequestFocus 会 reveal 落空、焦点停分组列
    // 进不去详情（282 审计 P1），必须验真在树上；子页开着
    // 时底层 section 被 ExcludeFocus，隐藏节点也不算恢复位。
    if (last != null &&
        last.canRequestFocus &&
        focusNodeAttached(last) &&
        !_isHiddenFocus(last)) {
      return last;
    }
    return _resolveDetailResume() ??
        _preferredDetailFocus() ??
        _firstDetailFocus();
  }

  FocusNode? _firstDetailFocus() {
    final first = FocusTraversalGroup.of(
      context,
    ).findFirstFocus(_detailScope, ignoreCurrentFocus: true);
    return first == _detailScope || !focusNodeAttached(first) ? null : first;
  }

  /// 当前值/语义首项，逐类核对：
  /// - 播放：当前倍速 chip（不是首 chip 0.5×）；
  /// - 存储：更改并迁移目录（不是复制路径图标钮），无权限/
  ///   未加载时清理缓存；
  /// - 关于：检查更新（不是连点 7 次变身的版本行）；
  /// - 用户：当前用户行（不是第一个用户）；
  /// - mihomo 子页：开启/停止代理开关（不是刷新图标钮）。
  /// 其余分组/子页遍历首项本身即当前值或首个有意义动作
  /// （外观语言、弹幕显示开关、下载默认画质、数据中心
  /// 导出备份、代理连接方式、控制老板键、高级观看统计
  /// （308 并入）、WebDAV 地址框、换机发送、诊断导出、本地
  /// 播放、用户编辑用户名），不另设偏好。
  FocusNode? _preferredDetailFocus() {
    if (_subpage != null) {
      for (final title in [tr('开启代理'), tr('停止代理'), tr('一键开启代理')]) {
        if (_findItemFocus(title) case final node?) return node;
      }
      return null;
    }
    return switch (_group) {
      SettingsGroup.playback => _anchorFocus('playback-speed'),
      SettingsGroup.storage =>
        _findItemFocus(tr('更改并迁移目录')) ?? _findItemFocus(tr('清理缓存')),
      SettingsGroup.modules => _findItemFocus(tr('打开模块管理')),
      SettingsGroup.about => _findItemFocus(tr('检查更新')),
      SettingsGroup.users => _findItemFocus(widget.store.profile.name),
      _ => null,
    };
  }

  void _focusDetail() {
    if (!mounted || !_keyNav) return;
    _detailRetry?.cancel();
    FocusNode? target() => _subpage != null
        ? _preferredDetailFocus() ?? _firstDetailFocus()
        : _enterDetailTarget();
    if (target() case final node?) {
      revealFocus(node, fallback: () => focusSync(_currentGroupNode));
      return;
    }
    // 子页异步加载期无可聚焦项（mihomo 状态等）：焦点已随
    // 底层 ExcludeFocus 掉到 scope，限时重试等首项构建，
    // 用户已自行落到真实节点则停，不抢焦。
    var attempts = 0;
    _detailRetry = Timer.periodic(const Duration(milliseconds: 120), (timer) {
      if (!mounted || ++attempts > 25) {
        timer.cancel();
        return;
      }
      final primary = FocusManager.instance.primaryFocus;
      // 分组列上等详情异步构建不算用户移焦；落到别的真实
      // 节点才停，不抢焦。
      if (primary != null &&
          primary is! FocusScopeNode &&
          !_groupFocus.contains(primary)) {
        timer.cancel();
        return;
      }
      if (target() case final node?) {
        timer.cancel();
        revealFocus(node, fallback: () => focusSync(_currentGroupNode));
      }
    });
  }

  /// 搜索定位具体项：详情全量构建（非懒列表），按锚点/标题
  /// 找节点后 revealFocus 滚动落焦；异步项（存储/代理数据
  /// 未到）限时重试，用户已自行移焦则停，不抢；实在找不到
  /// 落进详情语义首项，不把人晾在结果行。
  void _locateEntry(SettingsSearchEntry entry, FocusNode? from) {
    _locateTimer?.cancel();
    var attempts = 0;
    void attempt() {
      if (!mounted) return;
      final primary = FocusManager.instance.primaryFocus;
      if (attempts > 0 &&
          primary != null &&
          primary is! FocusScopeNode &&
          primary != from) {
        return;
      }
      if (_entryFocus(entry) case final target?) {
        revealFocus(target, fallback: () => focusSync(_currentGroupNode));
        return;
      }
      if (++attempts > 18) {
        if (_enterDetailTarget() case final target?) {
          revealFocus(target, fallback: () => focusSync(_currentGroupNode));
        }
        return;
      }
      _locateTimer = Timer(const Duration(milliseconds: 80), attempt);
    }

    _postFrame(attempt);
  }

  FocusNode? _entryFocus(SettingsSearchEntry entry) {
    // 倍速/画质是 chips 卡：落当前值 chip，不落卡头/首 chip。
    if (entry.group == SettingsGroup.playback && entry.title == tr('默认倍速')) {
      return _anchorFocus('playback-speed');
    }
    if (entry.group == SettingsGroup.playback && entry.title == tr('默认画质')) {
      return _anchorFocus('playback-quality');
    }
    for (final title in _entryTargets(entry)) {
      if (_findItemFocus(title) case final node?) return node;
    }
    return null;
  }

  /// 搜索标题与详情实际项标题不一致时的对应（按标题与索引
  /// 原文 tr() 比对，语言切换后两边同译仍一致；与
  /// settingsSearchEntryVisible 同口径）。
  List<String> _entryTargets(SettingsSearchEntry entry) {
    final title = entry.title;
    bool matches(String source) => title == tr(source);
    if (matches('模糊封面')) return [tr('在主页显示模糊封面按钮')];
    if (matches('代理地址')) return [tr('代理地址'), tr('连接方式')];
    if (matches('用户与密码') || matches('切换用户')) {
      return [widget.store.profile.name];
    }
    if (matches('锁定当前用户')) {
      return [tr('锁定当前用户'), widget.store.profile.name];
    }
    if (matches('重置设置')) return [tr('重置播放设置')];
    if (matches('导出与恢复备份') || matches('数据中心')) {
      return [tr('导出备份')];
    }
    if (matches('下载目录')) return [tr('更改并迁移目录'), tr('当前下载目录')];
    if (matches('快捷键')) return [tr('播放 / 暂停')];
    if (matches('崩溃记录')) return [tr('诊断')];
    // 索引名「模块管理」与组内行名「打开模块管理」不一致，
    // 不映射定位恒落空（310 幽灵定位）。
    if (matches('模块管理')) return [tr('打开模块管理')];
    return [title];
  }

  /// 按标题找设置项焦点：先认标题的祖先焦点（行/开关/chip
  /// 本身）；标题不在焦点控件内时（滑杆行）向上找最近的
  /// 行容器里唯一的焦点控件（滑杆），不越过卡片乱抓。
  FocusNode? _findItemFocus(String title) {
    final root = _detailScope.context;
    if (root == null) return null;
    final texts = <Element>[];
    _walkDetail(root as Element, (element) {
      final widget = element.widget;
      if (widget is Text && widget.data == title) texts.add(element);
      return true;
    });
    for (final text in texts) {
      FocusNode? deepest;
      for (final node in _detailScope.descendants) {
        if (!node.canRequestFocus || !focusNodeAttached(node)) continue;
        final nodeContext = node.context;
        if (nodeContext == null) continue;
        final nodeElement = nodeContext as Element;
        if (_isAncestorElement(nodeElement, text) &&
            (deepest == null ||
                nodeElement.depth > (deepest.context! as Element).depth)) {
          deepest = node;
        }
      }
      if (deepest != null) return deepest;
      // 滑杆行等：逐级向上，行容器内焦点控件很少（1~2 个）
      // 才认，到了卡片级（很多项）就停，不抓错项。
      var level = 0;
      FocusNode? rowFocus;
      text.visitAncestorElements((ancestor) {
        if (++level > 8 ||
            ancestor.widget is SettingsCard ||
            ancestor.widget is GroupCard) {
          return false;
        }
        final candidates = _focusableUnder(ancestor);
        if (candidates.length == 1) {
          rowFocus = candidates.single;
          return false;
        }
        if (candidates.length > 2) return false;
        return true;
      });
      if (rowFocus != null) return rowFocus;
    }
    return null;
  }

  /// 锚点内焦点：优先 selected 语义的当前值控件（chip/
  /// 胶囊），其次锚点内首个可聚焦控件。
  FocusNode? _anchorFocus(String id) {
    final context = _registry.anchorContext(id);
    if (context == null) return null;
    final candidates = _focusableUnder(context as Element);
    for (final node in candidates) {
      if (_hasSelectedSemantics(node)) return node;
    }
    return candidates.firstOrNull;
  }

  List<FocusNode> _focusableUnder(Element root) => [
    for (final node in _detailScope.descendants)
      if (node.canRequestFocus &&
          focusNodeAttached(node) &&
          node.context != null &&
          _isAncestorElement(root, node.context! as Element))
        node,
  ];

  bool _hasSelectedSemantics(FocusNode node) {
    final context = node.context;
    if (context == null) return false;
    var selected = false;
    (context as Element).visitAncestorElements((ancestor) {
      final widget = ancestor.widget;
      if (widget is Semantics && widget.properties.selected == true) {
        selected = true;
        return false;
      }
      return true;
    });
    return selected;
  }

  bool _isAncestorElement(Element ancestor, Element descendant) {
    if (identical(ancestor, descendant)) return true;
    var found = false;
    descendant.visitAncestorElements((element) {
      if (identical(element, ancestor)) {
        found = true;
        return false;
      }
      return true;
    });
    return found;
  }

  bool _isHiddenFocus(FocusNode node) {
    final context = node.context;
    if (context == null) return true;
    var hidden = false;
    (context as Element).visitAncestorElements((ancestor) {
      final widget = ancestor.widget;
      if ((widget is Offstage && widget.offstage) ||
          (widget is ExcludeFocus && widget.excluding)) {
        hidden = true;
        return false;
      }
      return true;
    });
    return hidden;
  }

  void _walkDetail(Element root, bool Function(Element) visit) =>
      _walkVisibleElements(root, visit);

  List<EditableTextState> _editableStates() {
    final root = _detailScope.context;
    if (root == null) return const [];
    return _editableStatesUnder(root as Element);
  }

  /// 左栏链落焦：目标已构建同步落焦（连按逐格，不走延迟链）；
  /// 分组绕回目标在 ListView 屏外未构建时先滚分组列到该端
  /// 再落焦。滚动方向按目标所在端定（搜索上键绕末组要滚到
  /// 尾，此前按按键方向滚到头、末组永远构建不出来）。
  void _focusLeftNode(FocusNode target, List<FocusNode> chainNodes) {
    if (focusNodeAttached(target)) {
      focusSync(target);
      return;
    }
    ensureFocus(
      target,
      scrollIntoView: () {
        if (!_groupScroll.hasClients) return;
        final position = _groupScroll.position;
        // 分组行等高（52 + 4 上距）：按链内序号滚到目标行
        // 附近再落焦，绕回首/末组与展开后首个高级组都适用，
        // 不再只滚到头/尾让中间行永远构建不出来。
        final at = chainNodes.indexOf(target);
        final offset = at < 0
            ? position.minScrollExtent
            : (at * 56.0 - 112).clamp(
                position.minScrollExtent,
                position.maxScrollExtent,
              );
        position.jumpTo(offset.toDouble());
      },
      fallback: () => focusSync(_currentGroupNode),
    );
  }

  KeyEventResult _onGroupsKey(KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    // PC 真键盘：Shift 选字/Ctrl 跳词等修饰组合交回输入框，
    // 段表只接裸方向键。
    if (_pcTv &&
        (HardwareKeyboard.instance.isShiftPressed ||
            HardwareKeyboard.instance.isControlPressed ||
            HardwareKeyboard.instance.isMetaPressed)) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final primary = FocusManager.instance.primaryFocus;
    // 遥控形态左栏一条链：搜索框 -> 搜索结果逐格 -> 常用组
    // -> 高级展开行 ->（展开时）高级组 -> 绕回搜索框（309
    // 常用前置、高级折叠；折叠时高级组不在链里，展开行 OK
    // 展开后逐格可达）。清除钮不在竖链里：搜索框光标到末尾
    // 按右到清除钮，左回搜索框，上下同搜索框位置进链。
    // 结果行左键回当前分组、右键/OK 进该分组详情，BACK
    // 一次退页（见 PopScope）。
    final results = _keyNav && _query.trim().isNotEmpty
        ? _searchResults
        : const <SettingsSearchEntry>[];
    final resultNodes = [
      for (var i = 0; i < results.length; i++) _resultNodeAt(i),
    ];
    if (_keyNav &&
        (key == LogicalKeyboardKey.arrowUp ||
            key == LogicalKeyboardKey.arrowDown)) {
      // 用户主动上下移焦：解除未保存拦截的还焦抑制，下一个
      // 分组获焦该拦还拦。
      _suppressGuardGroup = null;
      final groupNodes = _groupChainNodes;
      final down = key == LogicalKeyboardKey.arrowDown;
      if (primary == _clearFocus) {
        final target = down
            ? (resultNodes.firstOrNull ?? groupNodes.first)
            : groupNodes.last;
        _focusLeftNode(target, groupNodes);
        if (_pcTv && _groupFocus.contains(target)) {
          _onGroupFocus(SettingsGroup.values[_groupFocus.indexOf(target)]);
        }
        return KeyEventResult.handled;
      }
      final nodes = [_searchFocus, ...resultNodes, ...groupNodes];
      final at = nodes.indexOf(primary ?? _searchFocus);
      if (at >= 0 && nodes.length > 1) {
        final delta = down ? 1 : -1;
        final target = nodes[(at + delta) % nodes.length];
        _focusLeftNode(target, groupNodes);
        // PC 照 TV：方向键落分组即切组（防抖同遥控）；鼠标
        // 点击获焦只高亮、单击立即切，不走这条（见 _groupItems）。
        if (_pcTv && _groupFocus.contains(target)) {
          _onGroupFocus(SettingsGroup.values[_groupFocus.indexOf(target)]);
        }
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (_keyNav && key == LogicalKeyboardKey.arrowLeft) {
      if (primary == _clearFocus) {
        focusSync(_searchFocus);
        return KeyEventResult.handled;
      }
      if (resultNodes.contains(primary)) {
        focusSync(_currentGroupNode);
        return KeyEventResult.handled;
      }
      if (primary == _searchFocus) {
        // PC 真键盘：左键先移光标/选区，到头停住不退页，
        // 退页走返回钮/ESC，不学遥控左边缘退出。
        if (_pcTv) {
          return textFieldKeepsKey(key)
              ? KeyEventResult.ignored
              : KeyEventResult.handled;
        }
        final shell = AppShellState.of(context);
        if (shell == null || !shell.focusSideSettings()) {
          Navigator.of(context).maybePop();
        }
        return KeyEventResult.handled;
      }
      // 分组列最左再按左交壳层侧栏设置钮，不只能靠返回键
      // 退出（282 审计 P2）；高级展开行同分组口径。
      if (_groupFocus.contains(primary) || primary == _advancedToggleFocus) {
        final shell = AppShellState.of(context);
        // TV 侧栏设置钮未挂载（顶栏形态）时退页，不吞键空转；
        // PC 左边缘回窄侧栏设置项，回不去停住不退页。
        if (shell == null || !shell.focusSideSettings()) {
          if (!_pcTv) Navigator.of(context).maybePop();
        }
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (key != LogicalKeyboardKey.arrowRight &&
        !(_keyNav &&
            (key == LogicalKeyboardKey.select ||
                key == LogicalKeyboardKey.gameButtonA ||
                // ENTER 型遥控盒子 OK 发 enter/numpadEnter，
                // 只认 select 时分组 OK 进不了详情。
                key == LogicalKeyboardKey.enter ||
                key == LogicalKeyboardKey.space ||
                key == LogicalKeyboardKey.numpadEnter))) {
      return KeyEventResult.ignored;
    }
    if (_keyNav) {
      // 搜索框右键：光标未到末尾/有选区先移光标（交回输入框，
      // 平板 EditableText 光标路径不误伤）；到末尾且有查询时
      // 到清除钮；无查询时右键是进详情（与分组右键同义），落
      // 详情恢复位——此前无查询右键 ignored，六键下从搜索框
      // 只能先下到分组再右进详情，多绕一圈还像没反应。
      // OK 是开输入，不误跳详情。
      if (primary == _searchFocus) {
        if (key != LogicalKeyboardKey.arrowRight || textFieldKeepsKey(key)) {
          return KeyEventResult.ignored;
        }
        if (_query.isNotEmpty) {
          focusSync(_clearFocus);
          return KeyEventResult.handled;
        }
        // 连按路过分组后上到搜索框、详情还没落定：右键进
        // 详情先落定待切分组，不进旧分组详情。
        if (_pendingGroup != null && _pendingGroup != _group) {
          if (_subpage != null && _subpageDirty()) {
            unawaited(_guardedSwitch(_pendingGroup!));
            return KeyEventResult.handled;
          }
          _commitGroup(_pendingGroup!);
          _postFrame(_focusDetail);
          return KeyEventResult.handled;
        }
        final target = _enterDetailTarget();
        if (target != null) {
          revealFocus(target, fallback: () => focusSync(_searchFocus));
        }
        // 详情暂无可聚焦项（异步加载）也 handled 停在搜索框，
        // 不让右键漏到全局遍历横跳到无关控件。
        return KeyEventResult.handled;
      }
      // 结果行右键/OK 进该分组并定位到具体项（与分组右键/
      // OK 同义，多一步落到搜的那一项）。
      final resultAt = resultNodes.indexOf(primary ?? _searchFocus);
      if (resultAt >= 0) {
        unawaited(_pickSearchResult(results[resultAt]));
        return KeyEventResult.handled;
      }
      if (primary == _clearFocus) {
        // OK 交清除钮原生激活；右键是边缘停住，不横跳详情。
        return key == LogicalKeyboardKey.arrowRight
            ? KeyEventResult.handled
            : KeyEventResult.ignored;
      }
      // 高级展开行 OK/右键只展开/收起高级组，不进详情、
      // 不切组；展开后下键逐格进高级组（六键闭环）。
      if (primary == _advancedToggleFocus) {
        _toggleAdvanced();
        return KeyEventResult.handled;
      }
      // OK/右键只在分组上进详情。
      if (!_groupFocus.contains(primary)) {
        return KeyEventResult.ignored;
      }
      // 连按未落定时右键/OK 立即落定当前聚焦分组再进详情，
      // 不等防抖、不进旧分组（不吞键）。
      final focusedGroup = SettingsGroup.values[_groupFocus.indexOf(primary!)];
      if (focusedGroup != _group) {
        if (_subpage != null && _subpageDirty()) {
          unawaited(_guardedSwitch(focusedGroup));
          return KeyEventResult.handled;
        }
        _commitGroup(focusedGroup);
        _postFrame(_focusDetail);
        return KeyEventResult.handled;
      }
    }
    // 非遥控形态（PC 窗口键盘）右键落在展开行同样只展开/
    // 收起，不横跳详情；回车/空格走展开行原生点按。
    if (primary == _advancedToggleFocus) {
      _toggleAdvanced();
      return KeyEventResult.handled;
    }
    final target = _enterDetailTarget();
    if (target == null) return KeyEventResult.ignored;
    revealFocus(target, fallback: () => focusSync(_currentGroupNode));
    return KeyEventResult.handled;
  }

  KeyEventResult _onDetailKey(KeyEvent event) {
    if (!_keyNav) return KeyEventResult.ignored;
    if (_pcTv &&
        (HardwareKeyboard.instance.isShiftPressed ||
            HardwareKeyboard.instance.isControlPressed ||
            HardwareKeyboard.instance.isMetaPressed)) {
      return KeyEventResult.ignored;
    }
    // 设置内容版式不动，只保证六键可达不跑偏：详情显式
    // 行分区（设置行/chips 行/开关/滑杆逐行登记），行内
    // 逐格、上下相邻行最近列，左边缘回分组列；候选收窄
    // 详情 scope 不串分组列，表外焦点回落先滚再找。
    final detailContext = _detailScope.context ?? context;
    final result = tvSectionKey(
      detailContext,
      event,
      onLeftEdge: () => focusSync(_currentGroupNode),
    );
    return result == KeyEventResult.ignored
        ? remotePageKey(
            detailContext,
            event,
            onLeftEdge: () => focusSync(_currentGroupNode),
          )
        : result;
  }

  @override
  Widget build(BuildContext context) =>
      settingsSplit(context) ? _split(context) : _phone(context);

  Widget _phone(BuildContext context) {
    if (_phoneGroup case final group?) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) setState(() => _phoneGroup = null);
        },
        child: _groupPage(
          group,
          onBack: () => setState(() => _phoneGroup = null),
        ),
      );
    }
    return Theme(
      data: glassOverlayTheme(context),
      child: Scaffold(
        appBar: GlassAppBar(title: tr('设置')),
        body: ListenableBuilder(
          listenable: widget.store,
          builder: (context, _) => ListView(
            padding: EdgeInsets.fromLTRB(
              16,
              6,
              16,
              24 + MediaQuery.paddingOf(context).bottom,
            ),
            children: [
              _searchField(),
              // 手机搜索原样只进分组页（手机不动）。
              _searchResultsCard(onPick: (entry) => _openGroup(entry.group)),
              // 常用组前置、高级组折叠（309）：展开行点开才露
              // 存储/网络与代理/控制/高级/关于；搜索直达高级
              // 组不经折叠（上方结果直接进分组页），不留死路。
              SettingsCard(
                children: [
                  for (final group in _commonGroups) _phoneGroupTile(group),
                  SettingsTile(
                    key: const ValueKey('settings-advanced-toggle'),
                    icon: Icons.tune_rounded,
                    iconColor: const Color(0xFF8E8E93),
                    title: tr('高级设置'),
                    subtitle: _advancedExpanded
                        ? tr('收起高级设置')
                        : tr('存储、网络与代理、控制、高级、关于'),
                    trailing: Icon(
                      _advancedExpanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                    ),
                    onTap: _toggleAdvanced,
                  ),
                  if (_advancedExpanded)
                    for (final group in _advancedGroups) _phoneGroupTile(group),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _phoneGroupTile(SettingsGroup group) => SettingsTile(
    icon: group.icon,
    iconColor: group.color,
    title: group.label,
    subtitle: _summary(group),
    onTap: () => _openGroup(group),
  );

  void _openGroup(SettingsGroup group) => openPage<void>(
    context,
    (_) => _groupPage(group),
    target: ('settings-group', group),
  );

  Widget _groupPage(SettingsGroup group, {VoidCallback? onBack}) => Theme(
    data: glassOverlayTheme(context),
    child: Scaffold(
      appBar: GlassAppBar(title: group.label, onBack: onBack),
      body: ListView(
        padding: EdgeInsets.fromLTRB(
          16,
          6,
          16,
          24 + MediaQuery.paddingOf(context).bottom,
        ),
        children: [_section(group)],
      ),
    ),
  );

  Widget _split(BuildContext context) {
    // 版式同 TV 两栏（inset/无切换动画）；返回钮/BACK 口径
    // 仍按输入形态分：PC 照 TV 保留鼠标返回钮。版式参数
    // 只管 inset/动画，分组可见性必须看真 television——
    // 拿版式冒充会把 PC 的「控制」组（老板键/快捷键/小窗
    // 贴边）当 TV 藏掉，鼠标无路可达（305 P1）。
    final tvLayout = AppScope.tvLayoutOf(context);
    final remote = _remote;
    return PopScope(
      // 遥控 BACK 一次直接退页（焦点在详情/搜索/分组都一样，
      // 不先挪焦点回分组或搜索框弹输入法多按一次，豆包二轮
      // P1）；子页有未保存先确认。非遥控保持原子页口径：
      // 子页返回先关子页，无子页直接退。
      canPop: _leavingSettings,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (remote || _subpage == null) {
          unawaited(_requestLeaveSettings());
        } else {
          unawaited(_requestCloseSubpage());
        }
      },
      child: Theme(
        data: glassOverlayTheme(context),
        child: Scaffold(
          body: SafeArea(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: 280,
                  child: Focus(
                    canRequestFocus: false,
                    skipTraversal: true,
                    onFocusChange: (focused) {
                      if (focused && _detailLost) {
                        setState(() => _detailLost = false);
                      }
                    },
                    onKeyEvent: (_, event) => _onGroupsKey(event),
                    child: FocusScope(
                      node: _groupsScope,
                      child: _groupList(tvLayout),
                    ),
                  ),
                ),
                Expanded(
                  child: Focus(
                    canRequestFocus: false,
                    skipTraversal: true,
                    onFocusChange: (focused) {
                      setState(() => _detailFocused = focused);
                      if (focused) {
                        // 焦点已进详情（点按/右键落定）：取消
                        // 待切分组，高亮回当前组，不在用户
                        // 操作详情时突然切组关子页。
                        _cancelPendingGroup();
                        _highlight.value = _group;
                      }
                      if (!focused && _remote) {
                        _postFrame(() {
                          if (!mounted || _detailFocused) return;
                          final primary = FocusManager.instance.primaryFocus;
                          if ((primary == null || primary is FocusScopeNode) &&
                              !_detailLost) {
                            setState(() => _detailLost = true);
                          }
                        });
                      }
                    },
                    onKeyEvent: (_, event) => _onDetailKey(event),
                    // 段表标记：扫码字段上下/左边缘交本段表（310）。
                    child: FocusSectionMarker(
                      child: FocusScope(
                        node: _detailScope,
                        child: _detail(tvLayout),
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

  Widget _groupList(bool tvLayout) {
    // PC 照 TV 版式左距 16（315 审查，原 televisionInset 58
    // 是 TV overscan，PC 浪费）；真 TV 不动。
    final left = tvLayout
        ? (AppScope.pcTvLayoutOf(context) ? pcContentInset : televisionInset)
        : 16.0;
    final hideBack = AppScope.of(context).television;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(left, tvLayout ? 27 : 20, 12, 0),
          child: SizedBox(
            height: 48,
            child: Row(
              spacing: 4,
              children: [
                if (!hideBack)
                  BarButton(
                    icon: Icons.arrow_back_rounded,
                    tooltip: tr('返回'),
                    onPressed: () => unawaited(_requestLeaveSettings()),
                  ),
                Padding(
                  padding: EdgeInsets.only(left: hideBack ? 8 : 0),
                  child: Text(
                    tr('设置'),
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(left, 8, 12, 0),
          child: _searchField(),
        ),
        if (_query.trim().isNotEmpty)
          Padding(
            padding: EdgeInsets.fromLTRB(left, 0, 12, 0),
            child: _searchResultsCard(
              onPick: (entry) => unawaited(_pickSearchResult(entry)),
              remote: _keyNav,
            ),
          ),
        Expanded(
          // 高亮跟焦点走只重建分组列（连按路过不重建详情）；
          // 详情落定切组走 _commitGroup 的 setState。
          child: ValueListenableBuilder<SettingsGroup>(
            valueListenable: _highlight,
            builder: (context, selected, _) => ScrollConfiguration(
              behavior: ScrollConfiguration.of(
                context,
              ).copyWith(scrollbars: false),
              child: ListView(
                controller: _groupScroll,
                padding: EdgeInsets.fromLTRB(left, 4, 16, tvLayout ? 27 : 24),
                children: _groupItems(selected),
              ),
            ),
          ),
        ),
      ],
    );
  }

  // 可见性看真形态：PC 照 TV 版式仍是电脑，控制组（老板键/
  // 快捷键/贴边）必须鼠标可达；真 TV 才藏（见 _commonGroups/
  // _advancedGroups）。常用组前置，高级组折叠在展开行之后，
  // 默认折叠、展开后逐组进左栏链（309）。
  List<Widget> _groupItems(SettingsGroup selected) => [
    for (final group in _commonGroups) _groupItem(group, selected),
    Padding(
      padding: const EdgeInsets.only(top: 4),
      child: SettingsGroupItem(
        key: const ValueKey('settings-advanced-toggle'),
        label: tr('高级设置'),
        icon: Icons.tune_rounded,
        iconColor: const Color(0xFF8E8E93),
        trailingIcon: _advancedExpanded
            ? Icons.expand_less_rounded
            : Icons.expand_more_rounded,
        selected: false,
        focusNode: _advancedToggleFocus,
        autofocus: false,
        onTap: _toggleAdvanced,
        onFocus: _keyNav ? _onAdvancedToggleFocus : null,
      ),
    ),
    if (_advancedExpanded)
      for (final group in _advancedGroups) _groupItem(group, selected),
  ];

  Widget _groupItem(SettingsGroup group, SettingsGroup selected) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: SettingsGroupItem(
      key: ValueKey('settings-${group.name}'),
      label: group.label,
      icon: group.icon,
      iconColor: group.color,
      selected: group == selected,
      focusNode: _groupFocus[group.index],
      autofocus: _keyNav && group == _group,
      onTap: () => _onGroupTap(group),
      // PC 鼠标点击获焦只高亮不排队切组（单击立即切，
      // 见 _onGroupTap）；方向键落组切组在按键链里触发。
      onFocus: _remote
          ? () => _onGroupFocus(group)
          : _pcTv
          ? () => _highlight.value = group
          : null,
    ),
  );

  Widget _detail(bool tvLayout) {
    final subpage = _subpage;
    final top = tvLayout ? 27.0 : 20.0;
    final right = tvLayout ? televisionInset : 24.0;
    final content = SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(24, 8, right, tvLayout ? 27 : 32),
      child: Align(
        alignment: Alignment.topLeft,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1180),
          child: _section(_group),
        ),
      ),
    );
    // 注册表挂详情根：section 锚点与子页未保存判据都登记
    // 到这里（子页 body 的后代也能查到）。
    return SettingsDetailScope(
      registry: _registry,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Offstage(
            offstage: subpage != null,
            child: ExcludeFocus(
              excluding: subpage != null,
              child: _PaneSwitcher(
                duration: tvLayout ? Duration.zero : Motion.medium,
                offset: const Offset(0, 0.02),
                child: Column(
                  key: ValueKey(_group),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _DetailHeader(title: _group.label, top: top, right: right),
                    Expanded(child: content),
                  ],
                ),
              ),
            ),
          ),
          if (subpage != null)
            Column(
              key: ValueKey(subpage.title),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _DetailHeader(
                  title: subpage.title,
                  top: top,
                  right: right,
                  onBack: AppScope.of(context).television
                      ? null
                      : () => unawaited(_requestCloseSubpage()),
                ),
                Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(left: 8, right: right - 16),
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 776),
                        child: subpage.body(context),
                      ),
                    ),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _PaneSwitcher extends StatelessWidget {
  const _PaneSwitcher({
    required this.duration,
    required this.offset,
    required this.child,
  });

  final Duration duration;
  final Offset offset;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
    duration: Motion.of(context, duration),
    reverseDuration: Motion.of(context, Motion.short),
    switchInCurve: Motion.enter,
    switchOutCurve: Motion.exit,
    layoutBuilder: (current, previous) => Stack(
      fit: StackFit.expand,
      children: [
        for (final child in previous) _inert(child, true),
        if (current != null) _inert(current, false),
      ],
    ),
    transitionBuilder: (child, animation) => FadeTransition(
      opacity: animation,
      child: SlideTransition(
        position: Tween(begin: offset, end: Offset.zero).animate(animation),
        child: child,
      ),
    ),
    child: child,
  );

  // 新旧内容保持同一层级和同一 key，切换时不会重建内部状态
  static Widget _inert(Widget child, bool inert) => ExcludeFocus(
    key: child.key,
    excluding: inert,
    child: IgnorePointer(
      ignoring: inert,
      child: ExcludeSemantics(excluding: inert, child: child),
    ),
  );
}

class _DetailHeader extends StatelessWidget {
  const _DetailHeader({
    required this.title,
    required this.top,
    required this.right,
    this.onBack,
  });
  final String title;
  final double top;
  final double right;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.fromLTRB(onBack == null ? 24 : 16, top, right, 0),
    child: SizedBox(
      height: 48,
      child: Row(
        spacing: 4,
        children: [
          if (onBack != null)
            BarButton(
              icon: Icons.arrow_back_rounded,
              tooltip: tr('返回'),
              onPressed: onBack,
            ),
          Expanded(
            child: Semantics(
              header: true,
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
