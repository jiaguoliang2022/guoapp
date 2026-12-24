import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../local_resources.dart';
import '../../local_store.dart';
import '../app_scope.dart';
import '../mine/vod_config_loader.dart';
import '../modules/module_bundle.dart' show moduleArchiveMaxBytes;
import '../modules/module_install.dart' show installModuleArchiveBytes;

/// PC 拖放导入（A 方案）：配置 .json / Python 爬虫 .py /
/// JS 爬虫 .js / 模块包 .zip（.idjplugin）拖入窗口即导入，
/// 复用已有导入口径——模块包走 installModuleArchiveBytes
/// （与模块管理「选择本地文件」同口径，整包自动拆装），配置走
/// [loadVodConfigUrl]（与影视配置页手输本地路径同口径，
/// 失败保留当前接口），爬虫走 [writeLocalResourceFile] 落
/// Candy/py|js 后刷新本地资源并自动载入（与「添加爬虫」
/// 同口径）。仅桌面 window 形态生效，手机/平板/电视不挂。
///
/// 原生拖放事件由壳层 DropTarget 转给
/// [DesktopDropImportController]，高亮遮罩与导入反馈由
/// [DesktopDropImport] 自带，壳层只包一层不写业务。
/// 本组件挂在 Navigator 之上（MaterialApp builder 里包住
/// 路由栈），覆盖确认弹窗不能拿自己的 context 弹——
/// Navigator.of 找不到祖先必抛错、整批导入中止（305 P1）；
/// 壳层须传 [DesktopDropImport.navigatorKey]，弹窗挂到
/// Navigator 的 overlay 上。

enum DropImportKind { config, python, javascript, module, unsupported }

/// 按扩展名分类拖入文件（大小写不敏感，路径分隔符两种都认）。
DropImportKind classifyDropFile(String path) {
  final name = path.split(RegExp(r'[/\\]')).last.trim().toLowerCase();
  if (name.startsWith('.')) return DropImportKind.unsupported;
  if (name.endsWith('.json')) return DropImportKind.config;
  if (name.endsWith('.py')) return DropImportKind.python;
  if (name.endsWith('.js')) return DropImportKind.javascript;
  if (name.endsWith('.zip') || name.endsWith('.idjplugin')) {
    return DropImportKind.module;
  }
  return DropImportKind.unsupported;
}

String dropFileName(String path) => path.split(RegExp(r'[/\\]')).last;

/// 一次拖放的解析结果：配置/爬虫/模块包/不支持四堆，顺序保留。
typedef DropImportPlan = ({
  List<String> configs,
  List<String> scripts,
  List<String> modules,
  List<String> unsupported,
});

DropImportPlan planDropImport(List<String> paths) {
  final configs = <String>[];
  final scripts = <String>[];
  final modules = <String>[];
  final unsupported = <String>[];
  for (final path in paths) {
    switch (classifyDropFile(path)) {
      case DropImportKind.config:
        configs.add(path);
      case DropImportKind.python || DropImportKind.javascript:
        scripts.add(path);
      case DropImportKind.module:
        modules.add(path);
      case DropImportKind.unsupported:
        unsupported.add(path);
    }
  }
  return (
    configs: configs,
    scripts: scripts,
    modules: modules,
    unsupported: unsupported,
  );
}

/// 爬虫单文件上限：与扫描 smartLoadScriptMaxBytes、推送
/// scriptPushMaxBytes 同口径 16MiB（用例守三处相等）。
const dropScriptMaxBytes = 16 * 1024 * 1024;

/// 拖放失败原因翻成中文可读文案：原始异常多为英文
/// （FileSystemException: Cannot open file...），直接拼给
/// 用户等于没说。已是中文的业务失败（AppFailure/带中文的
/// FormatException）保留原文，其余按类型归类。
String dropImportErrorText(Object failure) {
  if (failure is AppFailure) return failure.message;
  if (failure is FileSystemException) {
    return tr('文件读不到或写不进去（可能已被移动、被占用或没有权限）');
  }
  if (failure is FormatException) {
    final message = failure.message;
    return RegExp(r'[\u4e00-\u9fff]').hasMatch(message)
        ? message
        : tr('文件格式不对，无法导入');
  }
  final text = '$failure';
  return RegExp(r'[\u4e00-\u9fff]').hasMatch(text) ? text : tr('导入时出错，请重试');
}

/// 执行一次拖放导入，返回可直接显示的结果文案（成功计数 +
/// 失败逐项原因 + 跳过说明）。[confirmOverwrite] 收到同名
/// 已存在的爬虫文件名，返回是否覆盖；不传默认不覆盖跳过。
Future<String> importDroppedFiles({
  required AppRepository repository,
  required LocalStore store,
  required List<String> paths,
  Future<bool> Function(List<String> names)? confirmOverwrite,
}) async {
  if (!store.profile.admin || store.locked) {
    return tr('当前用户没有导入权限，未导入任何文件');
  }
  final plan = planDropImport(paths);
  final notes = <String>[];
  final failures = <String>[];
  if (plan.unsupported.isNotEmpty) {
    notes.add(
      tr('已跳过 {0} 个不支持的文件（只认 .json 配置、.py/.js 爬虫、.zip 模块包）：{1}', [
        plan.unsupported.length,
        plan.unsupported.take(3).map(dropFileName).join(tr('、')),
      ]),
    );
  }

  var scriptsAdded = 0;
  final addedScripts = <(String, bool)>[];
  if (plan.scripts.isNotEmpty) {
    // 同批同名（不同目录拖入同名爬虫）：只留最后一个并
    // 明说，不逐个覆盖让用户猜最后生效的是哪份。
    final byName = <String, String>{};
    for (final path in plan.scripts) {
      byName[dropFileName(path)] = path;
    }
    if (byName.length < plan.scripts.length) {
      notes.add(
        tr('同批有 {0} 个同名爬虫，只导入最后一个', [plan.scripts.length - byName.length]),
      );
    }
    final scripts = byName.values.toList();
    String? rootPath;
    var rootPaths = const <String>[];
    try {
      rootPaths = await localResourceRootPaths();
      rootPath = rootPaths.first;
    } catch (failure) {
      failures.add(tr('找不到爬虫存放目录：{0}', [dropImportErrorText(failure)]));
    }
    if (rootPath != null) {
      // 同名查全部扫描目录（305 P2-5）：旧目录同名被主
      // 目录遮蔽，只查主目录漏报覆盖、删后复活。
      final existing = <String>[
        for (final path in scripts)
          if (localScriptCopies(
            rootPaths,
            isPython: classifyDropFile(path) == DropImportKind.python,
            name: dropFileName(path),
          ).isNotEmpty)
            dropFileName(path),
      ];
      var overwrite = false;
      if (existing.isNotEmpty) {
        try {
          overwrite = await confirmOverwrite?.call(existing) ?? false;
        } catch (failure) {
          // 弹窗挂载/确认环节出错只跳过同名文件，不中止
          // 整批：其余新爬虫与配置照常导入（305 P1）。
          failures.add(
            tr('覆盖确认没能打开，同名爬虫未覆盖：{0}', [dropImportErrorText(failure)]),
          );
        }
        if (!overwrite) {
          notes.add(tr('同名爬虫未覆盖，已跳过：{0}', [existing.join(tr('、'))]));
        }
      }
      for (final path in scripts) {
        final name = dropFileName(path);
        if (!overwrite && existing.contains(name)) continue;
        try {
          final file = File(path);
          final size = await file.length();
          if (size > dropScriptMaxBytes) {
            failures.add('$name：${tr('文件过大，已跳过')}');
            continue;
          }
          await writeLocalResourceFile(
            rootPath: rootPath,
            isPython: classifyDropFile(path) == DropImportKind.python,
            fileName: name,
            bytes: await file.readAsBytes(),
          );
          scriptsAdded++;
          addedScripts.add((
            name,
            classifyDropFile(path) == DropImportKind.python,
          ));
        } catch (failure) {
          // 单文件失败不中止整批，后面的文件照常导入。
          failures.add('$name：${dropImportErrorText(failure)}');
        }
      }
      if (scriptsAdded > 0) {
        notes.add(tr('已导入 {0} 个爬虫文件到 {1}', [scriptsAdded, rootPath]));
        // 无配置同拖时自动载入本地资源（新爬虫立即成为站点，
        // 与添加爬虫同口径）；有配置时以配置为准不抢切换，
        // 爬虫已落盘，下次载入本地资源即生效。
        try {
          final scan = await refreshLocalResources();
          // 落盘后校验真进扫描（305 F1）：没进的逐个报错，
          // 不报导入成功却在站源找不到。
          for (final (name, isPython) in addedScripts) {
            if (!scanContainsLocalScript(
              scan,
              isPython: isPython,
              name: name,
            )) {
              failures.add(
                '$name：${tr('已保存但本地资源扫描未确认到它（目录可能不可读），请在影视配置页点「本地资源」刷新确认')}',
              );
            }
          }
          if (plan.configs.isEmpty) {
            if (scan.sites.isEmpty) {
              failures.add(tr('本地资源刷新后没有可用站点，当前接口未切换'));
            } else {
              notes.add(
                await loadVodConfigUrl(repository, store, scan.configUrl),
              );
            }
          }
        } catch (failure) {
          failures.add(
            tr('爬虫已保存，但载入本地资源失败：{0}', [dropImportErrorText(failure)]),
          );
        }
      }
    }
  }

  if (plan.modules.isNotEmpty) {
    // 模块包逐个安装（整包在 installModuleArchiveBytes 内
    // 拆装）；单包失败不中止整批，与爬虫同口径。放在配置
    // 之前：同拖配置时以配置为准切换接口，模块已装好保留。
    var modulesInstalled = 0;
    for (final path in plan.modules) {
      final name = dropFileName(path);
      try {
        final file = File(path);
        if (!await file.exists()) {
          failures.add('$name：${tr('文件不存在或已被移动')}');
          continue;
        }
        if (await file.length() > moduleArchiveMaxBytes) {
          failures.add('$name：${tr('安装包过大，请拆成多个整包或逐个导入模块包')}');
          continue;
        }
        modulesInstalled += await installModuleArchiveBytes(
          repository,
          store,
          await file.readAsBytes(),
          name: name,
        );
      } catch (failure) {
        failures.add('$name：${dropImportErrorText(failure)}');
      }
    }
    if (modulesInstalled > 0) {
      notes.add(tr('已安装 {0} 个模块', [modulesInstalled]));
    }
  }

  if (plan.configs.isNotEmpty) {
    // 单配置模型：一次只载入一个，拖多个取最后一个并明说，
    // 不逐个载入互相覆盖让用户猜最后生效的是哪个。
    if (plan.configs.length > 1) {
      notes.add(
        tr('拖入 {0} 个配置，只载入最后一个：{1}', [
          plan.configs.length,
          dropFileName(plan.configs.last),
        ]),
      );
    }
    final config = plan.configs.last;
    try {
      if (!await File(config).exists()) {
        failures.add('${dropFileName(config)}：${tr('文件不存在或已被移动')}');
      } else {
        notes.add(await loadVodConfigUrl(repository, store, config));
      }
    } catch (failure) {
      failures.add(
        tr('配置 {0} 导入失败，已保留当前接口：{1}', [
          dropFileName(config),
          dropImportErrorText(failure),
        ]),
      );
    }
  }

  if (failures.isNotEmpty) {
    notes.add(
      tr('{0} 个失败：{1}', [failures.length, failures.take(3).join(tr('；'))]),
    );
  }
  if (notes.isEmpty) {
    return tr('没有可导入的文件（只认 .json 配置、.py/.js 爬虫、.zip 模块包）');
  }
  return notes.join(tr('，'));
}

/// 壳层与拖放组件之间的桥：原生 DropTarget 事件转进来，
/// 组件负责高亮遮罩、覆盖确认弹窗与结果反馈。
class DesktopDropImportController extends ChangeNotifier {
  bool _dragging = false;
  bool get dragging => _dragging;

  Future<String> Function(List<String> paths)? _handler;

  void setDragging(bool value) {
    if (_dragging == value) return;
    _dragging = value;
    notifyListeners();
  }

  /// 松手落文件：返回结果文案（组件同时弹 SnackBar）。
  /// 未挂载组件（非桌面 window）时返回空串不动作。
  Future<String> drop(List<String> paths) async {
    setDragging(false);
    final handler = _handler;
    if (handler == null) return '';
    return handler(paths);
  }

  void _attach(Future<String> Function(List<String> paths) handler) =>
      _handler = handler;

  void _detach(Future<String> Function(List<String> paths) handler) {
    if (_handler == handler) _handler = null;
  }
}

/// 拖放导入宿主：包在壳层内容外，拖入时全窗高亮提示，
/// 落文件后导入并反馈。非桌面平台直通 child
/// （不挂遮罩、不接事件），手机/平板/电视零影响。
class DesktopDropImport extends StatefulWidget {
  const DesktopDropImport({
    super.key,
    required this.store,
    required this.controller,
    required this.child,
    this.navigatorKey,
  });
  final LocalStore store;
  final DesktopDropImportController controller;
  final Widget child;

  /// 根 Navigator：本组件在 Navigator 之上，覆盖确认弹窗
  /// 与结果 SnackBar 必须挂到它的 overlay 里（见文件头）。
  final GlobalKey<NavigatorState>? navigatorKey;

  @override
  State<DesktopDropImport> createState() => _DesktopDropImportState();
}

class _DesktopDropImportState extends State<DesktopDropImport> {
  bool _busy = false;

  // 桌面端不分窗口宽窄：窄窗形态判成 phone 时拖放此前
  // 静默无反应（遮罩不显、落文件不导入也不报错，305 P2）；
  // 拖放是电脑操作，与版式形态无关。手机/平板/电视平台
  // 不是桌面，天然不挂。
  bool get _enabled => desktopPlatform;

  @override
  void initState() {
    super.initState();
    widget.controller._attach(_handleDrop);
  }

  @override
  void didUpdateWidget(DesktopDropImport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller._detach(_handleDrop);
      widget.controller._attach(_handleDrop);
    }
  }

  @override
  void dispose() {
    widget.controller._detach(_handleDrop);
    super.dispose();
  }

  Future<String> _handleDrop(List<String> paths) async {
    if (!_enabled || paths.isEmpty) return '';
    if (_busy) {
      final message = tr('正在导入，请稍候再拖入');
      _show(message);
      return message;
    }
    setState(() => _busy = true);
    try {
      final message = await importDroppedFiles(
        repository: AppScope.of(context).repository,
        store: widget.store,
        paths: paths,
        confirmOverwrite: _confirmOverwrite,
      );
      if (mounted) _show(message);
      return message;
    } catch (failure) {
      final message = tr('导入失败：{0}', [dropImportErrorText(failure)]);
      if (mounted) _show(message);
      return message;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 弹窗/SnackBar 的挂载点：Navigator overlay 的 context
  /// （祖先里有 Navigator 与 ScaffoldMessenger）；没传
  /// navigatorKey 时退回自身 context（组件挂在路由内时可用）。
  BuildContext get _overlayContext =>
      widget.navigatorKey?.currentState?.overlay?.context ?? context;

  Future<bool> _confirmOverwrite(List<String> names) async {
    if (!mounted) return false;
    final accepted = await showDialog<bool>(
      context: _overlayContext,
      builder: (dialogContext) => AlertDialog(
        title: Text(tr('覆盖已有爬虫？')),
        content: Text(
          tr('{0} 已存在（含旧位置同名副本），继续会覆盖主目录文件，旧副本仍被遮蔽；删除时将一并删除全部副本。', [
            names.join(tr('、')),
          ]),
        ),
        actions: [
          FilledButton(
            autofocus: true,
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(tr('取消')),
          ),
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(tr('覆盖')),
          ),
        ],
      ),
    );
    return accepted ?? false;
  }

  void _show(String message) {
    ScaffoldMessenger.maybeOf(_overlayContext)?.showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 6)),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_enabled) return widget.child;
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, child) {
        final active = widget.controller.dragging || _busy;
        final colors = Theme.of(context).colorScheme;
        return Stack(
          fit: StackFit.expand,
          children: [
            child!,
            if (active)
              Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: colors.primary.withValues(alpha: .12),
                      border: Border.all(color: colors.primary, width: 3),
                    ),
                    child: Center(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: colors.surface.withValues(alpha: .92),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 28,
                            vertical: 20,
                          ),
                          child: Text(
                            _busy
                                ? tr('正在导入…')
                                : tr(
                                    '松开导入配置 / 爬虫 / 模块包（.json / .py / .js / .zip）',
                                  ),
                            style: const TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
      child: widget.child,
    );
  }
}
