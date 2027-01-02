import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../announcement.dart';
import '../../app_build.dart';
import '../../app_device.dart';
import '../../app_language.dart';
import '../../app_restart.dart';
import '../../app_update.dart';
import '../../app_updater.dart';
import '../../content_translation.dart';
import '../../core_bridge.dart';
import '../../crash_reporter.dart';
import '../../download_preferences.dart';
import '../../follow_notifications.dart';
import '../../boss_key.dart';
import '../../local_store.dart';
import '../../media_controls.dart';
import '../../models.dart';
import '../../playback_preferences.dart';
import '../../playback_skip.dart';
import '../../python_spider_host.dart';
import '../../resource_settings.dart';
import '../../resource_settings_editor.dart';
import '../../window_on_top.dart';
import '../app_scope.dart';
import '../player/custom_speed_slider.dart';
import '../player/danmaku_settings.dart';
import '../modules/module_hotload.dart';
import '../../listen/listen_page.dart';
import '../../remote/scan_push_page.dart';
import '../../reserve/reserve_page.dart';
import '../../stats/watch_stats_page.dart';
import '../modules/modules_page.dart';
import '../music/music_page.dart';
import '../player/direct_play_page.dart';
import '../shell/app_shell.dart' show openPage;
import '../update_prompt.dart';
import '../users/users_view.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../v3/v3_tokens.dart';
import '../widgets/group_card.dart';
import 'appearance_settings.dart';
import 'backup_actions.dart';
import 'diagnostics_view.dart';
import 'mihomo_settings.dart';
import 'settings_rows.dart';
import 'player_bindings_settings.dart';
import 'storage_view.dart';
import 'lan_merge_card.dart';
import 'sync_settings.dart';

/// 分组按使用频率分两层（309 Jordan 拍板）：常用组前置
/// （播放/外观/模块/数据中心/下载/弹幕/用户），低频与危险
/// 组（存储/网络与代理/控制/高级/关于）收进「高级设置」
/// 折叠，默认折叠、展开后逐组可达，搜索与深链直达时自动
/// 展开，不留死路。枚举顺序即分组列顺序；枚举名保留旧名
/// （backup 即数据中心），深链与既有引用不断。只留新版界面。
enum SettingsGroup {
  playback('播放', Icons.play_arrow_rounded, Color(0xFFFF375F)),
  appearance('外观', Icons.palette_rounded, Color(0xFFFF9500)),
  // 模块入口常显（307 起进设置侧栏），内容显隐仍按定版：
  // 未开启模块功能时只露已安装，开启方法在组内明示。
  modules('模块', Icons.extension_rounded, Color(0xFF6366F1)),
  // 数据中心（309）：备份导出/恢复、WebDAV 自动同步、
  // 6 位换机码、扫码推送合成一页一个入口，功能不删只整合。
  backup('数据中心', Icons.backup_rounded, Color(0xFFBF5AF2)),
  download('下载', Icons.download_rounded, Color(0xFF0A84FF)),
  danmaku('弹幕', Icons.subtitles_rounded, Color(0xFF64D2FF)),
  users('用户', Icons.manage_accounts_rounded, Color(0xFFFF6482)),
  // 以下为高级折叠层：默认折叠在「高级设置」展开行之后。
  storage('存储', Icons.folder_rounded, Color(0xFFFFD60A)),
  proxy('网络与代理', Icons.language_rounded, Color(0xFF64D2FF)),
  bindings('控制', Icons.keyboard_rounded, Color(0xFF5E5CE6)),
  advanced('高级', Icons.tune_rounded, Color(0xFF8E8E93)),
  about('关于', Icons.info_rounded, Color(0xFF8E8E93));

  const SettingsGroup(this._label, this.icon, this.color);
  final String _label;
  String get label => tr(_label);
  final IconData icon;

  /// 分组彩色圆图标色（手机列表与分栏左栏共用）。
  final Color color;

  /// 是否在高级折叠层（默认折叠，见设置页展开行）。
  bool get advancedTier => switch (this) {
    storage || proxy || bindings || advanced || about => true,
    _ => false,
  };

  bool visibleFor({required bool television}) => switch (this) {
    bindings => desktopPlatform && !television,
    _ => true,
  };
}

/// 设置搜索索引：标题 + 常用别名 -> 所在分组。点结果直达分组，
/// 解决「设置错了不知道在哪改」。新增设置项时在这里补一行。
typedef SettingsSearchEntry = ({
  String title,
  String keywords,
  SettingsGroup group,
});

List<SettingsSearchEntry> get settingsSearchIndex => [
  (title: tr('默认倍速'), keywords: '倍速 速度 speed', group: SettingsGroup.playback),
  (title: tr('默认画质'), keywords: '画质 清晰度 分辨率', group: SettingsGroup.playback),
  (title: tr('播放失败时'), keywords: '换线 换站 失败 自动', group: SettingsGroup.playback),
  (title: tr('自动播放下一集'), keywords: '连播 下一集', group: SettingsGroup.playback),
  (title: tr('看完自动推荐'), keywords: '推荐 无限流 看完', group: SettingsGroup.playback),
  (
    title: tr('预加载接下来 5 集'),
    keywords: '预载 缓冲 卡顿 滚动 窗口',
    group: SettingsGroup.playback,
  ),
  (title: tr('片头跳过'), keywords: '片头 片尾 跳过', group: SettingsGroup.playback),
  (
    title: tr('播放内核'),
    keywords: '内核 exoplayer mpv 解码 黑屏 没画面',
    group: SettingsGroup.playback,
  ),
  (title: tr('解码方式'), keywords: '解码 硬解 软解 黑屏', group: SettingsGroup.playback),
  (
    title: tr('60帧补帧'),
    keywords: '补帧 插帧 60帧 流畅 mpv',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('画质增强'),
    keywords: '画质 增强 锐化 缩放 去色带 mpv',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('听书模式'),
    keywords: '听书 后台 听剧 锁屏 返回 详情 退出播放 继续播放 小窗 画中画',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('点开剧集直接播放（不进入详情页）'),
    keywords: '详情页 全季 相关季 直接播放 跳过详情 directPlay',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('语言'),
    keywords: '语言 中文 英文 language',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('界面模式'),
    keywords: '电视 手机 平板 窗口 模式',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('旧 PC 形态'),
    keywords: '电脑 PC 旧版 宽侧栏 电视版式 窗口 legacy',
    group: SettingsGroup.appearance,
  ),
  (title: tr('模糊封面'), keywords: '模糊 封面 眼睛 隐私', group: SettingsGroup.appearance),
  (
    title: tr('TV 详情背景虚化'),
    keywords: '电视 详情 背景 虚化 模糊 滑杆',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('TMDB 每周趋势'),
    keywords: 'tmdb 趋势 评分 key',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('显示弹幕'),
    keywords: '弹幕 字号 颜色 屏蔽词 透明度',
    group: SettingsGroup.danmaku,
  ),
  (
    title: tr('同时下载数量'),
    keywords: '下载 并发 数量 导出 vip',
    group: SettingsGroup.download,
  ),
  (
    title: tr('清理缓存'),
    keywords: '缓存 存储 目录 删除全部数据 空间',
    group: SettingsGroup.storage,
  ),
  (title: tr('代理地址'), keywords: '代理 proxy 连接方式 网络', group: SettingsGroup.proxy),
  (
    title: tr('代理内核 mihomo'),
    keywords: 'mihomo clash 内核 订阅 节点 测速 代理 proxy',
    group: SettingsGroup.proxy,
  ),
  (
    title: tr('老板键'),
    keywords: '老板键 键位 快捷键 小窗贴边',
    group: SettingsGroup.bindings,
  ),
  (
    title: tr('快捷键'),
    keywords: '快捷键 键位 全屏 倍速 弹幕 搜索 返回 Ctrl F Esc 最大化 还原',
    group: SettingsGroup.bindings,
  ),
  (
    title: tr('最大化 / 向下还原'),
    keywords: '最大化 还原 窗口 快捷键',
    group: SettingsGroup.bindings,
  ),
  (
    title: tr('启用窗口最大化快捷键'),
    keywords: '最大化 还原 窗口 快捷键 开关',
    group: SettingsGroup.bindings,
  ),
  (title: tr('追剧更新提醒'), keywords: '通知 提醒 追剧 新集 新季', group: SettingsGroup.about),
  (
    title: tr('诊断'),
    keywords: '诊断 日志 崩溃 闪退 播放诊断 diagnostic log crash',
    group: SettingsGroup.about,
  ),
  // 数据中心整合入口（309）：旧习惯搜「备份」同样直达本组，
  // 备份/同步/换机/扫码四件事一页齐，不再分散找入口。
  (
    title: tr('数据中心'),
    keywords: '数据中心 备份 同步 换机 扫码推送 迁移 还原',
    group: SettingsGroup.backup,
  ),
  (
    title: tr('导出与恢复备份'),
    keywords: '备份 导出 恢复 导入 还原 数据中心',
    group: SettingsGroup.backup,
  ),
  (
    title: tr('WebDAV 云同步'),
    keywords: '同步 webdav 坚果云 云端 自动同步 冲突 数据中心',
    group: SettingsGroup.backup,
  ),
  (
    title: tr('换机迁移'),
    keywords: '换机 迁移 配对码 新设备 转移 数据中心 同步码',
    group: SettingsGroup.backup,
  ),
  (
    title: tr('下载目录'),
    keywords: '下载目录 存储位置 迁移目录 空间',
    group: SettingsGroup.storage,
  ),
  (
    title: tr('删除全部数据'),
    keywords: '删除全部 清空 抹掉 注销数据',
    group: SettingsGroup.storage,
  ),
  (
    title: tr('用户与密码'),
    keywords: '用户 账号 密码 管理员 访客 权限 锁定',
    group: SettingsGroup.users,
  ),
  (
    title: tr('翻译站源内容'),
    keywords: '翻译 语言模型 字幕',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('重置设置'),
    keywords: '重置 恢复默认 还原 设置错了',
    group: SettingsGroup.advanced,
  ),
  // 以下与各分组实际设置项一一对应，新增设置项时同步补索引，
  // 避免搜得到分组却找不到项、或项在却搜不到。
  (title: tr('长按倍速'), keywords: '长按 倍速 按住', group: SettingsGroup.playback),
  (title: tr('音量增强'), keywords: '音量 声音 200% 破音', group: SettingsGroup.playback),
  (title: tr('片尾跳过'), keywords: '片尾 跳过 自动下一集', group: SettingsGroup.playback),
  (
    title: tr('本地 / 网址播放'),
    keywords: '本地文件 网址直链 m3u8 mp4',
    group: SettingsGroup.playback,
  ),
  (title: tr('预开下一集'), keywords: '预开 预载 下一集', group: SettingsGroup.playback),
  (
    title: tr('过滤 HLS 插播广告'),
    keywords: '广告 hls 插播 过滤',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('横屏视频也使用竖屏样式'),
    keywords: '横屏 竖屏 样式',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('双击快退/快进'),
    keywords: '双击 快退 快进 手势',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('滑动调节亮度/音量'),
    keywords: '滑动 亮度 音量 手势',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('上下滑动切换剧集'),
    keywords: '滑动 切换剧集 手势',
    group: SettingsGroup.playback,
  ),
  (title: tr('全屏显示时间'), keywords: '全屏 时间 时钟', group: SettingsGroup.playback),
  (title: tr('全屏显示网速'), keywords: '全屏 网速 速度', group: SettingsGroup.playback),
  (title: tr('窗口置顶'), keywords: '置顶 窗口 小窗', group: SettingsGroup.playback),
  (
    title: tr('播放中置顶'),
    keywords: '置顶 播放 窗口 暂停',
    group: SettingsGroup.playback,
  ),
  // 纯黑深色/跟随系统取色现行界面无开关、不生效，不进索引
  // 免得搜得到却找不到（幽灵设置）；纯黑旧键已在 local_store
  // 启动迁移清掉，也不要为凑索引接通纯黑。
  (
    title: tr('发现页显示横幅卡片'),
    keywords: '发现页 横幅 hero',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('在主页导航显示历史'),
    keywords: '主页 导航 历史 观看记录',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('搜索用字母键盘'),
    keywords: '键盘 拼音 字母 搜索',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('默认包含 VIP 集'),
    keywords: 'vip 下载 会员集',
    group: SettingsGroup.download,
  ),
  (title: tr('下载时同时缓存弹幕'), keywords: '下载 弹幕 缓存', group: SettingsGroup.download),
  (
    title: tr('按站源分类保存'),
    keywords: '下载 分类 站源 目录',
    group: SettingsGroup.download,
  ),
  (title: tr('下载完成后自动导出'), keywords: '下载 导出 自动', group: SettingsGroup.download),
  (title: tr('连接方式'), keywords: '连接 代理 直连 自动 网络', group: SettingsGroup.proxy),
  (title: tr('检查更新'), keywords: '更新 版本 升级', group: SettingsGroup.about),
  (title: tr('公告'), keywords: '公告 通知 免费', group: SettingsGroup.about),
  (title: tr('启动时检查更新'), keywords: '更新 启动 提示 版本', group: SettingsGroup.about),
  (title: tr('忽略此版本'), keywords: '忽略 更新 版本 不再提醒', group: SettingsGroup.about),
  (title: tr('红果模块自动更新'), keywords: '红果 模块 更新 热更新', group: SettingsGroup.about),
  (
    title: tr('模块管理'),
    keywords: '模块 站源 接口 仓库 热加载 py js 爬虫 安装 卸载',
    group: SettingsGroup.modules,
  ),
  // 308「我的」并入设置：原瓷砖入口逐项进索引，搜得到直达组内行。
  (
    title: tr('听歌'),
    keywords: '听歌 音乐 落雪 音源 歌单 歌词',
    group: SettingsGroup.playback,
  ),
  (title: tr('听剧'), keywords: '听剧 只留声音 后台继续', group: SettingsGroup.playback),
  (
    title: tr('扫码推送'),
    keywords: '扫码 推送 二维码 配置 记录 脚本 同步 数据中心',
    group: SettingsGroup.backup,
  ),
  (title: tr('预约'), keywords: '预约 下一季 更新提醒 新季', group: SettingsGroup.about),
  (
    title: tr('观看统计'),
    keywords: '观看统计 时长 统计 偏爱 日历',
    group: SettingsGroup.advanced,
  ),
  (
    title: tr('切换用户'),
    keywords: '我的 切换用户 管理员 普通用户 访客 账号',
    group: SettingsGroup.users,
  ),
  (title: tr('崩溃上报'), keywords: '崩溃 上报 闪退 堆栈', group: SettingsGroup.about),
  (
    title: tr('兼容渲染模式'),
    keywords: '渲染 impeller skia 没画面 黑屏',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('在主页显示模糊封面按钮'),
    keywords: '模糊封面 眼睛 按钮 主页',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('模糊所有界面的封面'),
    keywords: '模糊封面 全部界面 隐私',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('开屏自动模糊封面'),
    keywords: '开屏 自动 模糊封面',
    group: SettingsGroup.appearance,
  ),
  (title: tr('启用老板键'), keywords: '老板键 开关 快捷键', group: SettingsGroup.bindings),
  (title: tr('小窗贴边隐藏'), keywords: '小窗 贴边 隐藏 边缘', group: SettingsGroup.bindings),
  (title: tr('贴边自动暂停'), keywords: '贴边 自动暂停 小窗', group: SettingsGroup.bindings),
  (
    title: tr('字号'),
    keywords: '弹幕 字号 大小 透明度 描边 阴影 滚动速度',
    group: SettingsGroup.danmaku,
  ),
  (title: tr('崩溃记录'), keywords: '崩溃 闪退 记录 日志', group: SettingsGroup.about),
  (
    title: tr('竖屏自动隐藏播控'),
    keywords: '竖屏 播控 自动隐藏 状态栏',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('状态栏跟随播控隐藏'),
    keywords: '状态栏 播控 隐藏',
    group: SettingsGroup.playback,
  ),
  (title: tr('横屏底部进度线'), keywords: '横屏 进度线 底部', group: SettingsGroup.playback),
  (
    title: tr('离开应用时自动小窗'),
    keywords: '离开应用 自动小窗 画中画',
    group: SettingsGroup.playback,
  ),
  (title: tr('小窗置顶'), keywords: '小窗 置顶', group: SettingsGroup.playback),
  (
    title: tr('自动导出后删除 App 内副本'),
    keywords: '下载 导出 删除副本 自动',
    group: SettingsGroup.download,
  ),
  (
    title: tr('手动导出后删除 App 内副本'),
    keywords: '下载 导出 删除副本 手动',
    group: SettingsGroup.download,
  ),
  (title: tr('无痕浏览'), keywords: '无痕 隐私 不记录', group: SettingsGroup.users),
  (title: tr('启动时需要登录'), keywords: '启动 登录 密码 用户', group: SettingsGroup.users),
  (title: tr('锁定当前用户'), keywords: '锁定 用户 密码', group: SettingsGroup.users),
];

/// 搜索结果的平台/形态过滤：索引是全平台一份，但不少设置项
/// 只在特定平台或形态下渲染（如窗口置顶仅桌面、字母键盘仅
/// TV），不过滤就会搜得到、点进去却找不到。按标题与索引原文
/// tr() 比对（语言切换后两边同译，仍一致）；未列出的恒可见。
/// 调用方（设置页搜索）与分组 visibleFor 一起用。
bool settingsSearchEntryVisible(
  SettingsSearchEntry entry, {
  required bool television,
  // PC 照 TV 版式：六入口历史独立侧栏、播放走 TV 骨架，
  // 历史导航/竖屏样式/直达播放三项不渲染也不搜出。
  bool pcTvLayout = false,
  // 测试注入：englishActive 是全局语言态、翻译可用性走
  // dart:io 平台判据，测试宿主上凑不齐真值组合。生产不传。
  bool? englishActiveOverride,
  bool? translationSupportedOverride,
  // 以下为运行时状态幽灵项（310）：对应行条件渲染，搜索
  // 结果必须同条件过滤，否则搜得到点进去找不到。生产由
  // 设置页传真值；不传时按「未知」保守处理（见各分支）。
  bool? androidExoEngine,
  bool? platformIsIosOverride,
  bool? platformIsAndroidOverride,
  String? proxyMode,
  bool? canDownload,
  bool? profileProtected,
}) {
  final title = entry.title;
  bool matches(String source) => title == tr(source);
  // 翻译站源内容：外观组仅英文界面且本机支持端侧翻译
  // （Android/iOS）时渲染，条件与 appearance_settings 一致。
  if (matches('翻译站源内容')) {
    return (englishActiveOverride ?? englishActive) &&
        (translationSupportedOverride ?? ContentTranslation.supported);
  }
  // 听书模式：播放组卡片条件 backgroundToggleSupported || !television
  // （见 _playback 听剧与后台卡）；Windows/Linux 切 TV 形态时
  // 卡片不渲染，搜索也不能露。Android/iOS/macOS 后台切换
  // 可用，TV 形态照样有开关。
  if (matches('听书模式')) {
    return MediaControls.backgroundToggleSupported || !television;
  }
  // 桌面专属（窗口置顶卡 Win/Mac/Linux 都渲染，TV 形态的
  // 桌面窗口同样有，不按 television 挡；小窗置顶仅 Windows）。
  if (matches('窗口置顶')) return desktopPlatform;
  if (matches('播放中置顶')) return desktopPlatform;
  if (matches('小窗置顶')) return Platform.isWindows;
  // 控制组：分组本身桌面非 TV 才可见，组内再分平台。
  if (matches('快捷键')) return desktopPlatform && !television;
  if (matches('老板键') || matches('启用老板键')) {
    return (Platform.isWindows || Platform.isMacOS) && !television;
  }
  if (matches('最大化 / 向下还原') || matches('启用窗口最大化快捷键')) {
    return (Platform.isWindows || Platform.isMacOS) && !television;
  }
  if (matches('小窗贴边隐藏') || matches('贴边自动暂停')) {
    return Platform.isWindows && !television;
  }
  // 旧 PC 形态开关仅窗口形态渲染：桌面非 TV 才搜得到，
  // 手机/平板/电视搜到也找不到控件。
  if (matches('旧 PC 形态')) return desktopPlatform && !television;
  // TV 专属（外观组电视分支）。
  if (matches('搜索用字母键盘') || matches('TV 详情背景虚化')) return television;
  // 非 TV 专属：外观组模糊封面/历史导航四项（+泛称「模糊封面」
  // 入口指向同一批控件），以及播放组竖屏样式/直达播放两项。
  if (matches('在主页导航显示历史') ||
      matches('横屏视频也使用竖屏样式') ||
      matches('点开剧集直接播放（不进入详情页）')) {
    return !television && !pcTvLayout;
  }
  if (matches('在主页显示模糊封面按钮') ||
      matches('模糊所有界面的封面') ||
      matches('开屏自动模糊封面') ||
      matches('模糊封面')) {
    return !television;
  }
  // 安卓专属：播放内核/兼容渲染，以及下载导出整卡三项。
  if (matches('播放内核') ||
      matches('兼容渲染模式') ||
      matches('下载完成后自动导出') ||
      matches('自动导出后删除 App 内副本') ||
      matches('手动导出后删除 App 内副本')) {
    return Platform.isAndroid;
  }
  // 移动非 TV 专属：手势组与离开应用自动小窗（画中画）。
  if (matches('离开应用时自动小窗') ||
      matches('双击快退/快进') ||
      matches('滑动调节亮度/音量') ||
      matches('上下滑动切换剧集') ||
      matches('竖屏自动隐藏播控') ||
      matches('状态栏跟随播控隐藏') ||
      matches('横屏底部进度线')) {
    return (Platform.isAndroid || Platform.isIOS) && !television;
  }
  // 预开下一集：iOS 不渲染；Android 选 ExoPlayer 时不渲染
  // （standby 播放器只在 mpv 路径，见 _playback 条件）。
  if (matches('预开下一集')) {
    return !(platformIsIosOverride ?? Platform.isIOS) &&
        !((platformIsAndroidOverride ?? Platform.isAndroid) &&
            (androidExoEngine ?? false));
  }
  // 代理地址行只在连接方式=手动时渲染；非手动搜「代理」
  // 仍有「连接方式」结果可达，不留幽灵行。
  if (matches('代理地址')) return proxyMode == 'manual';
  // 下载目录只在有下载权限时渲染（StorageView 条件）；
  // 清理缓存/删除全部数据恒渲染，不在此过滤。
  if (matches('下载目录')) return canDownload ?? true;
  // 锁定当前用户只在当前用户设了密码时渲染（UsersView 条件）。
  if (matches('锁定当前用户')) return profileProtected ?? false;
  return true;
}

typedef OpenSubpage = void Function(String title, WidgetBuilder body);

String get adminOnly => tr('需要管理员');
String get _noDownload => tr('当前用户没有下载权限');
Map<String, String> get _proxyModes => {
  'auto': tr('自动'),
  'direct': tr('直连'),
  'manual': tr('手动代理'),
  'mihomo': tr('mihomo 内核'),
};
Map<String, String> get _sourceProxyModes => {
  'follow': tr('跟随全局'),
  ..._proxyModes,
};
const _counts = {1: '1', 2: '2', 3: '3', 4: '4', 5: '5', 6: '6'};
Map<int, String> _skipOptions(int current) => {
  for (final seconds in {...skipPresetSeconds, current}.toList()..sort())
    seconds: seconds == 0 ? tr('关闭') : tr('{0} 秒', [seconds]),
};
Map<AndroidPlayerEngine, String> get _androidEngines => {
  AndroidPlayerEngine.exoplayer: tr('ExoPlayer（默认）'),
  AndroidPlayerEngine.mpv: tr('mpv（兼容）'),
};
Map<TelevisionDecoder, String> get _exoDecoders => {
  TelevisionDecoder.optimized: tr('默认（硬解优先）'),
  TelevisionDecoder.software: tr('软解（兼容）'),
};
Map<TelevisionDecoder, String> get _decoders => {
  TelevisionDecoder.optimized: tr('默认'),
  TelevisionDecoder.hardware: tr('硬解（兼容）'),
  TelevisionDecoder.software: tr('软解（兼容）'),
};
Map<TelevisionDecoder, String> get _iosDecoders => {
  ..._decoders,
  TelevisionDecoder.hardwareDirect: tr('硬解（直通）'),
};
Map<TelevisionDecoder, String> get _androidDecoders => {
  ..._decoders,
  TelevisionDecoder.hardwareDirect: tr('硬解（直通）'),
};
// 关于页链接只留 Telegram 群组/频道；GitHub 重建版、原作者、
// 感谢赞助三项按 Jordan 要求删除，不再展示。
List<List<(String, String)>> get _links => [
  [
    (tr('Telegram · 交流群组'), const String.fromEnvironment('TELEGRAM_GROUP_URL')),
    (
      tr('Telegram · 更新频道'),
      const String.fromEnvironment('TELEGRAM_CHANNEL_URL'),
    ),
  ],
];

class SettingsSection extends StatelessWidget {
  const SettingsSection({
    super.key,
    required this.group,
    required this.store,
    required this.editor,
    required this.open,
  });
  final SettingsGroup group;
  final LocalStore store;
  final ResourceSettingsEditor editor;
  final OpenSubpage open;

  Future<void> _saveResource(BuildContext context, ResourceSettings settings) =>
      saveSetting(context, () => editor.save(settings));

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([store, editor]),
    builder: (context, _) => group == SettingsGroup.appearance
        ? AppearanceSettings(store: store)
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: switch (group) {
              SettingsGroup.playback => _playback(context),
              SettingsGroup.danmaku => _danmaku(context),
              SettingsGroup.bindings => [PlayerBindingsSettings(store: store)],
              SettingsGroup.download => _download(context),
              SettingsGroup.storage => _storage(),
              SettingsGroup.modules => _modules(context),
              SettingsGroup.backup => _backup(context),
              SettingsGroup.proxy => _proxy(context),
              SettingsGroup.users => [UsersView(store: store, open: open)],
              SettingsGroup.advanced => _advanced(context),
              SettingsGroup.about => _about(context),
              _ => const [],
            },
          ),
  );

  Widget? _editorError() => switch (editor.error) {
    final error? => SettingsTile(
      title: tr('无法读取网络与下载设置'),
      subtitle: error,
      trailing: const Icon(Icons.refresh_rounded),
      onTap: editor.load,
    ),
    null => null,
  };

  /// 模块组（307 闭环）：入口常显找得到，安装/列表/启用/
  /// 停用/删除都在模块管理页；这里明示开启方法、导入方式
  /// 与目录完整磁盘路径。内容显隐定版不变：未开启模块
  /// 功能（变身）时模块页只有「已安装」，站源只露红果，
  /// 加载用户配置后才显示其他站源模块。
  List<Widget> _modules(BuildContext context) {
    final admin = store.profile.admin;
    final transformed = store.transformed;
    return [
      SettingsCard(
        children: [
          SettingsTile(
            title: tr('打开模块管理'),
            subtitle: !admin
                ? tr('需要管理员：请切换到管理员用户再安装/卸载模块')
                : transformed
                ? tr('已安装/仓库与接口/热加载：安装、启用/停用、删除都在里面')
                : tr('当前只有「已安装」；开启模块功能后出现仓库与接口/热加载'),
            icon: Icons.extension_rounded,
            trailing: admin ? const Icon(Icons.chevron_right_rounded) : null,
            onTap: admin
                ? () =>
                      openPage<void>(context, (_) => ModulesPage(store: store))
                : null,
          ),
          if (!transformed)
            SettingsTile(
              title: tr('怎么开启模块功能'),
              subtitle: tr(
                '在「高级设置」展开后的「关于」页连点版本号 7 次开启并重启，模块页会出现仓库与接口/热加载；载入你的配置地址后站源模块才显示，未载入时只有红果',
              ),
              icon: Icons.key_rounded,
            ),
          SettingsTile(
            title: tr('导入方式'),
            subtitle: Platform.isWindows || Platform.isMacOS || Platform.isLinux
                ? tr(
                    '把 .json 配置、.py/.js 爬虫或 .zip 模块包拖进窗口即可导入；也可在模块管理里粘贴地址或选择文件',
                  )
                : tr('在模块管理里粘贴配置地址、选择文件导入；电视可用手机扫码推送配置与 py/js 脚本'),
            icon: Icons.file_download_outlined,
          ),
          FutureBuilder<ModuleDirectories>(
            future: moduleDirectories(),
            builder: (context, snapshot) {
              final directories = snapshot.data;
              return SettingsTile(
                title: tr('模块目录'),
                subtitle: directories == null
                    ? tr('读取中…')
                    : [
                        tr('模块包目录：{0}', [directories.archivePath]),
                        if (directories.scanPaths.isNotEmpty)
                          tr('扫描目录（py/js 放对应子文件夹）：{0}', [
                            directories.scanPaths.join(tr('；')),
                          ]),
                      ].join('\n'),
                icon: Icons.folder_outlined,
              );
            },
          ),
        ],
      ),
    ];
  }

  List<Widget> _danmaku(BuildContext context) {
    final preferences = store.playbackPreferences;
    // updater 形式：队列内读当前值 copyWith，连拨开关不互相冲掉。
    void savePreferences(
      PlaybackPreferences Function(PlaybackPreferences current) update,
    ) => saveSetting(context, () => store.updatePlaybackPreferences(update));
    return [
      SettingsCard(
        children: [
          SwitchTile(
            title: tr('显示弹幕'),
            subtitle: tr('与播放页的弹幕开关同步'),
            value: preferences.danmaku,
            onChanged: (value) =>
                savePreferences((p) => p.copyWith(danmaku: value)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: DanmakuSettings(
              preferences: preferences,
              save: savePreferences,
            ),
          ),
        ],
      ),
    ];
  }

  List<Widget> _playback(BuildContext context) {
    final preferences = store.playbackPreferences;
    final television = AppScope.of(context).television;
    final admin = store.profile.admin;
    final resource = editor.settings;
    // 可用与保存中分开：保存中走 busy 保焦，不禁用正聚焦控件。
    final editable = resource != null;
    // updater 形式：队列内读当前值 copyWith，连拨开关不互相冲掉。
    void savePreferences(
      PlaybackPreferences Function(PlaybackPreferences current) update,
    ) => saveSetting(context, () => store.updatePlaybackPreferences(update));
    return [
      // 默认倍速+默认画质小横排：手机窄屏也并排（紧凑卡头/
      // 小按钮），不竖排占版面；宽屏同横排。
      LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 560;
          final speed = _speedCard(
            preferences,
            savePreferences,
            compact: compact,
          );
          final quality = _qualityCard(
            preferences,
            savePreferences,
            compact: compact,
          );
          // 等高对齐：倍速卡带自定义滑杆更高，画质卡底边不悬空。
          return IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: compact ? 8 : 12,
              children: [
                Expanded(child: speed),
                Expanded(child: quality),
              ],
            ),
          );
        },
      ),
      _enhanceCard(context, preferences, savePreferences),
      SettingsCard(
        children: [
          ValueTile<PlaybackFailureMode>(
            title: tr('播放失败时'),
            subtitle: tr('自动先换本剧其他线路，仍失败再换其他站点的同名剧同集续播；也可只换线、只换站或关闭'),
            options: {
              for (final mode in PlaybackFailureMode.values) mode: mode.label,
            },
            value: preferences.failureMode,
            onChanged: (mode) =>
                savePreferences((p) => p.copyWith(failureMode: mode)),
          ),
        ],
      ),
      SettingsCard(
        children: [
          ValueTile<double>(
            title: tr('长按倍速'),
            subtitle: tr('按住画面或方向键时临时使用的倍速'),
            options: {for (final speed in boostSpeeds) speed: '${speed}x'},
            value: preferences.boostSpeed,
            onChanged: (speed) =>
                savePreferences((p) => p.copyWith(boostSpeed: speed)),
          ),
          SwitchTile(
            title: tr('音量增强'),
            subtitle: tr('音量可调到 200%（约 +6dB），适合片源声音偏小的视频；过大可能破音'),
            value: preferences.volumeBoost,
            onChanged: (value) =>
                savePreferences((p) => p.copyWith(volumeBoost: value)),
          ),
          ValueTile<int>(
            title: tr('片头跳过'),
            subtitle: tr('全局默认；播放页里可按剧单独调整并记忆'),
            options: _skipOptions(preferences.skipIntroSeconds),
            value: preferences.skipIntroSeconds,
            onChanged: (seconds) =>
                savePreferences((p) => p.copyWith(skipIntroSeconds: seconds)),
          ),
          ValueTile<int>(
            title: tr('片尾跳过'),
            subtitle: tr('剩余时长到设定秒数时自动下一集，无下一集则结束'),
            options: _skipOptions(preferences.skipOutroSeconds),
            value: preferences.skipOutroSeconds,
            onChanged: (seconds) =>
                savePreferences((p) => p.copyWith(skipOutroSeconds: seconds)),
          ),
        ],
      ),
      SettingsCard(
        children: [
          SettingsTile(
            title: tr('本地 / 网址播放'),
            subtitle: tr('播放本地文件或输入 m3u8、mp4 等网址直链'),
            icon: Icons.folder_open_rounded,
            onTap: () =>
                open(tr('本地 / 网址播放'), (_) => DirectPlayView(store: store)),
          ),
        ],
      ),
      // 308 原「我的」听歌/听剧并入播放组（手机「我的」
      // 娱乐组同入口，打开同一批页面）。
      SectionHeader(
        title: tr('听歌与听剧'),
        padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
      ),
      SettingsCard(
        children: [
          SettingsTile(
            title: tr('听歌'),
            subtitle: tr('落雪音源 · 歌单与歌词'),
            icon: Icons.music_note_outlined,
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () =>
                openPage<void>(context, (_) => MusicPage(store: store)),
          ),
          SettingsTile(
            title: tr('听剧'),
            subtitle: tr('只留声音 · 后台继续'),
            icon: Icons.headphones_outlined,
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () =>
                openPage<void>(context, (_) => ListenPage(store: store)),
          ),
        ],
      ),
      SectionHeader(
        title: tr('播放与内核'),
        padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
      ),
      SettingsCard(
        children: [
          if (Platform.isAndroid)
            ValueTile<AndroidPlayerEngine>(
              title: tr('播放内核'),
              subtitle: tr(
                'ExoPlayer 占用更低、支持单实例无感连播；播放失败会自动改用 mpv，也可手动切换，下次打开视频时生效',
              ),
              options: _androidEngines,
              value: preferences.androidEngine,
              onChanged: (engine) =>
                  savePreferences((p) => p.copyWith(androidEngine: engine)),
            ),
          ValueTile<TelevisionDecoder>(
            title: tr('解码方式'),
            subtitle: Platform.isIOS
                ? tr('默认和硬解直通支持画中画，遇到播放问题可切换兼容模式。下次打开视频时生效')
                : Platform.isAndroid &&
                      preferences.androidEngine == AndroidPlayerEngine.exoplayer
                ? tr('硬解失败会自动回退系统软解，画面异常时可手动切换软解。下次打开视频时生效')
                : tr('有声音没画面或卡顿时可换兼容方式，下次打开视频时生效'),
            options: Platform.isAndroid
                ? (preferences.androidEngine == AndroidPlayerEngine.exoplayer
                      ? _exoDecoders
                      : _androidDecoders)
                : Platform.isIOS
                ? _iosDecoders
                : _decoders,
            value:
                Platform.isAndroid &&
                    preferences.androidEngine ==
                        AndroidPlayerEngine.exoplayer &&
                    preferences.televisionDecoder != TelevisionDecoder.software
                ? TelevisionDecoder.optimized
                : preferences.televisionDecoder,
            onChanged: (decoder) =>
                savePreferences((p) => p.copyWith(televisionDecoder: decoder)),
          ),
          if (Platform.isAndroid) const _RenderingTile(),
          SwitchTile(
            title: tr('自动播放下一集'),
            subtitle: tr('本集播完后自动连播下一集'),
            value: preferences.autoAdvance,
            onChanged: (value) =>
                savePreferences((p) => p.copyWith(autoAdvance: value)),
          ),
          SwitchTile(
            title: tr('看完自动推荐'),
            subtitle: preferences.autoAdvance
                ? tr('整部或整季看完后直接接着播同类同风格的剧，无限连播；关闭后看完就停')
                : tr('需同时开启自动播放下一集；关闭后看完就停，不自动推荐'),
            // 显示有效值：自动连播关时即使存的是开，也显示关
            // 并禁用（与预开/状态栏等门控开关一致，存值不丢）。
            value: preferences.autoAdvance && preferences.reserveRecommend,
            onChanged: preferences.autoAdvance
                ? (value) => savePreferences(
                    (p) => p.copyWith(reserveRecommend: value),
                  )
                : null,
          ),
          SwitchTile(
            title: tr('预加载接下来 5 集'),
            subtitle: tr('开播后滚动准备接下来 5 集，弱网自动只保近端'),
            value: preferences.preload,
            onChanged: (value) =>
                savePreferences((p) => p.copyWith(preload: value)),
          ),
          // iOS 的 standby 播放器恒为 null（playback_handle），
          // 预开开关在 iOS 上拨了也不生效，直接不显示。
          if (!Platform.isIOS &&
              (!Platform.isAndroid ||
                  preferences.androidEngine == AndroidPlayerEngine.mpv))
            SwitchTile(
              title: tr('预开下一集'),
              subtitle: preferences.preload
                  ? tr('提前就绪下一集，切集更快')
                  : tr('需先开启预加载接下来 5 集'),
              value:
                  preferences.preload &&
                  preferences.preopens(television: television),
              onChanged: preferences.preload
                  ? (value) =>
                        savePreferences((p) => p.copyWith(preopen: value))
                  : null,
            ),
          ?_editorError(),
          SwitchTile(
            title: tr('过滤 HLS 插播广告'),
            subtitle: admin
                ? tr('播放和下载时跳过 m3u8 中的插播广告切片；如个别视频缺段可关闭，下次打开或新建下载时生效')
                : adminOnly,
            value: resource?.filterHlsAds ?? true,
            busy: editor.saving,
            onChanged: editable
                ? (value) => _saveResource(
                    context,
                    resource.copyWith(filterHlsAds: value),
                  )
                : null,
          ),
          // PC 照 TV 播放走 TV 骨架，竖屏样式/直达播放
          // 不生效，藏掉不留死开关（旧 PC/手机/平板照常）。
          if (!television && !AppScope.pcTvLayoutOf(context))
            SwitchTile(
              title: tr('横屏视频也使用竖屏样式'),
              subtitle: Platform.isAndroid || Platform.isIOS
                  ? tr('竖屏观看横屏视频时画面居中，上下滑动切集，点选集右边的按钮进入全屏')
                  : tr('窗口竖长时横屏视频画面居中，滚轮切集，点选集右边的按钮进入全屏'),
              value: preferences.portraitStyleForWide,
              onChanged: (value) => savePreferences(
                (p) => p.copyWith(portraitStyleForWide: value),
              ),
            ),
          if (!television && !AppScope.pcTvLayoutOf(context))
            SwitchTile(
              title: tr('点开剧集直接播放（不进入详情页）'),
              subtitle: tr('跳过详情页直接进入播放，返回时回到列表；全季/相关季在播放页选集面板顶部切换'),
              value: preferences.directPlay,
              onChanged: (value) =>
                  savePreferences((p) => p.copyWith(directPlay: value)),
            ),
        ],
      ),
      if ((Platform.isAndroid || Platform.isIOS) && !television) ...[
        SectionHeader(
          title: tr('手势与操作'),
          padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
        ),
        SettingsCard(
          children: [
            SwitchTile(
              title: tr('双击快退/快进'),
              subtitle: tr('左侧双击快退，右侧双击快进，关闭时均为暂停'),
              value: preferences.doubleTapSeek,
              onChanged: (value) =>
                  savePreferences((p) => p.copyWith(doubleTapSeek: value)),
            ),
            SwitchTile(
              title: tr('滑动调节亮度/音量'),
              subtitle: tr('横屏全屏时左侧上下滑动调整亮度，右侧上下滑动调整音量'),
              value: preferences.swipeLevels,
              onChanged: (value) =>
                  savePreferences((p) => p.copyWith(swipeLevels: value)),
            ),
            SwitchTile(
              title: tr('上下滑动切换剧集'),
              subtitle: preferences.swipeLevels
                  ? tr('横屏全屏时在画面中间上滑下一集、下滑上一集，左右两侧仍调亮度/音量；滑够距离松手才切换，防误触')
                  : tr('横屏全屏时上滑下一集、下滑上一集；滑够距离松手才切换，防误触'),
              value: preferences.swipeEpisodes,
              onChanged: (value) =>
                  savePreferences((p) => p.copyWith(swipeEpisodes: value)),
            ),
            SwitchTile(
              title: tr('竖屏自动隐藏播控'),
              subtitle: tr('竖屏播放几秒后隐藏标题、进度条和选集，单击画面重新显示（不暂停）'),
              value: preferences.autoHideControls,
              onChanged: (value) =>
                  savePreferences((p) => p.copyWith(autoHideControls: value)),
            ),
            SwitchTile(
              title: tr('状态栏跟随播控隐藏'),
              subtitle: preferences.autoHideControls
                  ? tr('播控隐藏时一起收起系统状态栏和导航栏')
                  : tr('需先打开竖屏自动隐藏播控'),
              // 显示有效值：门控关时即使存的是开，也显示关
              // （与预开/模糊封面等门控开关一致，存值不丢）。
              value: preferences.autoHideControls && preferences.hideSystemBars,
              onChanged: preferences.autoHideControls
                  ? (value) => savePreferences(
                      (p) => p.copyWith(hideSystemBars: value),
                    )
                  : null,
            ),
            SwitchTile(
              title: tr('横屏底部进度线'),
              subtitle: tr('横屏全屏播控隐藏后，在画面底边保留一条细进度线'),
              value: preferences.progressLine,
              onChanged: (value) =>
                  savePreferences((p) => p.copyWith(progressLine: value)),
            ),
          ],
        ),
      ],
      SectionHeader(
        title: tr('全屏显示'),
        padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
      ),
      SettingsCard(
        children: [
          SwitchTile(
            title: tr('全屏显示时间'),
            subtitle: tr('全屏播放时在画面顶部显示当前时间'),
            value: preferences.showClock,
            onChanged: (value) =>
                savePreferences((p) => p.copyWith(showClock: value)),
          ),
          SwitchTile(
            title: tr('全屏显示网速'),
            subtitle: tr('全屏播放时在画面顶部显示当前下载速度'),
            value: preferences.showNetworkSpeed,
            onChanged: (value) =>
                savePreferences((p) => p.copyWith(showNetworkSpeed: value)),
          ),
        ],
      ),
      if (MediaControls.backgroundToggleSupported || !television) ...[
        SectionHeader(
          title: tr('听剧与后台'),
          padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
        ),
        SettingsCard(
          children: [
            SwitchTile(
              title: tr('听书模式'),
              subtitle: television
                  ? tr('开：切到后台后继续播放；关：切后台暂停')
                  : Platform.isAndroid || Platform.isIOS
                  ? tr('开：返回详情页、切后台或锁屏后继续播放，底部小条可控制；关：返回即停止播放')
                  : tr('开：返回详情页或最小化后继续播放，底部小条可控制；关：返回即停止播放'),
              value: preferences.listenMode,
              onChanged: (value) =>
                  savePreferences((p) => p.copyWith(listenMode: value)),
            ),
            if ((Platform.isAndroid || Platform.isIOS) && !television)
              SwitchTile(
                title: tr('离开应用时自动小窗'),
                subtitle: tr('播放中回到桌面时自动进入画中画'),
                value: preferences.autoPictureInPicture,
                onChanged: (value) => savePreferences(
                  (p) => p.copyWith(autoPictureInPicture: value),
                ),
              ),
          ],
        ),
      ],
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux)
        SettingsCard(
          children: [
            ValueListenableBuilder(
              valueListenable: windowOnTop,
              builder: (context, enabled, _) => SwitchTile(
                title: tr('窗口置顶'),
                subtitle: tr('窗口始终显示在其他窗口上方，重启应用后仍然生效'),
                value: enabled,
                onChanged: (value) =>
                    saveSetting(context, () => setWindowOnTop(value)),
              ),
            ),
            ValueListenableBuilder(
              valueListenable: windowOnTopWhilePlaying,
              builder: (context, enabled, _) => SwitchTile(
                title: tr('播放中置顶'),
                subtitle: tr('仅在播放时置顶窗口（含小窗），暂停或停止播放后取消置顶'),
                value: enabled,
                onChanged: (value) => saveSetting(
                  context,
                  () => setWindowOnTopWhilePlaying(value),
                ),
              ),
            ),
            if (Platform.isWindows)
              ValueListenableBuilder(
                valueListenable: miniWindowOnTop,
                builder: (context, enabled, _) => SwitchTile(
                  title: tr('小窗置顶'),
                  subtitle: tr('进入小窗播放时自动置顶窗口，关闭后小窗不再强制置顶'),
                  value: enabled,
                  onChanged: (value) =>
                      saveSetting(context, () => setMiniWindowOnTop(value)),
                ),
              ),
          ],
        ),
    ];
  }

  // ---- 播放偏好卡（倍速/画质 chips 选中白底）----
  String _speedLabel(double speed) =>
      '${speed == speed.roundToDouble() ? speed.toInt() : speed}×';

  String _qualityLabel(int quality) =>
      quality == 0 ? tr('自动画质') : '${quality}P';

  Widget _speedCard(
    PlaybackPreferences preferences,
    void Function(PlaybackPreferences Function(PlaybackPreferences)) save, {
    bool compact = false,
  }) => GroupCard(
    padding: EdgeInsets.all(compact ? 8 : 10),
    children: [
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          _PrefHeader(
            icon: Icons.speed_rounded,
            color: const Color(0xFF0A84FF),
            title: tr('默认倍速'),
            subtitle: tr('新打开的视频按此起播，播放页改后同步'),
            value: _speedLabel(preferences.speed),
            compact: compact,
          ),
          _PrefChips<double>(
            anchorId: 'playback-speed',
            compact: compact,
            options: {
              for (final speed in playbackSpeeds) speed: _speedLabel(speed),
            },
            value: preferences.speed,
            onChanged: (speed) => save((p) => p.copyWith(speed: speed)),
          ),
          CustomSpeedSlider(
            compact: compact,
            speed: preferences.speed,
            onSelected: (speed) async => save((p) => p.copyWith(speed: speed)),
          ),
        ],
      ),
    ],
  );

  Widget _qualityCard(
    PlaybackPreferences preferences,
    void Function(PlaybackPreferences Function(PlaybackPreferences)) save, {
    bool compact = false,
  }) {
    final qualities = <int>{
      0,
      480,
      720,
      1080,
      1440,
      2160,
      preferences.quality,
    }.toList()..sort();
    return GroupCard(
      padding: EdgeInsets.all(compact ? 8 : 10),
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            _PrefHeader(
              compact: compact,
              icon: Icons.high_quality_rounded,
              color: const Color(0xFFBF5AF2),
              title: tr('默认画质'),
              subtitle: tr('指定档位不可用时换线路重试，不静默降档'),
              value: _qualityLabel(preferences.quality),
            ),
            _PrefChips<int>(
              anchorId: 'playback-quality',
              compact: compact,
              options: {
                for (final quality in qualities)
                  quality: quality == 0 ? tr('自动') : '${quality}P',
              },
              value: preferences.quality,
              onChanged: (quality) => save((p) => p.copyWith(quality: quality)),
            ),
          ],
        ),
      ],
    );
  }

  Widget _enhanceCard(
    BuildContext context,
    PlaybackPreferences preferences,
    void Function(PlaybackPreferences Function(PlaybackPreferences)) save,
  ) {
    // 补帧/画质增强只在 mpv 内核生效。Android 当前选 ExoPlayer
    // 时不再是死开关：点开关弹窗说明并一键「切换并开启」，
    // 内核与功能同一次保存完成，不用用户自己去上方找内核项。
    // 显示有效值（Exo 下为关），存值不丢，切回 mpv 后恢复。
    // 非 Android 本就是 mpv，直接开关。
    final exo =
        Platform.isAndroid &&
        preferences.androidEngine == AndroidPlayerEngine.exoplayer;

    Future<void> enableWithMpv(
      PlaybackPreferences Function(PlaybackPreferences) enable,
    ) async {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text(tr('开启将切换到 mpv 内核')),
          content: Text(
            tr(
              '60帧补帧与画质增强只在 mpv 内核生效，当前是 ExoPlayer。\n\n'
              '点「切换并开启」会一并切到 mpv 并打开该功能，下次打开视频时生效。'
              '代价：mpv 没有 ExoPlayer 的单实例无缝连播，换集时可能短暂黑屏或重新缓冲，耗电也会增加。'
              '不习惯可随时在上方「播放内核」切回 ExoPlayer。',
            ),
          ),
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
                child: Text(tr('切换并开启')),
              ),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
      save((p) => enable(p).copyWith(androidEngine: AndroidPlayerEngine.mpv));
    }

    return SettingsCard(
      children: [
        SwitchTile(
          title: tr('60帧补帧'),
          subtitle: exo
              ? tr('当前为 ExoPlayer 内核，点开关可一键切到 mpv 并开启')
              : tr('把低帧率视频插值平滑到60帧，动作更流畅；mpv内核生效，耗电增加'),
          value: !exo && preferences.frameInterpolation60,
          onChanged: exo
              ? (_) =>
                    enableWithMpv((p) => p.copyWith(frameInterpolation60: true))
              : (value) => save((p) => p.copyWith(frameInterpolation60: value)),
        ),
        SwitchTile(
          title: tr('画质增强'),
          subtitle: exo
              ? tr('当前为 ExoPlayer 内核，点开关可一键切到 mpv 并开启')
              : tr('高质量缩放、锐化与去色带，低清源更清晰；mpv内核生效'),
          value: !exo && preferences.qualityEnhance,
          onChanged: exo
              ? (_) => enableWithMpv((p) => p.copyWith(qualityEnhance: true))
              : (value) => save((p) => p.copyWith(qualityEnhance: value)),
        ),
      ],
    );
  }

  List<Widget> _download(BuildContext context) {
    final canDownload = store.canDownload;
    final admin = store.profile.admin;
    final preferences = store.downloadPreferences;
    final settings = editor.settings;
    final editable = settings != null; // 保存中走 busy 保焦
    void savePreferences(
      DownloadPreferences Function(DownloadPreferences current) update,
    ) => saveSetting(context, () => store.updateDownloadPreferences(update));
    return [
      SettingsCard(
        children: [
          ValueTile<int>(
            title: tr('默认画质'),
            subtitle: canDownload ? tr('指定画质不可用时换线路重试，不静默降档') : _noDownload,
            options: {
              for (final quality in DownloadPreferences.qualities)
                quality: quality == 0 ? tr('自动（优先高清）') : '${quality}P',
            },
            value: preferences.quality,
            onChanged: canDownload
                ? (quality) =>
                      savePreferences((p) => p.copyWith(quality: quality))
                : null,
          ),
          SwitchTile(
            title: tr('默认包含 VIP 集'),
            subtitle: canDownload
                ? tr('VIP 集可能仅提供试看内容，下载前仍可调整选择')
                : _noDownload,
            value: preferences.includeVip,
            onChanged: canDownload
                ? (value) =>
                      savePreferences((p) => p.copyWith(includeVip: value))
                : null,
          ),
          SwitchTile(
            title: tr('下载时同时缓存弹幕'),
            subtitle: canDownload
                ? tr('支持弹幕的站源在视频下载完成后自动缓存弹幕，离线播放时优先使用')
                : _noDownload,
            value: preferences.downloadDanmaku,
            onChanged: canDownload
                ? (value) =>
                      savePreferences((p) => p.copyWith(downloadDanmaku: value))
                : null,
          ),
        ],
      ),
      SettingsCard(
        children: [
          ?_editorError(),
          ValueTile<int>(
            title: tr('同时下载数量'),
            subtitle: admin ? null : adminOnly,
            options: _counts,
            value: settings?.downloadConcurrency,
            busy: editor.saving,
            onChanged: editable
                ? (value) => _saveResource(
                    context,
                    settings.copyWith(downloadConcurrency: value),
                  )
                : null,
          ),
          SwitchTile(
            title: tr('按站源分类保存'),
            subtitle: admin ? tr('新任务放入各站源的子目录，已有下载继续使用原位置') : adminOnly,
            value: settings?.downloadBySource ?? false,
            busy: editor.saving,
            onChanged: editable
                ? (value) => _saveResource(
                    context,
                    settings.copyWith(downloadBySource: value),
                  )
                : null,
          ),
        ],
      ),
      if (Platform.isAndroid)
        SettingsCard(
          children: [
            SwitchTile(
              title: tr('下载完成后自动导出'),
              subtitle: canDownload
                  ? tr('导出到 Movies/剧名/，相册和文件管理器可见，卸载后保留')
                  : _noDownload,
              value: store.autoExport,
              onChanged: canDownload
                  ? (value) => _setAutoExport(context, value)
                  : null,
            ),
            SwitchTile(
              title: tr('自动导出后删除 App 内副本'),
              subtitle: !canDownload
                  ? _noDownload
                  : store.autoExport
                  ? tr('删除后 App 内不能再离线播放')
                  : tr('需先打开下载完成后自动导出'),
              value: store.autoExport && store.deleteAfterAutoExport,
              onChanged: canDownload && store.autoExport
                  ? (value) => saveSetting(
                      context,
                      () => store.setDeleteAfterAutoExport(value),
                    )
                  : null,
            ),
            SwitchTile(
              title: tr('手动导出后删除 App 内副本'),
              subtitle: canDownload ? tr('在已下载剧页「编辑」里点「导出」后删除') : _noDownload,
              value: store.deleteAfterManualExport,
              onChanged: canDownload
                  ? (value) => saveSetting(
                      context,
                      () => store.setDeleteAfterManualExport(value),
                    )
                  : null,
            ),
          ],
        ),
      if (Platform.isIOS) _Note(tr('iOS 下载和媒体处理需要保持应用在前台；切到后台会暂停，回到前台后可继续。')),
    ];
  }

  Future<void> _setAutoExport(BuildContext context, bool value) =>
      saveSetting(context, () async {
        if (value && !await AppDevice.requestVideoExport()) {
          throw AppFailure(tr('未获得存储权限，无法自动导出'));
        }
        await store.setAutoExport(value);
      });

  List<Widget> _storage() => [
    if (!store.canDownload) _Note(_noDownload),
    StorageView(store: store),
  ];

  /// 数据中心一页聚合（309）：备份导出/恢复、WebDAV 自动
  /// 同步、6 位换机码、扫码推送四件事只留这一个入口，
  /// 分段明示、流程一句话说清；底层功能与老备份格式不动，
  /// 数据不丢。原「我的」扫码推送直达入口已改指本页，
  /// 影视配置页的扫码接收是配置上下文入口、保留。
  List<Widget> _backup(BuildContext context) => [
    _Note(
      tr(
        '换设备或保数据都在这一页：两台同 Wi-Fi 打开本页，智能互联点设备一次双向合并；'
        '不在同一 Wi-Fi 可导出备份、开启 WebDAV 自动同步，或用换机迁移、扫码推送直接传。',
      ),
    ),
    SectionHeader(
      title: tr('智能互联'),
      padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
    ),
    LanMergeCard(store: store),
    SectionHeader(
      title: tr('手机与电视互传'),
      padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
    ),
    SettingsCard(
      children: [
        SettingsTile(
          title: tr('扫码推送'),
          subtitle: tr('收/推配置、记录、mihomo订阅、Python/JS脚本（镜像，独有脚本删除前备份）'),
          icon: Icons.qr_code_2_rounded,
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () =>
              openPage<void>(context, (_) => ScanPushPage(store: store)),
        ),
      ],
    ),
    SectionHeader(
      title: tr('备份与恢复'),
      padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
    ),
    _BackupCard(store: store),
    SectionHeader(
      title: tr('同步与换机'),
      padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
    ),
    SyncSettingsCard(store: store, open: open),
  ];

  List<Widget> _proxy(BuildContext context) {
    final admin = store.profile.admin;
    final settings = editor.settings;
    final editable = settings != null; // 保存中走 busy 保焦
    final mode = settings?.proxyMode;
    return [
      if (settings != null && settings.warning.isNotEmpty)
        _Note(settings.warning),
      SettingsCard(
        children: [
          ?_editorError(),
          ValueTile<String>(
            title: tr('连接方式'),
            subtitle: !admin
                ? adminOnly
                : switch (mode) {
                    'auto' when settings!.systemProxyStatus.isNotEmpty =>
                      settings.systemProxyStatus,
                    'auto' => tr('使用系统静态代理；未配置时使用环境变量或直连'),
                    'mihomo' => tr('全部请求走 mihomo 内核；内核未开启时请求会失败'),
                    _ => null,
                  },
            options: _proxyModes,
            value: mode,
            busy: editor.saving,
            onChanged: editable
                ? (value) => value == 'manual'
                      ? _editProxy(context, settings)
                      : _saveResource(
                          context,
                          settings.copyWith(proxyMode: value),
                        )
                : null,
          ),
          if (mode == 'manual')
            SettingsTile(
              title: tr('代理地址'),
              subtitle: tr('支持 HTTP、HTTPS、SOCKS5；仅保存在本机，不进入配置备份'),
              value: settings!.proxyUrl.isEmpty ? tr('未设置') : tr('已设置'),
              enabled: editable,
              busy: editor.saving,
              onTap: () => _editProxy(context, settings),
            ),
        ],
      ),
      SettingsCard(
        children: [
          SettingsTile(
            title: tr('代理内核 mihomo'),
            subtitle: tr('下载内核、订阅、选节点、测速；开启后选了「mihomo 内核」的站源与模块走内核'),
            icon: Icons.hub_rounded,
            onTap: () => open(
              tr('代理内核 mihomo'),
              (_) => MihomoSettingsView(store: store, editor: editor),
            ),
          ),
        ],
      ),
      if (settings != null)
        ..._sourceProxies(context, settings, editable, editor.saving),
    ];
  }

  List<Widget> _sourceProxies(
    BuildContext context,
    ResourceSettings settings,
    bool editable,
    bool saving,
  ) {
    final groups = <String, String>{
      for (final site in store.gatedSources(includeUnavailable: true))
        site.groupId: site.groupName,
    };
    if (groups.isEmpty) return const [];
    return [
      _Note(tr('站源单独设置后，该站源的请求、播放与下载优先使用这里的方式')),
      // 站点多时一站一行要划很久：改紧凑胶囊网格，点胶囊选方式，
      // 已单独设置的白底并标出方式，跟随全局的保持玻璃底。
      SiteCapsuleCard(
        summary: tr('已单独设置 {0} / {1} 个站源，点胶囊选择连接方式', [
          groups.keys.where(settings.sourceProxies.containsKey).length,
          groups.length,
        ]),
        children: [
          for (final MapEntry(key: group, value: name) in groups.entries)
            SiteCapsule(
              label: name,
              detail: switch (settings.sourceProxies[group]?.mode) {
                null || 'follow' => null,
                final mode => _sourceProxyModes[mode],
              },
              selected:
                  settings.sourceProxies[group] != null &&
                  settings.sourceProxies[group]?.mode != 'follow',
              busy: saving,
              onTap: editable
                  ? () => _chooseSourceProxy(context, settings, group, name)
                  : null,
            ),
        ],
      ),
    ];
  }

  Future<void> _chooseSourceProxy(
    BuildContext context,
    ResourceSettings settings,
    String group,
    String name,
  ) async {
    final current = settings.sourceProxies[group]?.mode ?? 'follow';
    final selection = await showOptionDialog<String>(
      context,
      title: name,
      options: _sourceProxyModes,
      selected: current,
    );
    if (selection == null || !context.mounted) return;
    // 手动代理即使选的是当前项也打开地址框，方便改地址
    // （原来单独一行「代理地址」已并入胶囊点按）。
    if (selection == 'manual') {
      await _editSourceProxy(context, settings, group);
    } else if (selection != current) {
      await _saveResource(
        context,
        settings.withSourceProxy(
          group,
          selection == 'follow' ? null : SourceProxy(selection),
        ),
      );
    }
  }

  Future<void> _editSourceProxy(
    BuildContext context,
    ResourceSettings settings,
    String group,
  ) async {
    final address = await showDialog<String>(
      context: context,
      builder: (_) => _ProxyDialog(
        initial: settings.sourceProxies[group]?.url ?? '',
        store: store,
      ),
    );
    if (address == null || !context.mounted) return;
    // 清空保存 = 解除该站源单独代理（296 P2 清空输入
    // 无法保存清除）。
    await _saveResource(
      context,
      settings.withSourceProxy(
        group,
        address.isEmpty ? null : SourceProxy('manual', address),
      ),
    );
  }

  Future<void> _editProxy(
    BuildContext context,
    ResourceSettings settings,
  ) async {
    final address = await showDialog<String>(
      context: context,
      builder: (_) => _ProxyDialog(initial: settings.proxyUrl, store: store),
    );
    if (address == null || !context.mounted) return;
    await _saveResource(
      context,
      address.isEmpty
          ? settings.copyWith(proxyMode: 'auto', proxyUrl: '')
          : settings.copyWith(proxyMode: 'manual', proxyUrl: address),
    );
  }

  List<Widget> _advanced(BuildContext context) => [
    // 308 原「我的」观看统计并入高级组首卡。
    SettingsCard(
      children: [
        SettingsTile(
          title: tr('观看统计'),
          subtitle: tr('时长 · 偏爱 · 日历'),
          icon: Icons.bar_chart_rounded,
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () =>
              openPage<void>(context, (_) => WatchStatsPage(store: store)),
        ),
      ],
    ),
    SettingsCard(
      children: [
        SettingsTile(
          title: tr('重置播放设置'),
          subtitle: tr('倍速、画质、弹幕、手势、内核与解码恢复默认；历史、收藏、追剧不动'),
          onTap: () => _confirmReset(context, playbackOnly: true),
        ),
        SettingsTile(
          title: tr('重置全部设置'),
          subtitle: tr('外观、播放、下载、通知等偏好全部恢复默认；历史、收藏、追剧、接口、模块保留'),
          onTap: () => _confirmReset(context, playbackOnly: false),
        ),
      ],
    ),
    _Note(tr('设置错了找不到时，先在设置页顶部搜索；还找不到就重置对应一档，不会删观看记录。')),
  ];

  Future<void> _confirmReset(
    BuildContext context, {
    required bool playbackOnly,
  }) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(playbackOnly ? tr('重置播放设置？') : tr('重置全部设置？')),
        content: Text(
          playbackOnly
              ? tr(
                  '只重置当前用户的倍速、画质、弹幕、手势、播放内核与解码方式，其他用户不受影响。\n历史、收藏、追剧、接口和模块不受影响。',
                )
              : tr(
                  '外观、语言、播放、弹幕、下载、通知、更新等偏好恢复默认，代理与下载并发、在线模块仓库地址也恢复默认，老板键与窗口快捷键会被清除。\n保留：历史、收藏、追剧、搜索记录、影视接口、已安装模块、用户、TMDB 密钥、隐私浏览开关、站源开关与顺序、WebDAV 自动同步配置（地址、账号与自动同步开关不动）。',
                ),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: FilledButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: TextButton(
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('重置')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !context.mounted) return;
    // 分步记进度：中途失败要说清已重置到哪一步，不能只报
    // 错误让人以为一点没动（或已全部成功）。
    var completed = 0;
    Future<void> step(Future<void> Function() run) async {
      await run();
      completed++;
    }

    try {
      if (playbackOnly) {
        await step(store.resetPlaybackSettings);
      } else {
        // 代理/并发在资源设置里：读不到（非管理员或读取失败）时
        // 先停下，不要只重置一半还报全部成功。
        await editor.load();
        if (editor.settings == null) {
          throw StateError(tr('无法读取网络与下载设置'));
        }
        await step(store.resetAllSettings);
        await step(() => setBossKey(null));
        await step(() => setWindowMaximizeKey(null));
        await step(() => editor.save(const ResourceSettings()));
        await step(() => setWindowOnTop(false));
        await step(() => setWindowOnTopWhilePlaying(false));
        await step(() => setMiniWindowOnTop(true));
      }
    } catch (failure) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              completed == 0
                  ? tr('重置未执行：{0}', [failure])
                  : tr('已重置部分设置，后续步骤失败，请再点一次重置补齐：{0}', [failure]),
            ),
          ),
        );
      }
      return;
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            playbackOnly ? tr('播放设置已重置为默认') : tr('全部设置已重置为默认，记录与接口已保留'),
          ),
        ),
      );
    }
  }

  List<Widget> _about(BuildContext context) {
    final version = formatDisplayVersion(AppScope.of(context).version);
    return [
      SectionHeader(
        title: tr('版本与更新'),
        padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
      ),
      SettingsCard(
        children: [
          _VersionTile(store: store, version: version),
          const _UpdateCheckTile(),
          const _AnnouncementTile(),
          SwitchTile(
            title: tr('启动时检查更新'),
            subtitle: tr('应用或已安装站源有新版本时启动提示，可忽略指定版本'),
            value: store.checkUpdates,
            onChanged: (value) =>
                saveSetting(context, () => store.setCheckUpdates(value)),
          ),
          _IgnoredUpdateTile(store: store),
          SwitchTile(
            title: tr('红果模块自动更新'),
            subtitle: tr('启动时和每 6 小时检查内置红果站源新版，静默热更新，失败保留旧版'),
            value: store.hongguoAutoUpdate,
            onChanged: (value) =>
                saveSetting(context, () => store.setHongguoAutoUpdate(value)),
          ),
          if (Platform.isAndroid)
            SwitchTile(
              title: tr('Python 爬虫独立进程'),
              subtitle: tr('实验：py 脚本崩溃只重启爬虫进程不闪退，默认关，开启后首次调用稍慢'),
              value: store.spiderIsolatedProcess,
              onChanged: (value) => saveSetting(
                context,
                () => store.setSpiderIsolatedProcess(value),
              ),
            ),
          const _HongguoUpdateTile(),
        ],
      ),
      // 变身后才显示隐藏的在线仓库地址，点击复制，
      // 粘贴到「仓库与接口」输入框载入；变回来随之隐藏。
      if (store.transformed) ...[
        SectionHeader(
          title: tr('在线仓库'),
          padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
        ),
        SettingsCard(
          children: [
            SettingsTile(
              title: tr('官方仓库'),
              subtitle: '${tr('点击复制')} · $officialModuleIndexUrl',
              trailing: const Icon(Icons.copy_rounded, size: 18),
              onTap: () => _copyAddress(context, officialModuleIndexUrl),
            ),
            SettingsTile(
              title: tr('xg-modules 个人仓库'),
              subtitle: '${tr('点击复制')} · $personalModuleIndexUrl',
              trailing: const Icon(Icons.copy_rounded, size: 18),
              onTap: () => _copyAddress(context, personalModuleIndexUrl),
            ),
          ],
        ),
      ],
      SectionHeader(
        title: tr('通知与隐私'),
        padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
      ),
      SettingsCard(
        children: [
          // 308 原「我的」预约并入关于组通知段，与追剧
          // 更新提醒同段（预约下一季、更新时提醒）。
          SettingsTile(
            title: tr('预约'),
            subtitle: tr('下一季 · 更新提醒'),
            icon: Icons.notifications_active_outlined,
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () =>
                openPage<void>(context, (_) => ReservePage(store: store)),
          ),
          SwitchTile(
            title: tr('追剧更新提醒'),
            subtitle: tr('追的剧更新新集或上线新季时发系统通知提醒，同一集只提醒一次'),
            value: store.followNotifications,
            // 开关立即对齐系统定时提醒：关时清掉已排的预约闹钟
            // （不等下一轮追剧检查，免得关了还弹），开时重排并申请权限。
            onChanged: (value) => saveSetting(context, () async {
              await store.setFollowNotifications(value);
              await FollowNotifier.syncReservations(
                store,
                requestPermission: value,
                // 设置里主动打开：此前拒过也允许再申请一次。
                forcePermission: value,
              );
            }),
          ),
          SwitchTile(
            title: tr('崩溃上报'),
            subtitle: tr('应用崩溃时下次启动静默上报版本、平台与脱敏堆栈，不含账号和观看记录'),
            value: store.crashReports,
            // 关时立即停记并清掉待报记录，免得关闭期间的崩溃
            // 在日后重新打开时被补报出去。
            onChanged: (value) => saveSetting(context, () async {
              await store.setCrashReports(value);
              CrashReporter.setEnabled(value);
            }),
          ),
        ],
      ),
      SectionHeader(
        title: tr('诊断与链接'),
        padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
      ),
      SettingsCard(
        children: [
          SettingsTile(
            title: tr('诊断'),
            subtitle: tr('版本、平台、日志导出、播放诊断、引擎状态与崩溃记录'),
            onTap: () => open(tr('诊断'), (_) => DiagnosticsView(store: store)),
          ),
        ],
      ),
      for (final links in _links)
        if (links.any((link) => link.$2.isNotEmpty))
          SettingsCard(
            children: [
              for (final (title, url) in links)
                if (url.isNotEmpty)
                  SettingsTile(
                    title: title,
                    subtitle: url.replaceFirst('https://', ''),
                    onTap: () => _openLink(context, url),
                  ),
            ],
          ),
    ];
  }

  Future<void> _copyAddress(BuildContext context, String address) async {
    await Clipboard.setData(ClipboardData(text: address));
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('仓库地址已复制'))));
    }
  }

  Future<void> _openLink(BuildContext context, String url) async {
    final opened = await launchUrl(
      Uri.parse(url),
      mode: LaunchMode.externalApplication,
    ).catchError((_) => false);
    if (opened) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('无法打开浏览器，链接已复制'))));
    }
  }
}

class _UpdateCheckTile extends StatefulWidget {
  const _UpdateCheckTile();

  @override
  State<_UpdateCheckTile> createState() => _UpdateCheckTileState();
}

class _UpdateCheckTileState extends State<_UpdateCheckTile> {
  var _busy = false;

  Future<void> _check() async {
    setState(() => _busy = true);
    try {
      await checkUpdateManually(context);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => SettingsTile(
    title: tr('检查更新'),
    value: _busy ? tr('检查中') : null,
    busy: _busy,
    onTap: _check,
  );
}

/// 公告回看：拉最新一条公告弹窗展示；没有公告/拉取失败明说，
/// 不留假入口。看过即记已读，启动不再重复弹同一条。
class _AnnouncementTile extends StatefulWidget {
  const _AnnouncementTile();

  @override
  State<_AnnouncementTile> createState() => _AnnouncementTileState();
}

class _AnnouncementTileState extends State<_AnnouncementTile> {
  var _busy = false;

  Future<void> _open() async {
    setState(() => _busy = true);
    try {
      final result = await Announcements.fetchLatestChecked();
      if (!mounted) return;
      final latest = result.announcement;
      if (latest == null || latest.isEmpty) {
        // 失败与暂无公告分开明说（310）：网络拉不到不说成
        // 「暂无公告」，免得用户以为作者没发、也不知道重试。
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(result.failed ? tr('公告加载失败，请检查网络后重试') : tr('暂无公告')),
          ),
        );
        return;
      }
      await showAnnouncementDialog(context, latest);
      await Announcements.markSeen(latest.revision);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => SettingsTile(
    title: tr('公告'),
    subtitle: tr('查看作者发布的最新公告'),
    value: _busy ? tr('加载中') : null,
    busy: _busy,
    onTap: _open,
  );
}

/// 忽略此版本（从更新弹窗收进关于页）：未忽略时点按忽略当前
/// 最新版（启动不再提示该版，更新的版本仍会提示）；已忽略时
/// 点按取消忽略，恢复启动提示。
class _IgnoredUpdateTile extends StatefulWidget {
  const _IgnoredUpdateTile({required this.store});
  final LocalStore store;

  @override
  State<_IgnoredUpdateTile> createState() => _IgnoredUpdateTileState();
}

class _IgnoredUpdateTileState extends State<_IgnoredUpdateTile> {
  var _busy = false;

  Future<void> _tap() async {
    final store = widget.store;
    final messenger = ScaffoldMessenger.of(context);
    if (store.ignoredUpdate.isNotEmpty) {
      await saveSetting(context, () => store.setIgnoredUpdate(''));
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text(tr('已取消忽略，新版本将恢复启动提示'))));
      }
      return;
    }
    setState(() => _busy = true);
    try {
      final current = await currentAppVersion();
      if (!mounted) return;
      final update = await AppScope.of(context).repository.checkUpdate(current);
      if (!mounted) return;
      if (update == null) {
        messenger.showSnackBar(SnackBar(content: Text(tr('已是最新版本，无需忽略'))));
        return;
      }
      await store.setIgnoredUpdate(update.version);
      if (mounted) {
        messenger.showSnackBar(
          SnackBar(content: Text(tr('已忽略 {0}，启动不再提示此版本', [update.version]))),
        );
      }
    } catch (_) {
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text(tr('检查更新失败，请稍后再试'))));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ignored = widget.store.ignoredUpdate;
    return SettingsTile(
      title: tr('忽略此版本'),
      subtitle: ignored.isEmpty
          ? tr('启动不再提示当前最新版；有更新的版本仍会提示')
          : tr('已忽略 {0}，点按取消忽略', [ignored]),
      value: _busy ? tr('检查中') : null,
      busy: _busy,
      onTap: _tap,
    );
  }
}

/// 红果模块手动检查（310）：副标题常显当前模块版本与上次
/// 检查时间/结论（自动检查也刷新，native 落盘回读），点按
/// 结果区分已更新/已是最新/检查失败原因/探活回滚，不再
/// 把已最新与失败混成一句。
class _HongguoUpdateTile extends StatefulWidget {
  const _HongguoUpdateTile();

  @override
  State<_HongguoUpdateTile> createState() => _HongguoUpdateTileState();
}

class _HongguoUpdateTileState extends State<_HongguoUpdateTile> {
  var _busy = false;
  var _loaded = false;
  BundledModuleUpdateResult? _result;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loaded) return;
    _loaded = true;
    AppScope.of(context).repository.bundledModuleUpdateStatus().then((result) {
      if (mounted) setState(() => _result = result);
    }, onError: (_) {});
  }

  String _statusText(BundledModuleUpdateResult result) =>
      switch (result.status) {
        BundledModuleUpdateStatus.updated => tr('已更新'),
        BundledModuleUpdateStatus.latest => tr('已是最新'),
        BundledModuleUpdateStatus.failed => tr('检查失败'),
        BundledModuleUpdateStatus.rolledBack => tr('新版不可用，已保留上一版'),
        BundledModuleUpdateStatus.skipped => tr('未检查'),
        BundledModuleUpdateStatus.never => tr('未检查'),
      };

  String get _subtitle {
    final result = _result;
    if (result == null) return tr('点按检查内置红果站源新版');
    final version = result.currentVersion.isEmpty
        ? tr('当前版本未知')
        : tr('当前版本 {0}', [result.currentVersion]);
    final checkedAt = result.checkedAt;
    if (checkedAt == null) return '$version · ${tr('尚未检查过')}';
    String two(int value) => value.toString().padLeft(2, '0');
    final time =
        '${checkedAt.year}-${two(checkedAt.month)}-${two(checkedAt.day)} '
        '${two(checkedAt.hour)}:${two(checkedAt.minute)}';
    return '$version · ${tr('上次检查 {0}', [time])} · ${_statusText(result)}';
  }

  Future<void> _check() async {
    setState(() => _busy = true);
    String message;
    try {
      final result = await AppScope.of(
        context,
      ).repository.updateBundledModules();
      if (mounted) setState(() => _result = result);
      message = switch (result.status) {
        BundledModuleUpdateStatus.updated => tr('红果模块已更新到 {0}', [
          result.currentVersion,
        ]),
        BundledModuleUpdateStatus.latest => tr('红果模块已是最新（当前版本 {0}）', [
          result.currentVersion,
        ]),
        BundledModuleUpdateStatus.rolledBack => tr('红果模块更新未生效：{0}', [
          result.message,
        ]),
        BundledModuleUpdateStatus.failed => tr('红果模块检查失败，已保留当前版本 {0}：{1}', [
          result.currentVersion,
          result.message,
        ]),
        BundledModuleUpdateStatus.skipped || BundledModuleUpdateStatus.never =>
          result.message.isEmpty
              ? tr('红果模块未检查更新')
              : tr('红果模块未检查更新：{0}', [result.message]),
      };
    } catch (failure) {
      message = tr('红果模块检查失败：{0}', [failure]);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  @override
  Widget build(BuildContext context) => SettingsTile(
    title: tr('检查红果模块更新'),
    subtitle: _subtitle,
    value: _busy ? tr('检查中') : null,
    busy: _busy,
    onTap: _check,
  );
}

class _BackupCard extends StatefulWidget {
  const _BackupCard({required this.store});
  final LocalStore store;

  @override
  State<_BackupCard> createState() => _BackupCardState();
}

class _BackupCardState extends State<_BackupCard> {
  var _busy = false;

  Future<void> _run(Future<String?> Function() task) async {
    setState(() => _busy = true);
    String? message;
    try {
      message = await task();
    } catch (failure) {
      message = '$failure';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (message != null && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final admin = widget.store.profile.admin;
    return SettingsCard(
      children: [
        SettingsTile(
          title: tr('导出备份'),
          subtitle: admin
              ? tr(
                  '包含本地用户、追剧、观看记录、收藏、设置、站源开关和已安装模块清单；不含视频文件、影视配置地址、py/js 脚本、mihomo 订阅与 WebDAV 密码',
                )
              : adminOnly,
          enabled: admin,
          busy: _busy,
          onTap: () => _run(() => exportBackupFile(context, widget.store)),
        ),
        SettingsTile(
          title: tr('恢复备份'),
          subtitle: admin
              ? tr('替换本机的用户、追剧、观看记录、设置和站源开关，已下载视频保留，完成后可安装备份里的模块')
              : adminOnly,
          enabled: admin,
          busy: _busy,
          onTap: () => _run(() => restoreBackupFile(context, widget.store)),
        ),
      ],
    );
  }
}

class _RenderingTile extends StatefulWidget {
  const _RenderingTile();

  @override
  State<_RenderingTile> createState() => _RenderingTileState();
}

class _RenderingTileState extends State<_RenderingTile> {
  bool? _compatible;

  @override
  void initState() {
    super.initState();
    AppDevice.compatibleRendering().then((value) {
      if (mounted) setState(() => _compatible = value);
    });
  }

  Future<void> _switch(bool enabled) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(enabled ? tr('开启兼容渲染模式？') : tr('关闭兼容渲染模式？')),
        content: Text(tr('需要重启应用才能生效，正在进行的下载会中断。')),
        actions: [
          FocusRing(
            radius: 20,
            child: FilledButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: TextButton(
              style: TextButton.styleFrom(
                foregroundColor: Theme.of(context).colorScheme.error,
              ),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('立即重启')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    if (!await AppDevice.setCompatibleRendering(enabled) && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('兼容渲染模式未能保存，请重试'))));
    }
  }

  @override
  Widget build(BuildContext context) => SwitchTile(
    title: tr('兼容渲染模式'),
    subtitle: tr('改用 Skia 渲染（关闭 Impeller），用于换了解码方式仍没有画面的设备'),
    value: _compatible ?? false,
    busy: _compatible == null,
    onChanged: _switch,
  );
}

/// 版本号连点 7 次变身：提示变身成功并自动重启，
/// 模块其他功能（运行时/仓库与接口/热加载）重启后出现；
/// 再连点 7 次变回来并重启，可重复切换。
class _VersionTile extends StatefulWidget {
  const _VersionTile({required this.store, required this.version});
  final LocalStore store;
  final String version;

  @override
  State<_VersionTile> createState() => _VersionTileState();
}

/// 版本号连点计数（纯逻辑可单测）：2 秒窗口内连点，
/// 满 7 次触发变身/变回并清零；超时重新计数。三端
/// 同口径：手机触摸、TV 遥控 OK、PC 鼠标点击都走
/// SettingsTile onTap 进这里。
class VersionTapCounter {
  VersionTapCounter({
    this.threshold = 7,
    this.window = const Duration(seconds: 2),
  });

  final int threshold;
  final Duration window;
  var _taps = 0;
  DateTime? _lastTap;

  int get taps => _taps;

  /// 记一次点击，返回当前连点数；达到阈值返回
  /// [threshold] 并清零（下一次从 1 重新计）。
  int registerTap(DateTime now) {
    if (_lastTap == null || now.difference(_lastTap!) > window) {
      _taps = 0;
    }
    _lastTap = now;
    _taps++;
    if (_taps >= threshold) {
      _taps = 0;
      _lastTap = null;
      return threshold;
    }
    return _taps;
  }
}

class _VersionTileState extends State<_VersionTile> {
  final _counter = VersionTapCounter();
  var _switching = false;

  Future<void> _tap() async {
    if (_switching) return;
    final taps = _counter.registerTap(DateTime.now());
    if (taps < _counter.threshold) {
      // 连点进度反馈（第 3 次起）：PC 鼠标连点此前无任何
      // 反馈，用户不知道计数有没有生效。
      if (taps >= 3 && mounted) {
        final messenger = ScaffoldMessenger.of(context);
        messenger.hideCurrentSnackBar();
        messenger.showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 1),
            content: Text(
              widget.store.transformed
                  ? tr('再点 {0} 次变回普通模式', [_counter.threshold - taps])
                  : tr('再点 {0} 次开启模块功能', [_counter.threshold - taps]),
            ),
          ),
        );
      }
      return;
    }
    _switching = true;
    try {
      final transformed = await widget.store.toggleTransformed();
      if (!mounted) return;
      final canRestart =
          Platform.isAndroid ||
          Platform.isWindows ||
          Platform.isMacOS ||
          Platform.isLinux;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            tr(
              canRestart
                  ? (transformed ? '变身成功，正在重启' : '已变回，正在重启')
                  : (transformed ? '变身成功，请手动重启应用' : '已变回，请手动重启应用'),
            ),
          ),
        ),
      );
      if (!canRestart) return;
      await Future<void>.delayed(const Duration(milliseconds: 800));
      try {
        if (Platform.isAndroid) {
          await AppUpdater.restart();
        } else {
          // 重启前优雅关 Python 子进程，不留孤儿锁运行时文件；
          // 助手等本进程退出再拉新实例（Windows 单实例互斥，
          // 直接拉新 exe 会被旧进程挡掉，变身重启失效）。
          try {
            await DesktopPythonSpiderHost.disposeAll().timeout(
              const Duration(seconds: 3),
            );
          } catch (_) {}
          await spawnRestartHelper();
          exit(0);
        }
      } catch (_) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(tr('自动重启失败，请手动重启应用'))));
        }
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(tr('处理失败，请重试'))));
      }
    } finally {
      // 任何路径（失败/未挂载/不能自动重启）都复位，
      // 否则 _switching 卡 true 后连点 7 次再无反应。
      _switching = false;
    }
  }

  @override
  Widget build(BuildContext context) => SettingsTile(
    title: appName,
    subtitle: appTagline,
    value: widget.version.isEmpty ? tr('版本未知') : tr('版本 {0}', [widget.version]),
    onTap: _tap,
  );
}

class _Note extends StatelessWidget {
  const _Note(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
        color: glassDarkOf(context)
            ? V3.textTertiary
            : Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  );
}

class _ProxyDialog extends StatefulWidget {
  const _ProxyDialog({required this.initial, required this.store});
  final String initial;
  final LocalStore store;

  @override
  State<_ProxyDialog> createState() => _ProxyDialogState();
}

class _ProxyDialogState extends State<_ProxyDialog> {
  late final _address = TextEditingController(text: widget.initial);
  String? _error;

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  void _submit() {
    final address = _address.text.trim();
    // TV 非空但协议不对不保存：写明后果、保留已输入可改，
    // 不把坏代理静默存下去导致全站连不上。手机口径不变。
    if (AppScope.of(context).television &&
        address.isNotEmpty &&
        !RegExp(r'^(https?|socks5)://').hasMatch(address)) {
      setState(() => _error = tr('代理地址无效，未保存：原代理不变，已输入保留，可改后再保存'));
      return;
    }
    // 空地址也保存（清空代理），取消才返回 null。
    Navigator.pop(context, address);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('代理地址')),
    content: SizedBox(
      width: 420,
      child: FormTextField(
        controller: _address,
        autofocus: true,
        url: true,
        // 309 TV 代理长地址手动输入+扫码钮；手机提交
        // 回填走确定逻辑直接保存。
        scanStore: widget.store,
        scanTitle: tr('发送代理地址到糖果'),
        scanHint: tr('粘贴代理地址（http/https/socks5），点发送后填入电视并保存。'),
        scanPlaceholder: 'http://127.0.0.1:7890',
        scanValidate: (text) =>
            RegExp(r'^(https?|socks5)://[^/\s]+').hasMatch(text),
        scanInvalidMessage: tr('代理地址不对，填 http、https 或 socks5 开头的地址'),
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          hintText: 'http://127.0.0.1:7890',
          helperText: tr('支持 HTTP、HTTPS、SOCKS5'),
          errorText: _error,
          errorMaxLines: 2,
        ),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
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
      FocusRing(
        radius: 20,
        child: FilledButton(onPressed: _submit, child: Text(tr('保存'))),
      ),
    ],
  );
}

/// 播放偏好卡头：38 方圆角彩色图标 + 17 粗标题 + 13 灰副题 + 右值灰胶囊。
class _PrefHeader extends StatelessWidget {
  const _PrefHeader({
    required this.icon,
    required this.color,
    required this.title,
    required this.subtitle,
    this.value,
    this.compact = false,
  });
  final IconData icon;
  final Color color;
  final String title;
  final String subtitle;
  final String? value;

  /// 手机窄屏横排：去图标、标题与值同行，说明小字在下。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final dark = glassDarkOf(context);
    if (compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 3,
        children: [
          Row(
            spacing: 6,
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (value case final value?)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: dark ? V3.glassCard : null,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    value,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
            ],
          ),
          Text(
            subtitle,
            style: TextStyle(
              fontSize: 11,
              height: 1.3,
              color: dark ? V3.textTertiary : null,
            ),
          ),
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 12,
      children: [
        Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            color: color.withValues(alpha: dark ? 0.22 : 0.14),
            borderRadius: BorderRadius.circular(11),
          ),
          child: Icon(icon, size: 17, color: color),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 3,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.3,
                  color: dark ? V3.textTertiary : null,
                ),
              ),
            ],
          ),
        ),
        if (value case final value?)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            decoration: BoxDecoration(
              color: dark ? V3.glassCard : null,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              value,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
            ),
          ),
      ],
    );
  }
}

/// 播放偏好 chips：与全站胶囊同档（高 30 / 字 12）；选中白底黑字。
/// 整排挂锚点、选中 chip 带 selected 语义：进详情首落点与
/// 搜索定位落当前值 chip，不落无意义的首 chip（如 0.5×）。
class _PrefChips<T> extends StatelessWidget {
  const _PrefChips({
    required this.anchorId,
    required this.options,
    required this.value,
    required this.onChanged,
    this.compact = false,
  });
  final String anchorId;
  final Map<T, String> options;
  final T value;
  final ValueChanged<T> onChanged;

  /// 手机窄屏横排小按钮。
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final dark = glassDarkOf(context);
    return SettingsItemAnchor(
      id: anchorId,
      child: Wrap(
        spacing: compact ? 6 : V3.chipGap,
        runSpacing: compact ? 6 : V3.chipGap,
        children: [
          for (final option in options.entries)
            Semantics(
              selected: option.key == value,
              child: FocusRing(
                radius: 999,
                child: Material(
                  color: option.key == value
                      ? V3.pillWhite
                      : dark
                      ? V3.glassCard
                      : Colors.black.withValues(alpha: 0.05),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999),
                    side: BorderSide(
                      color: option.key == value
                          ? Colors.transparent
                          : dark
                          ? V3.glassCardBorder
                          : Colors.black.withValues(alpha: 0.08),
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => onChanged(option.key),
                    // 焦点框/点击区保留最小内边距与最小宽，不贴字
                    // 收缩到文字宽度（282 审计 P2）。
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        minWidth: compact ? 48 : 64,
                        minHeight: compact ? 28 : V3.chipHeight,
                      ),
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: compact ? 12 : V3.chipPaddingH,
                          vertical: 4,
                        ),
                        child: Center(
                          widthFactor: 1,
                          child: Text(
                            option.value,
                            style: TextStyle(
                              fontSize: V3.fontChip,
                              fontWeight: FontWeight.w600,
                              color: option.key == value
                                  ? V3.onPillWhite
                                  : dark
                                  ? V3.textPrimary
                                  : null,
                            ),
                          ),
                        ),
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
}
