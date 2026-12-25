import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as path_lib;
import 'package:path_provider/path_provider.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../../source_modules.dart';
import '../app_scope.dart';
import '../widgets/confirm_dialog.dart';
import 'module_bundle.dart';

/// 安装一个模块包字节：普通包直接装；整包（bundle）逐个拆包安装。
/// 热加载、启动恢复、本地文件导入共用这一条，闭环不分叉。
/// 返回成功个数；单包失败收集后统一报错，不中断其余。
Future<int> installModuleArchiveBytes(
  AppRepository repository,
  LocalStore store,
  Uint8List bytes, {
  required String name,
  bool Function()? canContinue,
}) async {
  // 整包（含套层文件夹/套整包）先展开成叶子模块包再逐个装；
  // 已确认整包但过大/损坏时 parse 层抛中文 FormatException，
  // 转成界面能直接显示的 AppFailure。
  final List<ModuleBundleItem> packages;
  try {
    packages = expandModulePackages(bytes, name);
  } on FormatException catch (failure) {
    throw AppFailure(failure.message);
  }
  var succeeded = 0;
  final failures = <String>[];
  for (final package in packages) {
    if (canContinue != null && !canContinue()) break;
    try {
      await _installSinglePackage(repository, store, package);
      succeeded++;
    } catch (failure) {
      failures.add('${package.name}：$failure');
    }
  }
  if (failures.isNotEmpty && succeeded == 0) {
    throw AppFailure(failures.join('；'));
  }
  return succeeded;
}

Future<void> _installSinglePackage(
  AppRepository repository,
  LocalStore store,
  ModuleBundleItem package,
) async {
  if (package.bytes.length > 8 * 1024 * 1024) {
    throw AppFailure(tr('模块包超过 8MB，已跳过'));
  }
  final temp = File(
    path_lib.join(
      (await getApplicationCacheDirectory()).path,
      'module-install-${package.name}',
    ),
  );
  await temp.writeAsBytes(package.bytes, flush: true);
  try {
    await applyModuleInstall(
      repository,
      store,
      await repository.prepareModule(file: temp.path),
    );
  } finally {
    try {
      await temp.delete();
    } catch (_) {}
  }
}

Future<String?> applyModuleInstall(
  AppRepository repository,
  LocalStore store,
  SourceModule module, {
  bool enable = true,
  String indexUrl = '',
}) async {
  final id = await repository.installModule(module.token);
  // 热加载/文件/地址装的模块也要显示：安装成功即视为已载入配置，
  // 否则变身后装完被 configLoaded 门控隐藏、无法使用或卸载。
  await store.setConfigLoaded(true);
  if (enable && !module.installed) {
    await store.setSourceEnabled(id, true);
  }
  final site = SourceSite.byId(id);
  if (site.devices && !await repository.sourceDevices(id)) {
    try {
      if (!await repository.sourceDevices(id, register: true)) {
        throw AppFailure(tr('设备注册未完成'));
      }
    } catch (failure) {
      return tr('{0} 已安装，但{1}；下次打开应用时会再次注册', [module.name, failure]);
    }
  }
  if (site.account) {
    try {
      final account = await repository.sourceAccount(id);
      if (account.guest && !account.loggedIn) {
        final result = await repository.ensureGuestSourceAccount(id);
        if (!result.loggedIn) {
          throw AppFailure(tr('游客账号注册未完成'));
        }
      }
    } catch (failure) {
      return tr('{0} 已安装，但{1}；稍后可在模块页手动登录', [module.name, failure]);
    }
  }
  return null;
}

Future<
  ({
    int succeeded,
    int failed,
    String message,
    List<String> succeededIds,
    List<String> failedIds,
  })
>
installIndexedModules(
  AppRepository repository,
  LocalStore store,
  List<ModuleIndexEntry> entries, {
  bool enable = true,
  String indexUrl = '',
  String? verb,
  bool Function()? canContinue,
}) async {
  final failures = <String>[];
  final notices = <String>[];
  final succeededIds = <String>[];
  final failedIds = <String>[];
  var succeeded = 0;
  for (final entry in entries) {
    if (canContinue != null && !canContinue()) break;
    try {
      final warning = await applyModuleInstall(
        repository,
        store,
        await repository.prepareModule(
          url: indexUrl,
          indexed: entry.id,
          bundled: entry.bundled,
        ),
        enable: enable,
      );
      succeeded++;
      succeededIds.add(entry.id);
      if (warning != null) notices.add(warning);
    } catch (failure) {
      failedIds.add(entry.id);
      failures.add(tr('{0}：{1}', [entry.name, failure]));
    }
  }
  final message = succeeded == 0 && failures.isNotEmpty
      ? tr('站源{0}失败：{1}', [verb ?? tr('安装'), failures.join(tr('；'))])
      : [
          tr('已{0} {1} 个站源', [verb ?? tr('安装'), succeeded]),
          if (failures.isNotEmpty)
            tr('{0} 个失败：{1}', [failures.length, failures.join(tr('；'))]),
          ...notices,
        ].join(tr('，'));
  return (
    succeeded: succeeded,
    failed: failures.length,
    message: message,
    succeededIds: succeededIds,
    failedIds: failedIds,
  );
}

Future<void> offerRestoredModules(
  BuildContext context,
  LocalStore store, {
  bool force = false,
}) async {
  // 锁定/非管理员时不消费清单：登录后进数据中心还能补装，
  // 清单已持久化，重启也不会丢。
  if (!store.hasRestoredModules || !store.profile.admin || store.locked) {
    return;
  }
  // 313：点过取消的模块自动提示时跳过，只提示一次；
  // 手动补装入口 force 仍可装。
  final wanted = [
    for (final id in store.restoredModules)
      if (force || !store.isModuleInstallDeclined(id)) id,
  ];
  if (wanted.isEmpty) return;
  final epoch = store.profileEpoch;
  final repository = AppScope.of(context).repository;
  final messenger = ScaffoldMessenger.of(context);
  void snack(String message) {
    if (context.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(message)));
    }
  }

  final List<ModuleIndexEntry> entries;
  final List<String> unknown;
  try {
    final installed = {
      for (final module in await repository.modules()) module.id,
    };
    final latest = <String, ModuleIndexEntry>{};
    for (final entry in (await repository.moduleIndex()).entries) {
      final current = latest[entry.id];
      if (current == null ||
          isNewerModuleVersion(entry.version, current.version)) {
        latest[entry.id] = entry;
      }
    }
    final missing = [
      for (final id in wanted)
        if (!installed.contains(id)) id,
    ];
    entries = [for (final id in missing) ?latest[id]];
    unknown = [
      for (final id in missing)
        if (!latest.containsKey(id)) id,
    ];
    // 已装好的从清单移除；未知模块保留并明确提示，不静默丢。
    // 已取消自动提示的仍留清单，手动补装入口不丢。
    store.retainRestoredModules([
      for (final entry in entries) entry.id,
      ...unknown,
      for (final id in store.restoredModules)
        if (!wanted.contains(id) && !installed.contains(id)) id,
    ]);
  } catch (failure) {
    snack(
      tr('无法读取模块仓库，备份里的 {0} 个模块未安装，清单已保留，可在「设置 › 数据中心」补装：{1}', [
        wanted.length,
        failure,
      ]),
    );
    return;
  }
  if (entries.isEmpty) {
    if (unknown.isNotEmpty) {
      snack(
        tr('备份里有 {0} 个模块不在仓库里（{1}），需要手动安装；清单已保留，可在「设置 › 数据中心」查看', [
          unknown.length,
          unknown.take(5).join('、'),
        ]),
      );
    }
    return;
  }
  if (!context.mounted ||
      !store.profile.admin ||
      store.locked ||
      store.profileEpoch != epoch) {
    return;
  }
  final accepted = await showDialog<bool>(
    context: context,
    builder: (_) => BatchInstallDialog(
      entries: entries,
      title: tr('安装备份里的模块？'),
      message: [
        tr('备份里有 {0} 个模块本机还没有安装，安装后按备份里的站源开关启用。', [entries.length]),
        if (unknown.isNotEmpty)
          tr('另有 {0} 个模块不在仓库里（{1}），需要手动安装，清单会保留。', [
            unknown.length,
            unknown.take(5).join('、'),
          ]),
        tr('现在取消也不会丢，之后可在「设置 › 数据中心 › 补装备份里的模块」再装。'),
      ].join(''),
    ),
  );
  if (accepted != true) {
    await store.declineModuleInstall([
      for (final entry in entries) entry.id,
      ...unknown,
    ]);
    // 取消保留清单并明确告知补装入口，不假装已处理完。
    snack(
      tr('已取消安装，{0} 个模块清单已保留，可在「设置 › 数据中心 › 补装备份里的模块」补装', [
        entries.length + unknown.length,
      ]),
    );
    return;
  }
  if (!context.mounted ||
      !store.profile.admin ||
      store.locked ||
      store.profileEpoch != epoch) {
    return;
  }
  messenger.showSnackBar(
    SnackBar(content: Text(tr('正在安装 {0} 个模块', [entries.length]))),
  );
  final result = await installIndexedModules(
    repository,
    store,
    entries,
    enable: false,
    canContinue: () =>
        store.profile.admin && !store.locked && store.profileEpoch == epoch,
  );
  // 只有装成功的移出清单；失败与未知模块保留，可再次补装。
  final remaining = [
    ...result.failedIds,
    for (final entry in entries)
      if (!result.succeededIds.contains(entry.id) &&
          !result.failedIds.contains(entry.id))
        entry.id,
    ...unknown,
    for (final id in store.restoredModules)
      if (!wanted.contains(id)) id,
  ];
  store.retainRestoredModules(remaining);
  if (context.mounted && store.profileEpoch == epoch) {
    snack(
      remaining.isEmpty
          ? result.message
          : tr('{0}；还有 {1} 个模块未装上，清单已保留，可在「设置 › 数据中心」补装', [
              result.message,
              remaining.length,
            ]),
    );
  }
}

class BatchInstallDialog extends StatelessWidget {
  const BatchInstallDialog({
    super.key,
    required this.entries,
    required this.title,
    required this.message,
  });
  final List<ModuleIndexEntry> entries;
  final String title;
  final String message;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final adult = entries.where((entry) => entry.adult).length;
    return AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            Text(message),
            Text(tr('各站源可访问的域名和功能，安装后可在「已安装」里查看。')),
            for (final entry in entries)
              Row(
                spacing: 8,
                children: [
                  Expanded(child: Text('${entry.name} · ${entry.version}')),
                  if (entry.adult)
                    Text(tr('限制级'), style: TextStyle(color: colors.error)),
                ],
              ),
            if (adult > 0)
              Text(
                tr('包含 {0} 个限制级站源。', [adult]),
                style: TextStyle(color: colors.error),
              ),
            Text(tr('安装失败的会跳过，完成后提示结果。')),
          ],
        ),
      ),
      actions: destructiveConfirmActions(
        context,
        actionLabel: tr('全部安装'),
        destructive: false,
      ),
    );
  }
}
