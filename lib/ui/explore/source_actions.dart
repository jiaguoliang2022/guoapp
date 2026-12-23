import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../diary_service.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../source_modules.dart';
import '../app_scope.dart';
import '../mine/vod_config_loader.dart';
import '../modules/modules_page.dart';
import '../search/search_page.dart';
import '../shell/app_shell.dart';
import '../widgets/choice_panel.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/letter_keyboard.dart';
import '../widgets/scan_input_dialog.dart';
import '../../remote/remote_protocol.dart' show isValidConfigPushUrl;
import '../../remote/remote_server.dart' show RemoteReceiver;

/// 站源弹窗里输入配置地址载入的哨兵返回值，与站源 id 不撞。
const _configSentinel = '\u0000config:';

Future<void> pickSource(
  BuildContext anchor,
  LocalStore store, {
  String? initialConfigAddress,
  String? configError,
}) async {
  // 统一站源列表：弹窗与影视配置同一份站点。打开前先刷模块
  // 列表，把接口站点（本地 py/js、远程 Python/JS/type4）发布
  // 进站源表，弹窗里不再只有红果等模块站源；刷新失败记日记
  // 并用现有列表，不挡切换（此前静默吞错，失败时文件夹标签
  // 与本地站源一起消失，无从排查）。
  var modules = const <SourceModule>[];
  if (store.profile.admin && !store.locked) {
    try {
      modules = await AppScope.of(anchor).repository.modules();
    } catch (failure) {
      DiaryService.add('[Source] 全部站源刷新模块列表失败：$failure');
    }
    if (!anchor.mounted) return;
  }
  final byId = {for (final module in modules) module.id: module};
  // 站源表补漏：已装接口站若还没进表（表过期/发布漏掉），
  // 从模块列表补进同一份列表并发布回站源表，保证能切换；
  // 已禁用的不进弹窗，与影视配置开关同口径。
  final missing = missingCatvodSources(
    modules,
    existingIds: {for (final site in SourceSite.allValues) site.id},
    enabled: (id) => store.profile.allows(id) && store.sourceEnabled(id),
  );
  if (missing.isNotEmpty) {
    SourceSite.install([...SourceSite.allValues, ...missing]);
    store.sourcesChanged();
  }
  final sources = store.sources;
  final value = await showChoicePanel<String>(
    context: anchor,
    title: tr('全部站源'),
    options: [
      for (final source in sources)
        ChoiceOption(
          source.id,
          source.name,
          translate: byId[source.id] == null
              ? (modules.isEmpty ? null : tr('模块站源'))
              : sourceModuleTypeLabel(byId[source.id]!),
          group: byId[source.id] == null
              ? tr('模块')
              : sourceFolderGroup(byId[source.id]!),
        ),
    ],
    selected: store.source,
    grid: ChoiceGrid.sources,
    // 分类标签常显：模块 / Python / JS / 在线，type4 在线
    // 接口单独一类不挤 JS；不设「全部」，站源多时全量
    // 列表加载慢且难找，打开默认落在当前站源所在分类。
    fixedGroups: store.profile.admin ? sourceFolderGroups : const [],
    showAllGroup: false,
    // 站源页直接输入配置地址载入，不用进模块页输入。
    header: store.profile.admin && !store.locked
        ? _ConfigAddressInput(
            store: store,
            current: initialConfigAddress ?? store.vodConfigAddress,
            history: store.catvodImportHistory,
            error: configError,
          )
        : null,
    // 左上角弹窗恢复原样：底部只有一个「打开模块」跳模块页；
    // 影视配置在模块页「热加载」页签之后，不在弹窗里并列。
    action: store.profile.admin
        ? (
            label: tr('打开模块'),
            icon: Icons.extension_rounded,
            onPressed: () =>
                openPage<void>(anchor, (_) => ModulesPage(store: store)),
          )
        : null,
  );
  if (value != null && value.startsWith('\u0000config-done:')) {
    if (!anchor.mounted) return;
    ScaffoldMessenger.maybeOf(anchor)?.showSnackBar(
      SnackBar(content: Text(value.substring('\u0000config-done:'.length))),
    );
    await pickSource(anchor, store);
    return;
  }
  if (value != null && value.startsWith(_configSentinel)) {
    if (!anchor.mounted) return;
    await _loadConfigFromPicker(
      anchor,
      store,
      value.substring(_configSentinel.length),
    );
    return;
  }
  if (value == null || value == store.source) return;
  try {
    await store.setSource(value);
  } catch (_) {
    if (!anchor.mounted) return;
    ScaffoldMessenger.maybeOf(
      anchor,
    )?.showSnackBar(SnackBar(content: Text(tr('未能切换站源，请重试'))));
  }
}

/// 站源弹窗输入的配置地址载入：与扫码推送同口径
/// （loadVodConfigUrl），载完重开站源弹窗选新站；
/// 失败保留当前接口并提示，也重开方便改地址重试。
Future<void> _loadConfigFromPicker(
  BuildContext anchor,
  LocalStore store,
  String url,
) async {
  final repository = AppScope.of(anchor).repository;
  var cancelRequested = false;
  // 进度弹窗路由自己关（302 F）：BACK 不关弹窗裸跑后
  // 完成时 root pop 误退整页；BACK/停止钮请求取消，
  // 载入在检查点停、当前接口保留，弹窗随完成关闭。
  final route = DialogRoute<void>(
    context: anchor,
    barrierDismissible: false,
    builder: (_) => PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) cancelRequested = true;
      },
      child: AlertDialog(
        content: Row(
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 16),
            Expanded(child: Text(tr('正在载入接口…'))),
          ],
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => cancelRequested = true,
              child: Text(tr('停止载入')),
            ),
          ),
        ],
      ),
    ),
  );
  Navigator.of(anchor, rootNavigator: true).push(route);
  // 尝试过的地址先落历史：失败后重开弹窗有 chip 可再选，
  // 不用遥控器重打一遍（303 P2）。
  await store.addCatvodImportHistory(url);
  String message;
  var failed = false;
  try {
    message = await loadVodConfigUrl(
      repository,
      store,
      url,
      shouldCancel: () => cancelRequested,
    );
  } catch (failure) {
    failed = true;
    message = '$failure';
  }
  if (!anchor.mounted) return;
  if (route.isCurrent) Navigator.of(anchor, rootNavigator: true).pop();
  ScaffoldMessenger.maybeOf(
    anchor,
  )?.showSnackBar(SnackBar(content: Text(message)));
  // 失败/取消重开保留已输入地址并常显错误原因，不清空
  // 字段让用户对着空白框猜（303 P2）；成功落当前接口。
  final cancelled = message.startsWith(tr('已取消'));
  await pickSource(
    anchor,
    store,
    initialConfigAddress: failed || cancelled ? url : null,
    configError: failed || cancelled ? message : null,
  );
}

/// 站源弹窗顶部的配置地址输入行：预填当前接口地址，
/// 粘贴或输入后点「载入」直接换接口，不用进模块页。
class _ConfigAddressInput extends StatefulWidget {
  const _ConfigAddressInput({
    required this.store,
    required this.current,
    this.history = const [],
    this.error,
  });
  final LocalStore store;
  final String current;
  final String? error;

  /// 历史配置地址：TV 免打字点选填入（确认点「载入」才换接口）。
  final List<String> history;

  @override
  State<_ConfigAddressInput> createState() => _ConfigAddressInputState();
}

class _ConfigAddressInputState extends State<_ConfigAddressInput> {
  late String? _error = widget.error;

  /// 头部行显式焦点（310）：字段右键二维码钮后逐格到
  /// 粘贴/载入，label 可追踪不靠几何猜。
  final _pasteFocus = FocusNode(debugLabel: 'source-config-paste');
  final _loadFocus = FocusNode(debugLabel: 'source-config-load');
  late final _controller = TextEditingController(
    text:
        widget.current.startsWith('http://') ||
            widget.current.startsWith('https://')
        ? widget.current
        : '',
  );

  @override
  void dispose() {
    _controller.dispose();
    _pasteFocus.dispose();
    _loadFocus.dispose();
    super.dispose();
  }

  void _submit() {
    final television = AppScope.of(context).television;
    // TV 手输/粘贴缺协议自动补 https 并清洗；失败保留已输入。
    final url = television
        ? normalizeTvUrlInput(_controller.text)
        : _controller.text.trim();
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            television
                ? tr('地址无效，未载入：当前接口不变，已输入保留，可改后再载入')
                : tr('请输入 http(s) 配置地址'),
          ),
        ),
      );
      return;
    }
    if (television && url != _controller.text.trim()) {
      _controller.text = url;
    }
    Navigator.pop(context, '$_configSentinel$url');
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      // 扫码首选（303）：遥控打网址太累，手机扫码粘贴
      // 发送自动载入；键盘/粘贴/历史保留兜底。
      if (AppScope.of(context).television) ...[
        ScanInputButton(
          store: widget.store,
          filled: true,
          title: tr('推送影视配置到糖果'),
          hint: tr('粘贴影视 json 接口地址，点发送后电视自动载入。仅载入信任的接口，换接口后旧接口站点消失。'),
          placeholder: 'https://…/config.json',
          validate: isValidConfigPushUrl,
          invalidMessage: tr('接口地址不对，填 http 或 https 开头的 json 接口地址'),
          onSubmit: (url) => loadVodConfigUrl(
            AppScope.of(context).repository,
            widget.store,
            url,
            shouldCancel: () => RemoteReceiver.instance.scanCancelRequested,
          ),
          onResult: (message) =>
              Navigator.pop(context, '\u0000config-done:$message'),
        ),
        const SizedBox(height: 8),
      ],
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: FormTextField(
              controller: _controller,
              url: true,
              // 309 TV 手动输入+扫码钮载入，不走逐格键盘。
              scanStore: widget.store,
              scanTitle: tr('推送影视配置到糖果'),
              scanHint: tr('粘贴影视 json 接口地址，点发送后电视自动载入。仅载入信任的接口，换接口后旧接口站点消失。'),
              scanPlaceholder: 'https://…/config.json',
              scanValidate: isValidConfigPushUrl,
              scanInvalidMessage: tr('接口地址不对，填 http 或 https 开头的 json 接口地址'),
              onSubmitted: (_) => _submit(),
              onChanged: (_) => setState(() => _error = null),
              decoration: InputDecoration(
                labelText: tr('配置地址'),
                hintText: 'https://…/config.json',
                isDense: true,
              ),
            ),
          ),
          // PC/手机粘贴钮在字段内（FormTextField suffix），
          // 外置钮只留 TV（遥控可达、字段内是扫码角标）。
          if (AppScope.of(context).television) ...[
            const SizedBox(width: 8),
            FocusRing(
              radius: 20,
              child: IconButton.outlined(
                focusNode: _pasteFocus,
                tooltip: tr('粘贴'),
                icon: const Icon(Icons.content_paste_rounded, size: 18),
                onPressed: () async {
                  final television = AppScope.of(context).television;
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  final raw = data?.text?.trim() ?? '';
                  final text = television ? normalizeTvUrlInput(raw) : raw;
                  if (text.isEmpty || !mounted) return;
                  _controller.value = TextEditingValue(
                    text: text,
                    selection: TextSelection.collapsed(offset: text.length),
                  );
                  setState(() {});
                },
              ),
            ),
          ],
          const SizedBox(width: 8),
          FocusRing(
            radius: 20,
            child: FilledButton(
              focusNode: _loadFocus,
              // 空地址也保焦可达（310）：禁用会让遥控右键
              // 跳过载入钮落到别处；空按走 _submit 明说
              // 地址无效、当前接口不变。
              onPressed: _submit,
              child: Text(tr('载入')),
            ),
          ),
        ],
      ),
      if (_error != null && _error!.isNotEmpty) ...[
        const SizedBox(height: 6),
        Text(
          _error!,
          style: TextStyle(
            fontSize: 13,
            color: Theme.of(context).colorScheme.error,
          ),
        ),
      ],
      // 历史点选是 TV 免打字入口；手机版面不动。
      if (AppScope.of(context).television && widget.history.isNotEmpty) ...[
        const SizedBox(height: 8),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            spacing: 8,
            children: [
              for (final address in widget.history.take(8))
                FocusRing(
                  radius: 999,
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.history_rounded, size: 16),
                    label: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 260),
                      child: Text(
                        address,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    onPressed: () {
                      _controller.value = TextEditingValue(
                        text: address,
                        selection: TextSelection.collapsed(
                          offset: address.length,
                        ),
                      );
                      setState(() {});
                    },
                  ),
                ),
            ],
          ),
        ),
      ],
    ],
  );
}

Future<void> openSearch(
  BuildContext context,
  LocalStore store,
  SourceSite source, {
  String query = '',
}) => openPage<void>(
  context,
  (_) => SearchPage(store: store, source: source, query: query),
);
