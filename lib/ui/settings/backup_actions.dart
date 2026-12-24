import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_build.dart';
import '../../app_language.dart';
import '../../app_updater.dart';
import '../../core_bridge.dart';
import '../../local_resources.dart';
import '../../local_store.dart';
import '../app_scope.dart';
import '../modules/module_install.dart' show offerRestoredModules;
import '../users/password_dialog.dart';
import '../widgets/focus_ring.dart';

/// 文件选择取消与无文件管理器要分开：手机/PC 主动取消就
/// 什么都不做，不能偷偷把备份写进 Download/Candy；只有
/// 选择器报错时才兜底。TV 不走选择器、直接兜底（见下），
/// 不存在取消被误判成无文件管理器的问题。
bool backupFallbackNeeded({
  required bool television,
  required bool pickerFailed,
}) => television || pickerFailed;

Future<T> _runFilePicker<T>(Future<T> Function() work) async {
  try {
    return await work();
  } on PlatformException catch (error) {
    if (error.code == 'explorer_not_found') {
      throw AppFailure(tr('当前设备没有系统文件管理器，无法选择或保存文件'));
    }
    rethrow;
  }
}

/// 兜底目录与本地资源统一（305 双目录）：TV/安卓
/// Download/Candy；PC 主目录系统 Downloads/Candy
/// （完整磁盘路径，如 C:\\Users\\...\\Downloads\\Candy，
/// 经 path_provider 认重定向的下载文件夹，不再自己拼
/// HOME 猜），旧落点文档/Candy 与更早的 HOME/Download/Candy
/// 恢复扫描时一并认，老备份不丢。三处（写/扫/报错文案）
/// 共用这一份，不再各拼各的。
Future<List<Directory>> _candyDirs() async {
  final roots = await localResourceRootPaths();
  final dirs = [for (final root in roots) Directory(root)];
  if (!Platform.isAndroid) {
    final home =
        Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
    if (home != null) {
      final legacy = Directory(
        '$home${Platform.pathSeparator}Download${Platform.pathSeparator}Candy',
      );
      if (!dirs.any((dir) => dir.path == legacy.path)) dirs.add(legacy);
    }
  }
  return dirs;
}

/// 本应用经 MediaStore 导出的备份文件名（记在偏好里）：无
/// 「全部文件访问」时目录扫不到外部文件，但自己导出的能按
/// 记录找回读取（见 _pickBackupFromCandyDir）。
const _exportedBackupsKey = 'backup.exports.v1';

String _uniqueBackupName(String fileName) {
  final now = DateTime.now();
  String two(int value) => value.toString().padLeft(2, '0');
  final stamp = '${two(now.hour)}${two(now.minute)}${two(now.second)}';
  final dot = fileName.lastIndexOf('.');
  return dot > 0
      ? '${fileName.substring(0, dot)}-$stamp${fileName.substring(dot)}'
      : '$fileName-$stamp';
}

/// 兜底写备份：安卓先走现有 MediaStore 机制（与模块包导出
/// 同一通道，无「全部文件访问」也能写进 Download/Candy，
/// 落点 Candy/modules），失败再直写 Download/Candy（已开
/// 全部文件访问时可用）；都失败抛中文说明，不静默没反应。
/// 文件名带时分秒：同日多次导出不覆盖旧备份，MediaStore
/// 同名删除逻辑也不会误删上一份。
Future<String> _writeBackupFallback(
  LocalStore store,
  String fileName,
  String content,
) async {
  final uniqueName = _uniqueBackupName(fileName);
  Object? mediaError;
  if (AppUpdater.supported) {
    try {
      final path = await AppUpdater.saveArchive(
        Uint8List.fromList(utf8.encode(content)),
        uniqueName,
      );
      if (path.isNotEmpty) {
        await _rememberExportedBackup(store, 'modules/$uniqueName');
        return path;
      }
      mediaError = tr('系统没有返回保存位置');
    } catch (error) {
      mediaError = error;
    }
  }
  final dir = (await _candyDirs()).first;
  try {
    await dir.create(recursive: true);
    var file = File('${dir.path}/$uniqueName');
    if (await file.exists()) {
      file = File('${dir.path}/${_uniqueBackupName(uniqueName)}');
    }
    await file.writeAsString(content, flush: true);
    await _rememberExportedBackup(store, file.uri.pathSegments.last);
    return file.path;
  } catch (error) {
    throw AppFailure(
      Platform.isAndroid
          ? tr(
              '备份没能写进 Download/Candy：{0}。'
              '请确认存储空间充足；电视上可开启「全部文件访问」后重试，'
              '或改用 WebDAV 同步/换机迁移',
              [mediaError ?? error],
            )
          : tr('备份没能写进 {0}：{1}。请确认磁盘空间充足，或改用 WebDAV 同步/换机迁移', [
              dir.path,
              mediaError ?? error,
            ]),
    );
  }
}

Future<void> _rememberExportedBackup(LocalStore store, String name) async {
  final names = <String>[
    name,
    for (final item
        in store.preferences.getStringList(_exportedBackupsKey) ?? const [])
      if (item != name) item,
  ].take(100).toList();
  await store.preferences.setStringList(_exportedBackupsKey, names);
}

bool _television(BuildContext context) =>
    AppScope.formFactorOf(context) == FormFactor.television;

Future<String?> exportBackupFile(BuildContext context, LocalStore store) async {
  final repository = AppScope.of(context).repository;
  final List<String> modules;
  try {
    modules = [for (final module in await repository.modules()) module.id];
  } catch (failure) {
    throw StateError(tr('无法读取已安装模块，尚未写出备份文件：{0}', [failure]));
  }
  final content = await store.exportBackup(modules: modules);
  final fileName =
      '$appSlug-backup-${DateTime.now().toIso8601String().substring(0, 10)}.json';
  // TV 常无系统文件管理器、遥控选文件也难用：不走选择器，
  // 直接经 MediaStore 写 Download/Candy 并报路径。这样 TV
  // 上不存在「选择器取消却偷偷写文件」的歧义——点了导出
  // 就是要写；手机/PC 走选择器，主动取消什么都不写。
  if (context.mounted && _television(context)) {
    final path = await _writeBackupFallback(store, fileName, content);
    return tr('备份已保存：{0}（未加密，含观看与搜索历史，请妥善保管）', [path]);
  }
  Uri? saved;
  var pickerFailed = false;
  try {
    saved = await _runFilePicker(
      () => FilePicker.saveFile(
        fileName: fileName,
        bytes: Uint8List.fromList(utf8.encode(content)),
        mimeType: 'application/json',
      ),
    );
  } catch (_) {
    pickerFailed = true;
  }
  if (saved != null) {
    return tr('备份已保存：{0}（未加密，含观看与搜索历史，请妥善保管）', [saved]);
  }
  if (!context.mounted ||
      !backupFallbackNeeded(television: false, pickerFailed: pickerFailed)) {
    return null; // 手机/PC 主动取消：不写文件、不弹提示。
  }
  final path = await _writeBackupFallback(store, fileName, content);
  return tr('备份已保存：{0}（未加密，含观看与搜索历史，请妥善保管）', [path]);
}

Future<String?> _pickBackup(BuildContext context, LocalStore store) async {
  // TV 不走系统选择器（常缺失且遥控难用），直接扫
  // Download/Candy 让遥控选，取消就是取消、不误判。
  if (context.mounted && _television(context)) {
    return _pickBackupFromCandyDir(context, store);
  }
  PlatformFile? file;
  var pickerFailed = false;
  try {
    file = await _runFilePicker(
      () => FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: ['json'],
      ),
    );
  } catch (_) {
    pickerFailed = true;
  }
  if (file == null) {
    if (!context.mounted ||
        !backupFallbackNeeded(television: false, pickerFailed: pickerFailed)) {
      return null; // 手机/PC 主动取消：不弹目录、不报错。
    }
    // 选择器报错（无文件管理器等）：扫 Download/Candy 兜底。
    return _pickBackupFromCandyDir(context, store);
  }
  final size = await file.length();
  if (size == null || size > 16 * 1024 * 1024) {
    throw FormatException(tr('备份文件过大或无法读取'));
  }
  return utf8.decode(await file.readAsBytes());
}

Future<String?> restoreBackupFile(
  BuildContext context,
  LocalStore store,
) async {
  final content = await _pickBackup(context, store);
  if (content == null || !context.mounted) return null;
  final data = store.validateBackup(content);
  if (!context.mounted) return null;
  final modules = (data['modules'] as List?)?.length ?? 0;
  final accepted = await _confirm(
    context,
    title: tr('恢复备份？'),
    message: [
      modules > 0
          ? tr('包含 {0} 个用户、{1} 个模块。', [
              (data['profiles'] as List).length,
              modules,
            ])
          : tr('包含 {0} 个用户。', [(data['profiles'] as List).length]),
      tr('将替换本机的用户、追剧、观看记录、听歌记录、偏好设置和站源开关；已下载视频保留，本机显示形态不变。'),
      tr('备份未加密，含观看与搜索历史，请确认来源可信。'),
      modules > 0
          ? tr('恢复后使用备份内的管理员密码登录，并可选择安装本机缺少的模块。')
          : tr('恢复后使用备份内的管理员密码登录。'),
    ].join(),
    action: tr('恢复'),
  );
  if (accepted != true || !context.mounted) return null;
  final navigator = Navigator.of(context);
  await store.importBackup(content, preserveDisplayMode: true);
  // 恢复后当场询问安装备份里的模块：只 pop 回首页的话清单
  // 留在内存里，重启就丢，用户以为恢复完模块会自动回来。
  if (context.mounted) {
    await offerRestoredModules(context, store);
  }
  navigator.popUntil((route) => route.isFirst);
  return null;
}

Future<String?> recoverBackupFile(
  BuildContext context,
  LocalStore store,
) async {
  final content = await _pickBackup(context, store);
  if (content == null || !context.mounted) return null;
  final isRecovery = LocalStore.isRecoveryData(content);
  if (!isRecovery) store.validateBackup(content);
  final accepted = await _confirm(
    context,
    title: tr('从备份恢复用户与记录？'),
    message: isRecovery
        ? tr(
            '这是「导出原始配置」生成的文件，可在此直接恢复（需管理员密码），'
            '不是普通备份：将替换损坏的用户配置与记录，已下载视频保留，本机显示形态不变。'
            '原始配置未加密，含历史与搜索记录，请确认来源可信。',
          )
        : tr(
            '将使用这份备份替换损坏的用户配置、追剧、观看记录、听歌记录和偏好设置；'
            '已下载视频保留，本机显示形态不变。备份未加密，含观看与搜索历史，请确认来源可信。',
          ),
    action: tr('继续恢复'),
  );
  if (accepted != true || !context.mounted) return null;
  await showPasswordDialog(
    context,
    title: tr('验证管理员'),
    helper: tr('原配置或备份中的管理员密码'),
    onSubmit: (pin) => store.recoverBackup(content, pin: pin),
  );
  if (context.mounted) {
    await offerRestoredModules(context, store);
  }
  return null;
}

Future<String?> exportRecoveryFile(
  BuildContext context,
  LocalStore store,
) async {
  final content = await store.exportRecoveryData();
  if (context.mounted && _television(context)) {
    final path = await _writeBackupFallback(
      store,
      '$appSlug-recovery.json',
      content,
    );
    return tr('原始配置已保存：{0}（未加密；可在损坏恢复入口选它直接恢复，需管理员密码）', [path]);
  }
  Uri? saved;
  var pickerFailed = false;
  try {
    saved = await _runFilePicker(
      () => FilePicker.saveFile(
        fileName: '$appSlug-recovery.json',
        bytes: Uint8List.fromList(utf8.encode(content)),
        mimeType: 'application/json',
      ),
    );
  } catch (_) {
    pickerFailed = true;
  }
  if (saved != null) {
    return tr('原始配置已保存：{0}（未加密；可在损坏恢复入口选它直接恢复，需管理员密码）', [saved]);
  }
  if (!context.mounted ||
      !backupFallbackNeeded(television: false, pickerFailed: pickerFailed)) {
    return null;
  }
  final path = await _writeBackupFallback(
    store,
    '$appSlug-recovery.json',
    content,
  );
  return tr('原始配置已保存：{0}（未加密；可在损坏恢复入口选它直接恢复，需管理员密码）', [path]);
}

Future<bool?> _confirm(
  BuildContext context, {
  required String title,
  required String message,
  required String action,
}) => showDialog<bool>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(title),
    content: Text(message),
    actions: [
      FocusRing(
        radius: 20,
        child: FilledButton(
          autofocus: true,
          onPressed: () => Navigator.pop(context, false),
          child: Text(tr('取消')),
        ),
      ),
      FocusRing(
        radius: 20,
        child: TextButton(
          style: TextButton.styleFrom(
            foregroundColor: Theme.of(context).colorScheme.error,
          ),
          onPressed: () => Navigator.pop(context, true),
          child: Text(action),
        ),
      ),
    ],
  ),
);

class _BackupCandidate {
  const _BackupCandidate({
    required this.name,
    required this.location,
    this.modified,
    this.recorded = false,
  });
  final String name;
  final String location;
  final DateTime? modified;

  /// 本应用经 MediaStore 导出的（目录扫不到时按记录找回）。
  final bool recorded;
}

/// 扫 Download/Candy（根目录 + modules 子目录）里的备份包
/// 让遥控选。无「全部文件访问」时直接扫目录会失败/为空：
/// 本应用自己经 MediaStore 导出的备份按偏好记录补进列表，
/// 读取走现有原生通道（与模块包同一 readModuleArchive）。
/// 外部拷入的 json 在无权限时系统不让读，明确说明而不是
/// 假装目录里没有备份。
Future<String?> _pickBackupFromCandyDir(
  BuildContext context,
  LocalStore store,
) async {
  final dirs = await _candyDirs();
  final dir = dirs.first;
  final candidates = <String, _BackupCandidate>{};
  Object? scanError;
  for (final folder in [
    for (final candidate in dirs) ...[
      candidate,
      Directory('${candidate.path}/modules'),
    ],
  ]) {
    try {
      if (!await folder.exists()) continue;
      await for (final entity in folder.list()) {
        if (entity is File && entity.path.toLowerCase().endsWith('.json')) {
          final name = entity.uri.pathSegments.last;
          candidates[entity.path] = _BackupCandidate(
            name: name,
            location: entity.path,
            modified: entity.statSync().modified,
          );
        }
      }
    } catch (error) {
      scanError = error;
    }
  }
  for (final relative
      in store.preferences.getStringList(_exportedBackupsKey) ?? const []) {
    final location = '${dir.path}/$relative';
    candidates.putIfAbsent(
      location,
      () => _BackupCandidate(
        name: relative.split('/').last,
        location: location,
        recorded: true,
      ),
    );
  }
  final files = candidates.values.toList();
  // 备份包排前面（目录里还有配置 json 时不让遥控逐个找），
  // 同类按修改时间新到旧（记录找回的无时间，排同类后面）。
  int rank(_BackupCandidate file) =>
      file.name.toLowerCase().contains('backup') ||
          file.name.toLowerCase().contains('recovery')
      ? 0
      : 1;
  files.sort((a, b) {
    final byRank = rank(a).compareTo(rank(b));
    if (byRank != 0) return byRank;
    final left = a.modified, right = b.modified;
    if (left != null && right != null) return right.compareTo(left);
    if (left != null) return -1;
    if (right != null) return 1;
    return a.name.compareTo(b.name);
  });
  if (!context.mounted) return null;
  if (files.isEmpty) {
    throw AppFailure(
      scanError == null
          ? Platform.isAndroid
                ? tr('没找到备份包：先点「导出备份」生成，或把备份 json 放到 Download/Candy 再恢复')
                : tr('没找到备份包：先点「导出备份」生成，或把备份 json 放到 {0} 再恢复', [dir.path])
          : Platform.isAndroid
          ? tr(
              '读不到 Download/Candy（{0}）：无「全部文件访问」时只能恢复本应用导出的备份；'
              '外部拷入的备份请开启全部文件访问，或改用 WebDAV 同步/换机迁移',
              [scanError],
            )
          : tr('读不到 {0}（{1}）：请确认文件夹可访问，或改用 WebDAV 同步/换机迁移', [
              dir.path,
              scanError,
            ]),
    );
  }
  final picked = await showDialog<_BackupCandidate>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(tr('选择备份包')),
      content: SizedBox(
        width: 480,
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final file in files.take(100))
              FocusRing(
                radius: 12,
                child: ListTile(
                  autofocus: file == files.first,
                  title: Text(file.name),
                  subtitle: Text(file.location),
                  onTap: () => Navigator.pop(context, file),
                ),
              ),
          ],
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr('取消')),
          ),
        ),
      ],
    ),
  );
  if (picked == null) return null;
  return _readBackupCandidate(picked);
}

Future<String> _readBackupCandidate(_BackupCandidate candidate) async {
  Object? directError;
  try {
    final file = File(candidate.location);
    if (await file.length() > 16 * 1024 * 1024) {
      throw FormatException(tr('备份文件过大或无法读取'));
    }
    return await file.readAsString();
  } on FormatException {
    rethrow;
  } catch (error) {
    directError = error;
  }
  // 无全部文件访问时路径直读可能被系统拒：走现有原生通道
  // 按位置读（本应用 MediaStore 写出的条目可读）。
  if (Platform.isAndroid) {
    try {
      final data = await const MethodChannel('duanju/updater')
          .invokeMethod<String>('readModuleArchive', {
            'location': candidate.location,
          });
      if (data != null && data.isNotEmpty) {
        final bytes = base64Decode(data);
        if (bytes.length > 16 * 1024 * 1024) {
          throw FormatException(tr('备份文件过大或无法读取'));
        }
        return utf8.decode(bytes);
      }
    } on FormatException {
      rethrow;
    } catch (_) {}
  }
  throw AppFailure(
    tr(
      '读不到这个备份包（{0}）：无「全部文件访问」时只能恢复本应用导出的备份，'
      '外部拷入的请开启全部文件访问后重试，或改用 WebDAV 同步/换机迁移',
      [directError],
    ),
  );
}
