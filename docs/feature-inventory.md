# 功能清单（与上游 Xanerix/guoapp 的差异，自动同步保护范围）

自动同步合并时，以下自有功能与 UI 必须保留；上游改动自动进来，
冲突时停下人工处理。UI 按效果图合并方案，旧手动 UI 代码不作参考。

## 保留功能（2.1.14 后，非 UI）
- 应用内更新：权限引导、断点续传（.part + Range）、镜像线路速度判定、
  装完拉起/通知（lib/app_updater.dart、UpdaterBridge.kt、UpdateReceiver.kt）
- 整集本地缓存：单集 ≤15 分钟后台整集缓存（playback_preloader/session）
- 预加载：深度自适应、多槽位、15 秒有效播放闸门（playback_preloader.dart）
- 分类快照：本地快照先行、并发加载（source_catalog.dart）
- 模块差异化安装/导出、热加载（ui/modules/module_export.dart、module_hotload.dart）
- 模块包公共下载目录 Download/Candy/modules（MediaStore）
- 红果内置模块与同步脚本（bundled-modules/hongguo、scripts/sync_hongguo_module.py）
- 下载页与更新清单生成（scripts/build_pages.py、docs/）
- 每日上游自动同步（.github/workflows/sync-upstream.yml）

## 保留 UI（效果图合并方案）
- lib/ui/v3/：tokens、首页（品牌头+搜索+Hero 卡+继续观看+推荐）、糖果球启动页
- 详情玻璃层/渐变播放钮、发现胶囊分类、竖屏播放玻璃面板
- 电视 V3 首页焦点、PC/平板 V3 侧栏、悬浮玻璃底栏
- 皮肤/色板与 ChipInk（ui/theme/app_skin.dart、chip_ink.dart）

## 验收
- 合并后 checks（analyze+测试）与全平台编译必须通过才发布
- 功能逐项对照本清单，入口丢失算合并失败
