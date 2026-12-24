import 'dart:io';

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../local_store.dart';
import '../../python_spider_host.dart';
import '../app_scope.dart';
import '../users/password_dialog.dart';
import '../widgets/focus_ring.dart';
import '../widgets/group_card.dart';
import 'settings_rows.dart';
import 'storage_view.dart';

/// 清缓存结果文案：释放量与确认框「当前缓存已用」同一口径
/// ——都是原生缓存目录实测字节，确认时现测的值即清理前值，
/// 清理后再测一次作差。只有前后都测到且确实变小才报释放
/// 量；测不到或没变小就如实说已清理，不编数字。内存图片
/// 缓存一并清但不计入释放量（非磁盘占用）。
String cacheClearedMessage(int? beforeBytes, int? afterBytes) {
  if (beforeBytes == null ||
      afterBytes == null ||
      beforeBytes < 0 ||
      afterBytes < 0) {
    return tr('缓存已清理');
  }
  final freed = beforeBytes - afterBytes;
  if (freed <= 0) return tr('缓存已清理');
  return tr('缓存已清理，释放 {0}', [storageSize(freed)]);
}

class DataCard extends StatefulWidget {
  const DataCard({super.key, required this.store, required this.onCleared});
  final LocalStore store;
  final VoidCallback onCleared;

  @override
  State<DataCard> createState() => _DataCardState();
}

class _DataCardState extends State<DataCard> {
  int? _cacheBytes;
  bool _clearing = false;
  bool _loaded = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loaded) return;
    _loaded = true;
    _measure();
  }

  Future<void> _measure() async {
    final bytes = await AppScope.of(
      context,
    ).repository.cacheBytes().catchError((Object _) => -1);
    if (mounted) setState(() => _cacheBytes = bytes);
  }

  Future<int> _measureBytes() =>
      AppScope.of(context).repository.cacheBytes().catchError((Object _) => -1);

  Future<void> _clearCache() async {
    // 先确认再清：说清只清可重新下载的缓存，数据一律保留。
    // 原生 clearCache 只清缓存目录（海报/目录/榜单/模块暂存包），
    // 且缓存目录若包含数据或下载目录会直接拒绝，不会误删。
    // 确认框数字现测，不用进页时的旧值：它同时是释放量
    // 的清理前基线，前后同一口径作差。
    final bytes = await _measureBytes();
    if (!mounted) return;
    if (bytes >= 0) setState(() => _cacheBytes = bytes);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('清理缓存？')),
        content: Text(
          [
            if (bytes >= 0) tr('当前缓存已用 {0}。', [storageSize(bytes)]),
            tr(
              '将清理海报图片、目录与榜单缓存、继续观看详情缓存、模块安装包暂存等可重新下载的缓存，之后会按需重新加载。\n不会删除观看历史、收藏、追剧、已下载的视频、设置与配置、已安装模块。',
            ),
          ].join(),
        ),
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
              child: Text(tr('清理')),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _clearing = true);
    final messenger = ScaffoldMessenger.of(context);
    final repository = AppScope.of(context).repository;
    final before = bytes;
    try {
      await repository.clearCache();
      // 内存里的海报图一并清掉（含 live 图），否则清完仍占
      // 内存、显示旧图；与低内存自救同一清法。
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    } catch (failure) {
      if (mounted) {
        setState(() => _clearing = false);
        messenger.showSnackBar(SnackBar(content: Text('$failure')));
      }
      return;
    }
    final after = await _measureBytes();
    if (!mounted) return;
    setState(() {
      _clearing = false;
      _cacheBytes = after;
    });
    messenger.showSnackBar(
      SnackBar(content: Text(cacheClearedMessage(before, after))),
    );
    widget.onCleared();
  }

  Future<void> _deleteAll() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('删除全部数据？')),
        content: Text(
          tr(
            desktopPlatform
                ? '将删除所有用户、追剧、观看记录、设置、已安装模块、缓存和已下载的视频，无法恢复。已导出到下载文件夹的视频保留。完成后应用会退出。'
                : '将删除所有用户、追剧、观看记录、设置、已安装模块、缓存和已下载的视频，无法恢复。已导出到相册的视频保留。完成后应用会退出。',
          ),
        ),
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
              child: Text(tr('删除')),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final store = widget.store;
    if (store.adminProtected &&
        !await showPasswordDialog(
          context,
          title: tr('验证管理员'),
          onSubmit: store.verifyAdmin,
        )) {
      return;
    }
    if (!mounted) return;
    final repository = AppScope.of(context).repository;
    final navigator = Navigator.of(context, rootNavigator: true);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: false,
        child: AlertDialog(
          // 进度弹窗首焦停内容区，不掉 scope（296 P2）。
          content: Focus(
            autofocus: true,
            child: Row(
              spacing: 20,
              children: [
                CircularProgressIndicator(),
                Expanded(child: Text(tr('正在删除，请保持应用运行…'))),
              ],
            ),
          ),
        ),
      ),
    );
    List<String> leftover;
    try {
      leftover = await store.eraseAll(repository.deleteAllData);
    } catch (failure) {
      navigator.pop();
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$failure')));
      }
      return;
    }
    navigator.pop();
    if (leftover.isEmpty && !Platform.isIOS) {
      // 退出前优雅关 Python 子进程，不留孤儿锁文件/重建数据。
      try {
        await DesktopPythonSpiderHost.disposeAll().timeout(
          const Duration(seconds: 3),
        );
      } catch (_) {}
      exit(0);
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: Text(tr('数据已删除')),
          content: SelectableText(
            [
              if (leftover.isNotEmpty)
                tr('以下文件没能删除，请退出后手动删除：\n{0}', [leftover.join('\n')]),
              if (Platform.isIOS) tr('请从后台划掉应用后重新打开。'),
            ].join('\n\n'),
          ),
          actions: [
            if (!Platform.isIOS)
              FilledButton(
                autofocus: true,
                onPressed: () async {
                  try {
                    await DesktopPythonSpiderHost.disposeAll().timeout(
                      const Duration(seconds: 3),
                    );
                  } catch (_) {}
                  exit(0);
                },
                child: Text(tr('退出应用')),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final admin = widget.store.profile.admin;
    final bytes = _cacheBytes;
    return SettingsCard(
      children: [
        SettingsTile(
          title: tr('清理缓存'),
          subtitle: [
            if (bytes != null) tr('已用 {0}', [storageSize(bytes)]),
            tr('海报、目录、榜单和继续观看详情缓存会重新加载'),
          ].join(' · '),
          busy: _clearing,
          onTap: _clearCache,
        ),
        SettingsTile(
          title: tr('删除全部数据'),
          subtitle: admin ? tr('删除用户、记录、设置、模块、缓存和已下载的视频，完成后退出应用') : tr('需要管理员'),
          enabled: admin,
          onTap: _deleteAll,
        ),
      ],
    );
  }
}
