# 红果兜底源监控与手动喂通道

糖果红果三层：包内内置模块 + 热更新通道
（`docs/v1/modules/hongguo/latest.json`，sha256 校验、失败回滚）
+ 每日从主源 Xanerix/guoapp 的 APK 提取新模块同步。
通道机制不变，本页只管主源断粮时怎么办。

## 监控报警（自动）

每日同步工作流（`.github/workflows/hongguo-module.yml`，
北京时间 05:30）同步后跑 `scripts/hongguo_upstream_watch.py`：

- 主源最新 APK 资产超过 14 天没更新，或主源查不到 APK：
  本次工作流变红报警（仓库 Issues 已禁用，靠 GitHub
  Actions 失败通知），摘要带主源/兜底源新鲜度和当前版本。
- 同步步骤本身失败（提取/补丁锚点/校验红）：同样变红，
  摘要里能看到监控报告，不再静默。
- 主源恢复新鲜后下一次运行自动变绿，无需手动关报警。

阈值依据：主源 pre-release APK 约每周滚动更新
（2026-12-17 资产、12-24 检查距今约 6 天），14 天不误报。

## 手动喂通道（主源断粮且红果已失效时）

兜底源 Mnyyds/guoapp 与糖果同源同架构，APK 里同样嵌
`libduanju_core.so` 红果模块。2026-12-24 实测 dry-run：
能切出模块，版本 1.0.18-DQ（本地 1.0.16），
但其 main.js 结构与糖果本地补丁锚点不符。

在 GitHub Actions 手动运行「Sync hongguo module」，
填输入：

- `source_repo`：`Mnyyds/guoapp`
- `skip_local_patches`：`true`（锚点不符时应急跳过；
  真1080/账号同步/官方榜单/剧评降级，播放优先恢复）
- `force_same`：同版本也要覆盖时才填 `true`，永不降级

或本地执行：

```bash
python3 scripts/sync_hongguo_module.py --repo Mnyyds/guoapp --skip-local-patches --dry-run
python3 scripts/sync_hongguo_module.py --repo Mnyyds/guoapp --skip-local-patches
python3 scripts/check_hongguo_channel.py
```

写入后脚本自带 Go 模块解析测试，发布到通道并提交；
老用户下次启动/定期检查自动热更新，不用发新版。
事后必须修 `scripts/hongguo_local_patches.py` 锚点，
再同步一版把降级功能补回。

## 不做的事

- 不自动切换兜底源：同源同协议，官方封协议一起断；
  自动切换只会把未验证模块推给全部老用户。
- 不接 Mnyyds 做双活：它没有热更新通道、靠发版覆盖，
  耐久弱于糖果，无收益（2026-12-24 审计结论）。
- 主源健康时不要手动喂兜底源：补丁降级得不偿失。
