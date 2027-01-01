#!/usr/bin/env python3
"""红果模块本地补丁：同步上游后重放，避免本地优化被覆盖冲掉。

sync_hongguo_module.py 从上游 APK 切出 main.js 后调用 apply()；
每条补丁用严格锚点替换，锚点找不到且补丁标记不存在时抛错，
同步脚本据此中止写盘，绝不静默丢补丁。若上游将来原生实现
同等功能（标记已存在），对应补丁自动跳过。

当前补丁：
- 真1080：单集模型只下发 720 时，用 fallback_api 按
  definition=4 + codec_type=1 直取 1920×1080（退 codec 3 / definition 7）。
- 账号同步：scripts/hongguo_account_patch.js 整段注入 main.js 并导出
  account 命令，manifest 补 account 能力（apply_manifest）。
- 官方榜单：scripts/hongguo_ranking_patch.js 整段注入 main.js，
  上游网页抓取版 rankingPage 改名为 rankingPageLegacyWeb 作热播
  回退，manifest rankings 声明官方榜单（apply_manifest）。
- 剧评：scripts/hongguo_reviews_patch.js 整段注入 main.js 并导出
  reviews 命令（官方评论接口整剧剧评，游标分页），appRequest 评论
  请求头改为按 options 取 comment_source/server_channel（弹幕默认
  不变），manifest 补 reviews 能力（apply_manifest）。
"""

from __future__ import annotations

import json
from pathlib import Path

MARKER = "真1080（本地补丁"

PATCHES: list[tuple[str, str]] = [
    (
        r'''function fallbackAddress(endpoint, codecType) {
  const pattern = /([?&])codec_type=[^&]*/;
  return pattern.test(endpoint)
    ? endpoint.replace(pattern, "$1codec_type=" + codecType)
    : endpoint + (endpoint.includes("?") ? "&" : "?") + "codec_type=" + codecType;
}''',
        r'''function fallbackAddress(endpoint, codecType, definition) {
  const setParam = (url, name, value) => {
    const pattern = new RegExp("([?&])" + name + "=[^&]*");
    return pattern.test(url)
      ? url.replace(pattern, "$1" + name + "=" + value)
      : url + (url.includes("?") ? "&" : "?") + name + "=" + value;
  };
  let address = setParam(endpoint, "codec_type", codecType);
  if (definition) {
    address = setParam(address, "definition", definition);
  }
  return address;
}''',
    ),
    (
        'const ignored = new Set(["codec_type", "t",',
        'const ignored = new Set(["codec_type", "definition", "t",',
    ),
    (
        "function fetchFallbackPlay(endpoint, codecType, deadline) {",
        "function fetchFallbackPlay(endpoint, codecType, deadline, definition) {",
    ),
    (
        "const address = fallbackAddress(endpoint, codecType);",
        "const address = fallbackAddress(endpoint, codecType, definition);",
    ),
    (
        r'''  if (!hasMissingUnsupportedQuality(model, primary)) {
    return primary;
  }
  try {
    return mergeMediaVariants(primary, fallbackMedia(model, new Error("红果部分清晰度为不支持的编码"), budget));
  } catch (error) {
    return primary;
  }
}''',
        r'''  let result = primary;
  if (hasMissingUnsupportedQuality(model, primary)) {
    try {
      result = mergeMediaVariants(primary, fallbackMedia(model, new Error("红果部分清晰度为不支持的编码"), budget));
    } catch (error) {
      result = primary;
    }
  }
  // 真1080（本地补丁，同步上游时由 scripts/hongguo_local_patches.py 重放）：
  // 单集模型默认只按 device_level 下发 720P，最高档不足 1080 时用模型自带
  // fallback_api 显式协商 definition=4 直取 1920×1080，失败保持原档位。
  const top = Math.max(0, ...(Array.isArray(result.variants) ? result.variants : [result])
    .map((variant) => variant.quality || 0));
  if (top > 0 && top < 1080) {
    try {
      result = mergeMediaVariants(result, hdFallbackMedia(model, top, budget));
    } catch (error) {
      // 高清补充失败不影响已取到的档位。
    }
  }
  return result;
}

function hdFallbackMedia(model, currentTop, budget) {
  const endpoint = mapString(nested(model, "fallback_api"), "fallback_api");
  if (endpoint === "") {
    throw new Error("红果模型未提供 fallback_api");
  }
  const deadline = budget ? budget.deadline : undefined;
  let lastError = null;
  // definition=4 + codec_type=1 => 1080P H.265；依次退 codec 3、definition 7。
  for (const [codecType, definition] of [["1", "4"], ["3", "4"], ["1", "7"]]) {
    try {
      const data = fetchFallbackPlay(endpoint, codecType, deadline, definition);
      const media = selectAppMedia({ video_list: fallbackVariants(data), video_duration: mapString(data, "video_duration") });
      const variants = (Array.isArray(media.variants) ? media.variants : [media])
        .filter((variant) => variant.quality > currentTop);
      if (variants.length > 0) {
        return Object.assign({}, variants[0], { variants });
      }
      lastError = new Error("红果备用线路未返回更高清晰度");
    } catch (error) {
      if (hasErrorFlag(error, "timeout") || hasErrorFlag(error, "backoff")) {
        throw error;
      }
      lastError = error;
    }
  }
  throw lastError || new Error("红果真1080补充失败");
}''',
    ),
]


ACCOUNT_MARKER = "红果账号同步（本地补丁"


def _apply_account(code: str) -> str:
    if ACCOUNT_MARKER in code:
        return code
    patch = (
        Path(__file__).with_name("hongguo_account_patch.js")
        .read_text(encoding="utf-8")
        .rstrip()
    )
    anchor = "module.exports = {"
    if code.count(anchor) != 1:
        raise SystemExit(
            "账号补丁锚点不匹配（上游 main.js 结构已变），"
            "请更新 scripts/hongguo_local_patches.py 后再同步"
        )
    code = code.replace(anchor, patch + "\n\n" + anchor)
    export_anchor = "  restoreCatalogState,\n};"
    if code.count(export_anchor) != 1:
        raise SystemExit(
            "账号补丁导出锚点不匹配（上游 main.js 结构已变），"
            "请更新 scripts/hongguo_local_patches.py 后再同步"
        )
    return code.replace(export_anchor, "  restoreCatalogState,\n  account,\n};")


RANKING_MARKER = "红果官方榜单（本地补丁"


def _apply_ranking(code: str) -> str:
    if RANKING_MARKER in code:
        return code
    # 上游网页抓取版改名保留作热播回退，新 rankingPage 由补丁提供；
    # 两个锚点都必须恰好出现一次，否则上游结构已变、中止同步。
    legacy_anchor = "function rankingPage(boardId, page) {"
    if code.count(legacy_anchor) != 1 or "rankingPageLegacyWeb" in code:
        raise SystemExit(
            "官方榜单补丁锚点不匹配（上游 main.js 结构已变），"
            "请更新 scripts/hongguo_local_patches.py 后再同步"
        )
    code = code.replace(
        legacy_anchor, "function rankingPageLegacyWeb(boardId, page) {"
    )
    patch = (
        Path(__file__).with_name("hongguo_ranking_patch.js")
        .read_text(encoding="utf-8")
        .rstrip()
    )
    anchor = "module.exports = {"
    if code.count(anchor) != 1:
        raise SystemExit(
            "官方榜单补丁注入锚点不匹配（上游 main.js 结构已变），"
            "请更新 scripts/hongguo_local_patches.py 后再同步"
        )
    return code.replace(anchor, patch + "\n\n" + anchor)


REVIEWS_MARKER = "红果剧评（本地补丁"


def _apply_reviews(code: str) -> str:
    if REVIEWS_MARKER in code:
        return code
    # 评论请求头按 options 区分弹幕/剧评（默认弹幕 601/1000 不变）；
    # 两个锚点都必须恰好出现一次，否则上游结构已变、中止同步。
    header_anchor = (
        '      headers["Comment-Source"] = "601";\n'
        '      headers["Server-Channel"] = "1000";'
    )
    if code.count(header_anchor) != 1:
        raise SystemExit(
            "剧评补丁请求头锚点不匹配（上游 main.js 结构已变），"
            "请更新 scripts/hongguo_local_patches.py 后再同步"
        )
    code = code.replace(
        header_anchor,
        '      headers["Comment-Source"] = String(options.commentSource || 601);\n'
        '      headers["Server-Channel"] = String(options.serverChannel || 1000);\n'
        '      if (options.commentSource) {\n'
        '        headers["lc"] = "101";\n'
        "      }",
    )
    patch = (
        Path(__file__).with_name("hongguo_reviews_patch.js")
        .read_text(encoding="utf-8")
        .rstrip()
    )
    anchor = "module.exports = {"
    if code.count(anchor) != 1:
        raise SystemExit(
            "剧评补丁注入锚点不匹配（上游 main.js 结构已变），"
            "请更新 scripts/hongguo_local_patches.py 后再同步"
        )
    code = code.replace(anchor, patch + "\n\n" + anchor)
    export_anchor = "  account,\n};"
    if code.count(export_anchor) != 1:
        raise SystemExit(
            "剧评补丁导出锚点不匹配（上游 main.js 结构已变），"
            "请更新 scripts/hongguo_local_patches.py 后再同步"
        )
    return code.replace(export_anchor, "  account,\n  reviews,\n};")


def apply(code: str) -> str:
    """对上游切出的 main.js 重放本地补丁；已含补丁则原样返回。"""
    # 上游 2027-01-01 起 main.js 改 CRLF 换行，锚点按 LF 写，
    # 先归一化再匹配，产出也统一 LF（与既有内置模块一致）。
    code = code.replace("\r\n", "\n").replace("\r", "\n")
    if MARKER not in code:
        for old, new in PATCHES:
            if code.count(old) != 1:
                raise SystemExit(
                    "本地补丁锚点不匹配（上游 main.js 结构已变），"
                    "请更新 scripts/hongguo_local_patches.py 后再同步：\n" + old[:120]
                )
            code = code.replace(old, new)
    return _apply_reviews(_apply_ranking(_apply_account(code)))


# 官方榜单声明：内容组（全部/真人/漫剧/AI/系列剧/角色）×
# 各组真实可得的榜单，description 为接口口径文案（去掉每日
# 更新日期前缀，运行时 updatedText 带接口原文）。末尾旧四
# 热播榜 id 保留兼容老缓存/入口，应用分组展示时隐藏 legacy
# 组。2026-12-23 实测官方 selector 目录补过期声明：真人/
# 漫剧/AI 臻果榜、系列剧推荐/新季榜、角色星光榜（角色组
# 官方无子榜无口径文案，description 为星光值口径说明，
# 运行时无 updatedText 时回退此文案）。
_RANKING_GROUPS = [
    ("all", "全部", [
        ("ranklist_hot_sc", "推荐榜", "基于红果观看/互动以及个人兴趣排序"),
        ("ranklist_hot_play_sc", "热播榜", "基于红果内观看/互动等综合热度排序"),
        ("ranklist_prestige", "臻果榜", "根据红果已开分的所有剧集评分排序"),
        ("ranklist_subscribe", "预约榜", "基于红果预约/播放等综合期待值排序"),
        ("ranklist_new_rank_sc", "新剧榜", "红果上架5天内的剧集热度排名"),
        ("ranklist_hot_search_sc", "热搜榜", "基于红果观看/互动以及个人兴趣排序"),
        ("ranklist_chase_update", "追更榜", "基于红果近七天追更人数排序"),
        ("ranklist_must_watch", "必看榜", "2025年后的剧集回溯新版最高热度值排序"),
        ("ranklist_followed", "收藏榜", "基于红果累计收藏人数进行排序"),
    ]),
    ("human", "真人剧", [
        ("human_hot_sc", "推荐榜", "基于红果观看/互动以及个人兴趣排序"),
        ("human_hot_play", "热播榜", "基于红果内观看/互动等综合热度排序"),
        ("human_prestige", "臻果榜", "根据红果已开分真人剧评分排序"),
        ("human_new_rank", "新剧榜", "红果上架5天内的剧集热度排名"),
        ("human_subscribe", "预约榜", "基于红果预约/播放等综合期待值排序"),
        ("human_hot_search", "热搜榜", "基于红果观看/互动以及个人兴趣排序"),
        ("human_must_watch", "必看榜", "2025年后的剧集回溯新版最高热度值排序"),
        ("human_followed", "收藏榜", "基于红果累计收藏人数进行排序"),
    ]),
    ("comic_series_rank", "漫剧", [
        ("comic_series_hot_rank", "推荐榜", "基于红果观看/互动以及个人兴趣排序"),
        ("comic_series_hot_play", "热播榜", "基于红果内观看/互动等综合热度排序"),
        ("comic_series_prestige", "臻果榜", "根据红果已开分漫剧评分排序"),
        ("comic_series_new_rank", "新剧榜", "红果上架5天内的剧集热度排名"),
        ("comic_series_subscribe", "预约榜", "基于红果预约/播放等综合期待值排序"),
        ("comic_series_hot_search", "热搜榜", "基于红果观看/互动以及个人兴趣排序"),
    ]),
    ("ai_playlet", "AI剧", [
        ("ai_playlet_hot_sc", "推荐榜", "基于红果观看/互动以及个人兴趣排序"),
        ("ai_playlet_hot_play", "热播榜", "基于红果内观看/互动等综合热度排序"),
        ("ai_playlet_prestige", "臻果榜", "根据红果已开分AI剧评分排序"),
        ("ai_playlet_new_rank", "新剧榜", "红果上架5天内的剧集热度排名"),
        ("ai_playlet_subscribe", "预约榜", "基于红果预约/播放等综合期待值排序"),
        ("ai_playlet_hot_search", "热搜榜", "基于红果观看/互动以及个人兴趣排序"),
        ("ai_playlet_must_watch", "必看榜", "2025年后的剧集回溯新版最高热度值排序"),
        ("ai_playlet_followed", "收藏榜", "基于红果累计收藏人数进行排序"),
    ]),
    ("series_album", "系列剧", [
        ("series_album_hot_sc", "推荐榜", "基于红果观看/互动以及个人兴趣排序"),
        ("series_album_new_rank", "新季榜", "基于系列剧新季热度值排序"),
    ]),
    ("character", "角色", [
        ("starlight", "星光榜", "基于红果角色星光值排序"),
    ]),
]

_LEGACY_RANKINGS = [
    ("hongguo-hot", "总热播榜", "红果观看、互动等综合热度；每日更新。"),
    ("hongguo-real", "真人剧榜", "红果真人剧热播榜；每日更新。"),
    ("hongguo-comic", "漫剧榜", "红果漫剧热播榜；每日更新。"),
    ("hongguo-ai", "AI剧榜", "红果 AI 剧热播榜；每日更新。"),
]


def _ranking_declarations() -> list[dict]:
    declarations = [
        {
            "id": f"hongguo-rank:{group}:{sub}",
            "name": name,
            "description": description,
            "group": group,
            "groupName": group_name,
        }
        for group, group_name, boards in _RANKING_GROUPS
        for sub, name, description in boards
    ]
    declarations += [
        {
            "id": board_id,
            "name": name,
            "description": description,
            "group": "legacy",
            "groupName": "热播",
        }
        for board_id, name, description in _LEGACY_RANKINGS
    ]
    return declarations


def apply_manifest(manifest: str) -> str:
    """给上游 manifest 补 account 能力与官方榜单声明；已含则原样返回。"""
    data = json.loads(manifest)
    capabilities = data.get("capabilities")
    if not isinstance(capabilities, list):
        raise SystemExit("上游 manifest capabilities 结构已变，请更新本地补丁后再同步")
    changed = False
    for capability in ("account", "rankings", "reviews"):
        if capability not in capabilities:
            capabilities.append(capability)
            changed = True
    declarations = _ranking_declarations()
    if data.get("rankings") != declarations:
        data["rankings"] = declarations
        changed = True
    if not changed:
        return manifest
    return json.dumps(data, ensure_ascii=False, indent=2) + "\n"
