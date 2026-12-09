#!/usr/bin/env python3
"""红果模块本地补丁：同步上游后重放，避免本地优化被覆盖冲掉。

sync_hongguo_module.py 从上游 APK 切出 main.js 后调用 apply()；
每条补丁用严格锚点替换，锚点找不到且补丁标记不存在时抛错，
同步脚本据此中止写盘，绝不静默丢补丁。若上游将来原生实现
同等功能（标记已存在），对应补丁自动跳过。

当前补丁：
- 真1080：单集模型只下发 720 时，用 fallback_api 按
  definition=4 + codec_type=1 直取 1920×1080（退 codec 3 / definition 7）。
"""

from __future__ import annotations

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


def apply(code: str) -> str:
    """对上游切出的 main.js 重放本地补丁；已含补丁则原样返回。"""
    if MARKER in code:
        return code
    for old, new in PATCHES:
        if code.count(old) != 1:
            raise SystemExit(
                "本地补丁锚点不匹配（上游 main.js 结构已变），"
                "请更新 scripts/hongguo_local_patches.py 后再同步：\n" + old[:120]
            )
        code = code.replace(old, new)
    return code
