import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as path_lib;
import 'package:path_provider/path_provider.dart';

import '../../app_language.dart';
import '../../core_bridge.dart';
import '../../download_collections.dart';
import '../../download_export.dart';
import '../../download_merge.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../widgets/confirm_dialog.dart';

String formatBytes(int bytes) => bytes >= 1 << 30
    ? '${(bytes / (1 << 30)).toStringAsFixed(1)} GB'
    : bytes >= 1 << 20
    ? '${(bytes / (1 << 20)).toStringAsFixed(1)} MB'
    : '${(bytes / 1024).round()} KB';

void showMessage(BuildContext context, String text) =>
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

Future<bool> downloadEpisodes(
  BuildContext context,
  LocalStore store,
  DramaDetail detail,
  List<Episode> episodes,
) async {
  if (episodes.isEmpty) return false;
  final messenger = ScaffoldMessenger.of(context);
  try {
    final added = await enqueueEpisodes(
      AppScope.of(context).repository,
      store,
      detail,
      episodes,
    );
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          added == 0 ? tr('所选剧集已在下载列表中') : tr('已加入下载 {0} 集', [added]),
        ),
      ),
    );
    return true;
  } catch (error) {
    messenger.showSnackBar(SnackBar(content: Text(error.toString())));
    return false;
  }
}

Future<bool> confirmRemoval(
  BuildContext context, {
  required String title,
  required String message,
  required String action,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: Text(message),
      actions: destructiveConfirmActions(
        context,
        actionLabel: action,
        cancelLabel: tr('保留'),
      ),
    ),
  );
  return confirmed == true;
}

Future<bool> removeDownloads(
  BuildContext context,
  List<String> ids, {
  required String done,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  final result = await controlDownloadJobs(
    AppScope.of(context).repository,
    'remove',
    ids,
  );
  messenger.showSnackBar(
    SnackBar(
      content: Text(
        result.failures.isEmpty
            ? done
            : tr('{0} 集未能删除：{1}', [
                result.failures.length,
                result.failures.values.first,
              ]),
      ),
    ),
  );
  return result.failures.isEmpty;
}

class SourceTag extends StatelessWidget {
  const SourceTag(this.source, {super.key});
  final String source;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        SourceSite.byId(source).name,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          height: 1.3,
          color: colors.onSurfaceVariant,
        ),
      ),
    );
  }
}

/// 整剧批量下载结果：成功部数/新增集数/已在列表部数/
/// 逐部失败（剧名+原因）与失败剧 id（调用方保留勾选重试）。
typedef WholeDramaDownloadOutcome = ({
  int dramas,
  int episodes,
  int already,
  List<String> failures,
  Set<String> failedIds,
});

/// 列表卡无分集数据时整剧下载（302 发现批量/卡片菜单）：
/// 逐部串行取详情再全集入队（Python 站源串行口径，不并发
/// 同实例），单部失败不中断其余、逐项记失败不假成功；
/// 无集数算失败明说。画质走下载偏好（enqueueEpisodes）。
Future<WholeDramaDownloadOutcome> downloadWholeDramas(
  AppRepository repository,
  LocalStore store,
  List<Drama> dramas,
) async {
  var done = 0;
  var episodes = 0;
  var already = 0;
  final failures = <String>[];
  final failedIds = <String>{};
  for (final drama in dramas) {
    try {
      final detail = await repository.detail(drama);
      if (detail.episodes.isEmpty) {
        failures.add(tr('《{0}》无可下载剧集', [drama.title]));
        failedIds.add(drama.id);
        continue;
      }
      final added = await enqueueEpisodes(
        repository,
        store,
        detail,
        detail.episodes,
      );
      if (added == 0) {
        already++;
      } else {
        done++;
        episodes += added;
      }
    } catch (error) {
      failures.add(tr('《{0}》{1}', [drama.title, error]));
      failedIds.add(drama.id);
    }
  }
  return (
    dramas: done,
    episodes: episodes,
    already: already,
    failures: failures,
    failedIds: failedIds,
  );
}

/// 整剧下载结果文案：成功/已在列表/失败逐项（首条+计数），
/// 全失败只报失败不冒充成功。
String wholeDramaDownloadMessage(WholeDramaDownloadOutcome outcome) {
  final parts = <String>[
    if (outcome.dramas > 0)
      tr('已加入下载 {0} 部 · {1} 集', [outcome.dramas, outcome.episodes]),
    if (outcome.already > 0) tr('{0} 部已在下载列表中', [outcome.already]),
    if (outcome.failures.isNotEmpty)
      outcome.failures.length == 1
          ? tr('下载失败：{0}', [outcome.failures.first])
          : tr('{0} 部下载失败：{1} 等', [
              outcome.failures.length,
              outcome.failures.first,
            ]),
  ];
  return parts.isEmpty ? tr('没有可下载的剧') : parts.join('；');
}

/// PC 路径语义：电脑磁盘没有 TV 的存储根目录，导出默认落
/// 系统下载文件夹下的 Candy 子目录，界面报完整磁盘路径
/// （如 D:\Users\...\Downloads\Candy\剧名）。TV/手机仍走
/// MediaStore 导出到 Movies，文案与落点不动。
Future<Directory> desktopExportDir(String dramaTitle) async {
  final downloads = await getDownloadsDirectory();
  final base =
      downloads?.path ??
      path_lib.join(
        Platform.environment['USERPROFILE'] ??
            Platform.environment['HOME'] ??
            Directory.systemTemp.path,
        'Downloads',
      );
  return Directory(path_lib.join(base, 'Candy', safeFileName(dramaTitle)));
}

/// PC 导出单集：复制 mp4 到系统 Downloads/Candy/剧名，
/// 返回完整路径；删副本口径与 [exportDownload] 一致。
Future<String> exportDownloadDesktop(
  AppRepository repository,
  DownloadJob job, {
  required bool delete,
}) async {
  final plan = await repository.localPlayback(job.drama, job.episode);
  if (plan == null ||
      !plan.local ||
      plan.decryptionKey.isNotEmpty ||
      path_lib.extension(plan.url).toLowerCase() != '.mp4') {
    throw AppFailure(tr('第 {0} 集还没有处理成 mp4，暂时不能导出', [job.episode.number]));
  }
  final dir = await desktopExportDir(job.drama.title);
  await dir.create(recursive: true);
  final target = File(
    path_lib.join(
      dir.path,
      exportFileName(job.drama.title, job.episode.number, job.drama.episodes),
    ),
  );
  await File(plan.url).copy(target.path);
  if (delete) {
    final result = await controlDownloadJobs(repository, 'remove', [job.id]);
    if (result.failures.isNotEmpty) {
      throw AppFailure(
        tr('已导出，但 App 内副本未能删除：{0}', [result.failures.values.first]),
      );
    }
  }
  return target.path;
}
