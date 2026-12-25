// type4 远程 HTTP 接口站适配器（TVBox/FongMi type=4 + 苹果CMS provide JSON）。
// 由糖果内置生成为 catvod-js 模块的 main.js：接口地址与站点配置经
// manifest 的 catvod 段注入 init(extend)，不下载任何第三方代码，全端可跑。
// 协议面（各站实现不一，逐项做容忍与降级，首选形态失败再试备选形态）：
//   首页/分类  GET {api}?ac=list&pg=1        -> {class, list, filters}
//   分类列表   GET {api}?ac=videolist&t=&pg=&ext=base64(筛选JSON)
//              &f=筛选JSON 双发（备选 ac=list）；筛选时 ext 位给
//              筛选 base64，站点 ext 不占位（无筛选才透传站点 ext）
//   搜索       GET {api}?ac=videolist&wd=&pg=（备选 wd / ac=list&wd
//              / ac=detail&wd，videolist 优先命中标准 CMS）
//   详情       GET {api}?ac=detail&ids=      （备选 ac=videolist&ids / id=）
//   播放       GET {api}?ac=play&flag=&id=   -> {parse, url, header, jx}
//              无播放接口时：直链 parse=0；playUrl 前缀或网页 parse=1 交宿主嗅探。
// ext 透传：字符串原样、对象/数组序列化、数字/布尔转文本，一律以
// &ext=<url编码> 附在每个接口请求上（api 自带 ext 参数时不重复添加）；
// 同时本地解析 ext 里的 headers/ua/filters，ext 为地址时拉一次筛选配置
// （相对路径 Go 侧已按配置地址补全，JS 侧再兜底按 api 地址解析）。
import {Spider} from "catvod";

function t4Str(value) {
  return value === undefined || value === null ? "" : String(value);
}
function t4Obj(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}
function t4Num(value) {
  const number = Number(value);
  return isFinite(number) ? number : 0;
}
// 页码归一：0/负数/非数字一律回第 1 页，避免把脏 pg 透传给接口。
function t4Page(value) {
  const page = parseInt(t4Str(value), 10);
  return page > 0 ? page : 1;
}
function t4First(obj, keys) {
  for (const key of keys) {
    if (obj && obj[key] !== undefined && obj[key] !== null && obj[key] !== "") {
      return obj[key];
    }
  }
  return undefined;
}

export default class Type4Spider extends Spider {
  init(extend) {
    let cfg = {};
    if (t4Obj(extend)) {
      cfg = extend;
    } else {
      try { cfg = JSON.parse(t4Str(extend)) || {}; } catch (_) { cfg = {}; }
      if (!t4Obj(cfg)) cfg = {};
    }
    this.api = t4Str(cfg.api || cfg.apiUrl).trim();
    if (this.api.startsWith("//")) this.api = "https:" + this.api;
    const hashAt = this.api.indexOf("#");
    if (hashAt >= 0) this.api = this.api.slice(0, hashAt);
    this.playUrl = t4Str(cfg.playUrl || cfg.play_url).trim();
    this.filterable = cfg.filterable;
    // 配置顶层 flags（vip 解析线路名）：播放 vipFlags 以它为准，
    // 宿主传入的 vipFlags 与它合并（保留任一来源的标记）。
    const rawFlags = cfg.flags !== undefined ? cfg.flags : cfg.vipFlags;
    this.flags = (Array.isArray(rawFlags) ? rawFlags
      : t4Str(rawFlags).split(","))
      .map((item) => t4Str(item).trim()).filter(Boolean);
    this.categories = (Array.isArray(cfg.categories) ? cfg.categories : [])
      .map((item) => t4Obj(item)
        ? t4Str(item.type_name || item.name || item.type_id || item.id)
        : t4Str(item))
      .map((item) => item.trim())
      .filter(Boolean);

    // ext 原样透传文本：字符串不改内容（仅去首尾空白），对象/数组序列化。
    const rawExt = cfg.ext;
    if (rawExt === undefined || rawExt === null || rawExt === "") {
      this.extText = "";
    } else if (typeof rawExt === "string") {
      this.extText = rawExt.trim();
    } else if (typeof rawExt === "object") {
      try { this.extText = JSON.stringify(rawExt); } catch (_) { this.extText = ""; }
    } else {
      this.extText = t4Str(rawExt);
    }
    // ext 本地解析：对象直接用；JSON 文本解析；地址形态拉筛选配置；
    // 其余字符串（token/加密串）只透传，不本地臆测。
    let ext = rawExt;
    this.extUrl = "";
    if (typeof ext === "string") {
      const text = ext.trim();
      if (text.startsWith("{") || text.startsWith("[")) {
        const parsed = this.parseJsonValue(text);
        ext = parsed === null ? {} : parsed;
      } else if (/^https?:\/\//i.test(text)) {
        this.extUrl = text;
        ext = {};
      } else if (this.isRelativeExtPath(text)) {
        // Go 侧已按配置地址补全相对 ext；走到这里说明未补全，按 api 兜底。
        this.extUrl = this.resolveUrl(text);
        ext = {};
      } else {
        ext = {};
      }
    }
    this.ext = t4Obj(ext) ? ext : {};
    // api_site 的 paichu 排除分类：ext.excludeCategories（数组或
    // 逗号串），homeContent 过滤掉这些分类 id。
    const rawExclude = this.ext.excludeCategories || this.ext.exclude ||
      this.ext.paichu;
    this.excludeCategories = new Set(
      (Array.isArray(rawExclude) ? rawExclude
        : t4Str(rawExclude).split(","))
        .map((item) => t4Str(item).trim()).filter(Boolean));
    // ext 只有糖果内部键（排除分类/详情主页）时不透传给接口，
    // 采集接口不认这种 ext，透传只添乱。
    if (t4Obj(rawExt) && Object.keys(rawExt).every((key) =>
        ["excludeCategories", "exclude", "paichu", "detailUrl"]
          .includes(key))) {
      this.extText = "";
    }
    if (!this.playUrl) {
      this.playUrl = t4Str(this.ext.playUrl || this.ext.play_url).trim();
    }
    // headers 透传：ext.headers/header 对象 + ext 顶层 ua/referer/cookie，
    // 以及宿主将来可能注入的 cfg.headers/cfg.ua（前向兼容）。
    this.headers = {};
    this.mergeHeaders(cfg.headers || cfg.header);
    this.mergeHeaders(this.ext.headers || this.ext.header);
    const ua = t4Str(cfg.ua || cfg.userAgent || this.ext.ua ||
      this.ext.userAgent || this.ext["User-Agent"]).trim();
    if (ua) this.headers["User-Agent"] = ua;
    const referer = t4Str(this.ext.referer || this.ext.Referer).trim();
    if (referer && !this.hasHeader(this.headers, "referer")) {
      this.headers.Referer = referer;
    }
    const cookie = t4Str(this.ext.cookie || this.ext.Cookie).trim();
    if (cookie && !this.hasHeader(this.headers, "cookie")) {
      this.headers.Cookie = cookie;
    }
    this.filters = this.filterable === 0 ? null
      : Array.isArray(ext) ? ext
      : (this.ext.filters || this.ext.filter || null);
    this.serverFilters = null; // 首页响应里带回的 filters，homeContent 时填充
    this.homeCache = null; // 首页响应短缓存（见 fetchHome）
    this.extLoaded = null;
    this.extFailedAt = 0;
  }

  // 与 Go 侧 isRelativeCatvodExtPath 同规则：只有明确的相对路径才当地址，
  // 加密串/token（含特殊字符或不以配置文件后缀结尾）不误判。
  isRelativeExtPath(text) {
    if (!text || text.includes("://")) return false;
    if (text.startsWith("./") || text.startsWith("../") || text.startsWith("/")) {
      return true;
    }
    if (/[\s+=&;:@#" '<>\\{}[\](),|^`]/.test(text)) return false;
    const path = text.split("?")[0].toLowerCase();
    return [".json", ".txt", ".xml", ".php"].some(
      (suffix) => path.endsWith(suffix) && path.length > suffix.length);
  }

  hasHeader(headers, lowerName) {
    return Object.keys(headers).some((key) => key.toLowerCase() === lowerName);
  }

  mergeHeaders(raw) {
    // header 形态容忍：对象 / JSON 文本 / "Key: Value" 多行文本 /
    // 字符串数组（站点 header 与 ext header 同口径透传）。
    let parsed = raw;
    if (typeof parsed === "string") {
      const asJson = this.parseJsonValue(parsed);
      if (t4Obj(asJson)) {
        parsed = asJson;
      } else {
        parsed = {};
        for (const line of t4Str(raw).split(/\r?\n/)) {
          const at = line.indexOf(":");
          if (at > 0) parsed[line.slice(0, at).trim()] = line.slice(at + 1).trim();
        }
      }
    }
    if (Array.isArray(parsed)) {
      const fromArray = {};
      for (const line of parsed) {
        const at = t4Str(line).indexOf(":");
        if (at > 0) {
          fromArray[t4Str(line).slice(0, at).trim()] =
            t4Str(line).slice(at + 1).trim();
        }
      }
      parsed = fromArray;
    }
    if (!t4Obj(parsed)) return;
    for (const key of Object.keys(parsed)) {
      const value = t4Str(parsed[key]).trim();
      if (!key.trim() || !value) continue;
      for (const existing of Object.keys(this.headers)) {
        if (existing.toLowerCase() === key.trim().toLowerCase()) {
          delete this.headers[existing];
        }
      }
      this.headers[key.trim()] = value;
    }
  }

  // 相对/协议相对地址按接口地址补全；data:/blob: 等非 http 形态原样返回。
  resolveUrl(value) {
    const text = t4Str(value).trim();
    if (!text) return "";
    if (/^(data|blob|magnet|thunder|ed2k):/i.test(text)) return text;
    try { return new URL(text, this.api).href; } catch (_) { return text; }
  }

  // ext 是地址时拉一次筛选配置（失败降级忽略，不阻断浏览；
  // 失败后 60 秒内不重试，避免每个请求都等 ext 地址超时）。
  loadExt() {
    if (!this.extUrl) return Promise.resolve();
    if (!this.extLoaded && Date.now() - this.extFailedAt > 60000) {
      this.extLoaded = this.net.req(this.extUrl, {
        headers: this.requestHeaders(), timeout: 15000,
      }).then((response) => {
        const data = this.parseJsonValue(response && response.content);
        if (Array.isArray(data)) {
          if (!this.filters && this.filterable !== 0) this.filters = data;
        } else if (t4Obj(data)) {
          if (!this.filters && this.filterable !== 0) {
            this.filters = data.filters || data.filter || data;
          }
          const before = Object.assign({}, this.headers);
          this.mergeHeaders(data.headers || data.header);
          for (const key of Object.keys(before)) this.headers[key] = before[key];
        }
      }).catch(() => {
        this.extLoaded = null;
        this.extFailedAt = Date.now();
      });
    }
    return this.extLoaded || Promise.resolve();
  }

  // 接口请求头：ext 头透传；未指定 UA 时用 FongMi/OkHttp UA，
  // 这类接口站多按影视客户端 UA 下发数据，浏览器 UA 可能拿到落地页。
  requestHeaders() {
    const headers = Object.assign({}, this.headers);
    if (!this.hasHeader(headers, "user-agent")) {
      headers["User-Agent"] = "okhttp/3.12.11";
    }
    if (!this.hasHeader(headers, "accept")) {
      headers.Accept = "application/json, text/plain, */*";
    }
    return headers;
  }

  // JSON 容忍解析：字符串化 JSON（可多层）、JSONP 包裹、前后杂质、
  // 顶层数组、尾逗号。解析不出返回 null，不抛错。
  parseJsonValue(content, depth) {
    const level = depth || 0;
    if (content === undefined || content === null) return null;
    if (typeof content === "object") return content;
    let text = t4Str(content).replace(/^﻿/, "").trim();
    if (!text) return null;
    try {
      const parsed = JSON.parse(text);
      if (typeof parsed === "string" && level < 3) {
        const inner = this.parseJsonValue(parsed, level + 1);
        return inner === null ? parsed : inner;
      }
      return parsed;
    } catch (_) {}
    const objAt = text.indexOf("{");
    const arrAt = text.indexOf("[");
    let start = -1;
    let end = -1;
    if (arrAt >= 0 && (objAt < 0 || arrAt < objAt)) {
      start = arrAt;
      end = text.lastIndexOf("]");
    } else if (objAt >= 0) {
      start = objAt;
      end = text.lastIndexOf("}");
    }
    if (start < 0 || end <= start) return null;
    text = text.slice(start, end + 1);
    try { return JSON.parse(text); } catch (_) {}
    try { return JSON.parse(text.replace(/,\s*([}\]])/g, "$1")); } catch (_) {}
    return null;
  }

  // 列表字段容忍：字符串化 JSON、对象映射（{id: vod}）、单个对象。
  asList(value) {
    let data = value;
    if (typeof data === "string") data = this.parseJsonValue(data);
    if (Array.isArray(data)) return data;
    if (t4Obj(data)) {
      if (data.vod_id !== undefined || data.vod_name !== undefined ||
          data.type_id !== undefined || data.type_name !== undefined) {
        return [data];
      }
      const keys = Object.keys(data).sort((a, b) => {
        const diff = t4Num(a) - t4Num(b);
        return diff !== 0 ? diff : (a < b ? -1 : 1);
      });
      return keys.map((key) => data[key]).filter((item) => t4Obj(item));
    }
    return [];
  }

  // 响应归一：顶层数组、data/result 包裹、list/class 字段别名与字符串化。
  normalizeData(raw) {
    let data = raw;
    if (Array.isArray(data)) {
      const isClass = data.length > 0 && data.every((item) => t4Obj(item) &&
        (item.type_name !== undefined || item.type_id !== undefined) &&
        item.vod_name === undefined);
      data = isClass ? {class: data, list: []} : {list: data};
    }
    if (!t4Obj(data)) return null;
    const wrapped = t4First(data, ["data", "result"]);
    if (wrapped !== undefined &&
        (Array.isArray(wrapped) || typeof wrapped === "string" ||
         (t4Obj(wrapped) && (wrapped.list !== undefined ||
          wrapped.class !== undefined || wrapped.url !== undefined)))) {
      const inner = this.normalizeData(
        typeof wrapped === "string" ? this.parseJsonValue(wrapped) : wrapped);
      if (inner) {
        const merged = Object.assign({}, data, inner);
        if (merged.code === undefined) merged.code = data.code;
        if (!merged.msg) merged.msg = data.msg;
        data = merged;
      }
    }
    const out = Object.assign({}, data);
    out.list = this.asList(t4First(data, ["list", "vodlist", "videos", "items"]));
    out.class = this.asList(
      t4First(data, ["class", "categories", "types", "type"]));
    const filters = t4First(data, ["filters", "filter"]);
    out.filters = typeof filters === "string"
      ? this.parseJsonValue(filters) : filters;
    return out;
  }

  hasPayload(data) {
    return data.list.length > 0 || data.class.length > 0 ||
      data.filters !== undefined && data.filters !== null ||
      t4Str(data.url) !== "" || t4Str(data.playUrl) !== "" ||
      t4Str(data.play_url) !== "";
  }

  async call(params, timeout) {
    if (!this.api) throw new Error("type4 站点缺少接口地址");
    await this.loadExt();
    const merged = Object.assign({}, params);
    // ext 透传：api 自带 ext 参数时尊重 api，不重复添加；
    // 但调用方显式给 ext（筛选 base64）时它占 ext 位，api
    // 预置 ext 与站点 ext 都不占位，避免重复参数服务端取错。
    let api = this.api;
    if (merged.ext !== undefined && /[?&]ext=/.test(api)) {
      const at = api.indexOf("?");
      const pairs = api.slice(at + 1).split("&")
        .filter((pair) => pair && !/^ext=/.test(pair));
      api = api.slice(0, at) + (pairs.length > 0 ? "?" + pairs.join("&") : "");
    } else if (this.extText && merged.ext === undefined &&
        !/[?&]ext=/.test(api)) {
      merged.ext = this.extText;
    }
    const query = Object.keys(merged)
      .filter((key) => merged[key] !== undefined && merged[key] !== null &&
        merged[key] !== "")
      .map((key) => encodeURIComponent(key) + "=" +
        encodeURIComponent(t4Str(merged[key])))
      .join("&");
    const joiner = api.endsWith("?") || api.endsWith("&") ? ""
      : api.includes("?") ? "&" : "?";
    const url = api + joiner + query;
    const response = await this.net.req(url, {
      headers: this.requestHeaders(), timeout: timeout || 20000,
    });
    const data = this.normalizeData(
      this.parseJsonValue(response && response.content));
    // 非 2xx 但带有效载荷的响应照常使用；无载荷才按 HTTP 错误降级重试。
    if (data && this.hasPayload(data)) return data;
    if (response && response.error) throw new Error(response.error);
    if (response && response.code &&
        (response.code < 200 || response.code >= 300)) {
      throw new Error("接口返回 HTTP " + response.code);
    }
    if (!data) {
      throw new Error("接口未返回 JSON 数据（该站可能不是 type4 JSON 接口）");
    }
    if (!this.hasPayload(data) && data.code !== undefined) {
      const code = t4Str(data.code).trim().toLowerCase();
      const ok = code === "1" || code === "200" || code === "success" ||
        code === "true";
      if (!ok) throw new Error(t4Str(data.msg) || "接口返回错误（code=" + code + "）");
    }
    return data;
  }

  // 依次尝试多种协议形态：命中 isGood 立即返回；都不命中时返回第一个
  // 成功响应（空结果也是结果）；全部抛错才抛第一个错误，由调用方降级。
  async attempts(variants, isGood, timeout) {
    let empty = null;
    let firstError = null;
    for (const params of variants) {
      try {
        const data = await this.call(params, timeout);
        if (isGood(data)) return data;
        if (!empty) empty = data;
      } catch (error) {
        if (!firstError) firstError = error;
      }
    }
    if (empty) return empty;
    throw firstError || new Error("接口无响应");
  }

  normalizeVod(vod, fallbackId) {
    const item = Object.assign({}, t4Obj(vod) ? vod : {});
    item.vod_id = t4Str(t4First(item, ["vod_id", "id", "vodId"]) ||
      fallbackId || "");
    item.vod_name = t4Str(t4First(item, ["vod_name", "name", "title"]));
    const pic = t4Str(t4First(item,
      ["vod_pic", "pic", "img", "cover", "vod_pic_thumb", "thumb"])).trim();
    item.vod_pic = pic ? this.resolveUrl(pic) : "";
    if (!item.vod_remarks) {
      item.vod_remarks = t4Str(t4First(item, ["remarks", "remark", "note"]));
    }
    if (!item.vod_content) {
      item.vod_content = t4Str(t4First(item, ["content", "desc", "description"]));
    }
    if (!item.vod_year) item.vod_year = t4Str(item.year || "");
    if (!item.vod_score) item.vod_score = t4Str(item.score || "");
    if (!item.vod_class) {
      item.vod_class = t4Str(item.class || item.type_name || "");
    }
    this.normalizePlay(item);
    return item;
  }

  // vod_play_from / vod_play_url 归一：
  // 字段别名、数组形态（[{name,url}] 或 [[...],[...]]）、from 缺失/不足时
  // 按 $$$ 组数补线路名、集地址为相对路径时按 api 补全（不透明 token 不动）。
  normalizePlay(item) {
    let from = t4Str(t4First(item, ["vod_play_from", "play_from", "from"]));
    let url = t4First(item, ["vod_play_url", "play_url", "vod_url"]);
    if (url === undefined && t4Str(item.url) &&
        (t4Str(item.url).includes("$") || this.isDirectMedia(t4Str(item.url)))) {
      url = item.url;
    }
    if (Array.isArray(url)) {
      const lineText = (line) => (Array.isArray(line) ? line : [line])
        .map((entry, index) => {
          if (t4Obj(entry)) {
            const name = t4Str(entry.name || entry.title) ||
              "第" + (index + 1) + "集";
            return name + "$" + t4Str(entry.url || entry.id || entry.value);
          }
          return t4Str(entry);
        })
        .filter((entry) => entry && !entry.endsWith("$"))
        .join("#");
      const nested = url.some((entry) => Array.isArray(entry));
      url = nested ? url.map(lineText).filter(Boolean).join("$$$")
        : lineText(url);
    }
    url = t4Str(url).trim();
    if (!url) {
      item.vod_play_from = from;
      item.vod_play_url = "";
      return;
    }
    const lines = url.split("$$$").map((line) => line.split("#")
      .map((part) => {
        const at = part.indexOf("$");
        if (at < 0) return part.trim();
        const name = part.slice(0, at).trim();
        let address = part.slice(at + 1).trim();
        if (/^(\/\/|\/|\.\/|\.\.\/)/.test(address)) {
          address = this.resolveUrl(address);
        }
        return name + "$" + address;
      })
      .filter((part) => part && !part.endsWith("$"))
      .join("#"));
    const kept = [];
    const flags = from ? from.split("$$$") : [];
    const keptFlags = [];
    lines.forEach((line, index) => {
      if (!line) return;
      kept.push(line);
      keptFlags.push(t4Str(flags[index]).trim() ||
        "线路" + (kept.length));
    });
    item.vod_play_url = kept.join("$$$");
    item.vod_play_from = keptFlags.join("$$$");
  }

  // 分页归一：字段别名、字符串数字、缺失时互相推导。
  // pagecount 缺失用 total/limit 推；再缺失且本页满 limit 时探下一页；
  // 空页封顶 pagecount=page，避免宿主无限翻空页。
  normalizeList(data, pg) {
    const list = (data.list || []).map((vod) => this.normalizeVod(vod));
    const page = t4Num(data.page) > 0 ? Math.floor(t4Num(data.page))
      : t4Page(pg);
    let limit = Math.floor(t4Num(t4First(data,
      ["limit", "pagesize", "page_size", "pageSize", "size"])));
    if (limit <= 0) limit = list.length || 20;
    let total = Math.floor(t4Num(t4First(data,
      ["total", "count", "recordcount", "totalcount"])));
    let pagecount = Math.floor(t4Num(t4First(data,
      ["pagecount", "pageCount", "page_count", "totalpage", "pages"])));
    if (pagecount <= 0 && total > 0) pagecount = Math.ceil(total / limit);
    if (pagecount <= 0) {
      pagecount = list.length >= limit && list.length > 0 ? page + 1 : page;
    }
    if (total <= 0) {
      total = Math.max(list.length, (page - 1) * limit + list.length,
        pagecount > page ? pagecount * limit : 0);
    }
    if (list.length === 0) pagecount = Math.min(pagecount, page);
    if (pagecount < page && list.length > 0) pagecount = page;
    return {list, page, pagecount: Math.max(1, pagecount), limit, total};
  }

  // 筛选组归一为宿主认的 {key, name, value:[{n, v}]}：
  // 组字段别名（values/options、title）、选项别名（name/value、纯字符串）、
  // 缺“全部”时补 v="" 选项方便清筛选，init 默认值保留透传。
  normalizeFilterGroups(raw) {
    let groups = raw;
    if (typeof groups === "string") groups = this.parseJsonValue(groups);
    if (t4Obj(groups)) {
      groups = Object.keys(groups).map((key) => {
        const value = groups[key];
        return t4Obj(value) && !Array.isArray(value)
          ? Object.assign({key}, value)
          : {key, name: key, value};
      });
    }
    if (!Array.isArray(groups)) return [];
    const out = [];
    for (const group of groups) {
      if (!t4Obj(group)) continue;
      const key = t4Str(group.key || group.id || group.field).trim();
      if (!key) continue;
      let options = t4First(group, ["value", "values", "options", "list"]);
      if (typeof options === "string") {
        options = options.split(",").map((part) => part.trim()).filter(Boolean);
      }
      if (!Array.isArray(options)) continue;
      const values = [];
      const seen = new Set();
      for (const option of options) {
        let name = "";
        let value = "";
        if (t4Obj(option)) {
          name = t4Str(t4First(option, ["n", "name", "label", "title"])).trim();
          const rawValue = t4First(option, ["v", "value", "val", "id"]);
          value = rawValue === undefined ? name : t4Str(rawValue);
        } else {
          name = t4Str(option).trim();
          value = name;
        }
        if (!name || seen.has(value)) continue;
        seen.add(value);
        values.push({n: name, v: value});
      }
      if (values.length === 0) continue;
      if (!seen.has("")) values.unshift({n: "全部", v: ""});
      const normalized = {
        key,
        name: t4Str(group.name || group.title || key).trim() || key,
        value: values,
      };
      if (group.init !== undefined) normalized.init = t4Str(group.init);
      out.push(normalized);
    }
    return out;
  }

  // 苹果CMS 分类 type_extend：{area:"大陆,香港",lang:...,year:...,class:...}
  // 转成筛选组；只认已知维度，避免把其它配置误当筛选。
  filtersFromTypeExtend(raw) {
    let extend = raw;
    if (typeof extend === "string") extend = this.parseJsonValue(extend);
    if (!t4Obj(extend)) return [];
    const names = {
      area: "地区", lang: "语言", year: "年份", class: "类型",
      actor: "演员", director: "导演", writer: "编剧", state: "状态",
      version: "版本", letter: "首字母",
    };
    const groups = [];
    for (const key of Object.keys(names)) {
      let values = extend[key];
      if (typeof values === "string") {
        values = values.split(",").map((part) => part.trim()).filter(Boolean);
      }
      if (Array.isArray(values) && values.length > 0) {
        groups.push({key, name: names[key], value: values});
      }
    }
    return this.normalizeFilterGroups(groups);
  }

  // filters 总归一 -> {type_id: [组]}：
  // 形态容忍：{typeId:[组]} / {typeName:[组]} / {"*":[组]} / [组]（全分类共用）
  // / [{type_id, filters:[组]}] / {typeId:{area:[...]}}。
  normalizeFilters(raw, classes) {
    let filters = raw;
    if (typeof filters === "string") filters = this.parseJsonValue(filters);
    if (!filters) return {};
    const byName = {};
    for (const item of classes || []) byName[item.type_name] = item.type_id;
    const out = {};
    const put = (id, groups) => {
      const normalized = this.normalizeFilterGroups(groups);
      if (id && normalized.length > 0) out[id] = normalized;
    };
    if (Array.isArray(filters)) {
      const perType = filters.filter((item) => t4Obj(item) &&
        (item.filters !== undefined || item.filter !== undefined ||
         item.type_id !== undefined && item.key === undefined));
      if (perType.length > 0 && perType.length === filters.length) {
        for (const item of perType) {
          const id = t4Str(item.type_id || item.id) ||
            byName[t4Str(item.type_name || item.name)] || "";
          put(id, item.filters || item.filter || item.value || item.groups);
        }
      } else {
        put("*", filters);
      }
      return out;
    }
    if (t4Obj(filters)) {
      for (const key of Object.keys(filters)) {
        const id = key === "*" || key === "all" ? "*" : byName[key] || key;
        put(id, filters[key]);
      }
    }
    return out;
  }

  normalizeClasses(rawClass) {
    const seen = new Set();
    const classes = [];
    (rawClass || []).forEach((item, index) => {
      if (!t4Obj(item)) return;
      const id = t4Str(t4First(item, ["type_id", "id", "tid"])).trim();
      const name = t4Str(t4First(item, ["type_name", "name", "title"])).trim();
      if (!id || !name || seen.has(id)) return;
      seen.add(id);
      classes.push({
        type_id: id,
        type_name: name,
        type_sort: t4Num(t4First(item, ["type_sort", "sort"])),
        index,
        raw: item,
      });
    });
    classes.sort((a, b) => a.type_sort - b.type_sort || a.index - b.index);
    return classes;
  }

  // 首页响应（ac=list，class 缺失时再试 ac=videolist 合并）：
  // 30 秒短缓存 + 在途去重。categories/homeVideoContent
  // 连续调用（首页分类与推荐）只发一次接口请求；失败不缓存，
  // 下次调用重试。实例被宿主池复用时生效，新实例自然冷启动。
  fetchHome() {
    const now = Date.now();
    if (this.homeCache && now - this.homeCache.at < 30000) {
      return this.homeCache.promise;
    }
    const promise = (async () => {
      const variants = [{ac: "list", pg: 1}, {ac: "videolist", pg: 1}];
      let primary = null;
      let firstError = null;
      for (const params of variants) {
        try {
          const data = await this.call(params);
          if (!primary) {
            primary = data;
          } else {
            // 合并两种形态各自拿到的 class/list/filters，不互相覆盖已有数据。
            if (primary.class.length === 0) primary.class = data.class;
            if (primary.list.length === 0) primary.list = data.list;
            if (!primary.filters && data.filters) {
              primary.filters = data.filters;
            }
          }
          if (primary.class.length > 0) break;
        } catch (error) {
          if (!firstError) firstError = error;
        }
      }
      if (!primary) throw firstError || new Error("接口无响应");
      return primary;
    })();
    this.homeCache = {at: now, promise};
    promise.catch(() => {
      if (this.homeCache && this.homeCache.promise === promise) {
        this.homeCache = null;
      }
    });
    return promise;
  }

  async homeContent(filter) {
    const primary = await this.fetchHome();
    if (primary.filters) this.serverFilters = primary.filters;

    let classes = this.normalizeClasses(primary.class)
      .filter((item) => !this.excludeCategories.has(item.type_id));
    const list = this.normalizeList(primary, 1).list;
    if (classes.length === 0) {
      // class 缺失降级：从首页列表的 type_id/type_name 归纳；
      // 再不行用配置 categories；最后给一个“全部”分类保证能浏览。
      const derived = [];
      const seen = new Set();
      for (const vod of primary.list || []) {
        const id = t4Str(vod && vod.type_id).trim();
        const name = t4Str(vod && vod.type_name).trim();
        if (id && name && !seen.has(id)) {
          seen.add(id);
          derived.push({type_id: id, type_name: name});
        }
      }
      classes = this.normalizeClasses(derived);
    }
    if (classes.length === 0 && this.categories.length > 0) {
      classes = this.normalizeClasses(this.categories.map(
        (name) => ({type_id: name, type_name: name})));
    }
    if (classes.length === 0) {
      classes = this.normalizeClasses([{type_id: "0", type_name: "全部"}]);
    }
    if (this.excludeCategories.size > 0 && classes.length > 1) {
      const kept = classes.filter(
        (item) => !this.excludeCategories.has(item.type_id));
      if (kept.length > 0) classes = kept;
    }
    if (this.categories.length > 0) {
      // categories 只排序不删：配置列出的分类按配置顺序排前，
      // 未列出的保留在后（原相对顺序），不因配置写漏丢分类。
      const rank = new Map();
      this.categories.forEach((name, index) => {
        if (!rank.has(name)) rank.set(name, index);
      });
      const rankOf = (item) => {
        const byName = rank.get(item.type_name);
        const byId = rank.get(item.type_id);
        if (byName === undefined) return byId;
        if (byId === undefined) return byName;
        return Math.min(byName, byId);
      };
      classes = classes
        .map((item, index) => ({item, index, rank: rankOf(item)}))
        .sort((a, b) => {
          if (a.rank === undefined && b.rank === undefined) {
            return a.index - b.index;
          }
          if (a.rank === undefined) return 1;
          if (b.rank === undefined) return -1;
          return a.rank - b.rank || a.index - b.index;
        })
        .map((entry) => entry.item);
    }
    const result = {
      class: classes.map((item) => ({
        type_id: item.type_id, type_name: item.type_name,
      })),
      list,
    };
    if (filter !== false && this.filterable !== 0) {
      // 筛选来源合并（后者覆盖同分类）：响应 filters < 分类 type_extend
      // < ext 配置 filters（配置作者意图优先）。
      const merged = this.normalizeFilters(this.serverFilters, classes);
      for (const item of classes) {
        const own = item.raw && (item.raw.filters || item.raw.filter);
        const groups = own
          ? this.normalizeFilterGroups(own)
          : this.filtersFromTypeExtend(item.raw && item.raw.type_extend);
        if (groups.length > 0) merged[item.type_id] = groups;
      }
      const fromExt = this.normalizeFilters(this.filters, classes);
      for (const key of Object.keys(fromExt)) merged[key] = fromExt[key];
      const filters = {};
      for (const item of classes) {
        const groups = merged[item.type_id] || merged["*"];
        if (groups && groups.length > 0) filters[item.type_id] = groups;
      }
      if (Object.keys(filters).length > 0) result.filters = filters;
    }
    return result;
  }

  async homeVideoContent() {
    try {
      // 与 homeContent 共用首页缓存；首页 list 为空时
      // 再试 ac=videolist 拿推荐（不进缓存，避免污染分类）。
      let data = await this.fetchHome();
      if (data.list.length === 0) {
        try {
          const retry = await this.call({ac: "videolist", pg: 1});
          if (retry.list.length > 0) data = retry;
        } catch (_) {}
      }
      return this.normalizeList(data, 1);
    } catch (_) {
      return {list: [], page: 1, pagecount: 1, limit: 20, total: 0};
    }
  }

  async categoryContent(tid, pg, filter, extend) {
    const page = t4Page(pg);
    const typeId = t4Str(tid).trim();
    let chosen = {};
    let rawExtend = extend;
    if (typeof rawExtend === "string") {
      rawExtend = this.parseJsonValue(rawExtend);
    }
    if (filter !== false && t4Obj(rawExtend)) {
      for (const key of Object.keys(rawExtend)) {
        let value = rawExtend[key];
        if (Array.isArray(value)) value = value.map(t4Str).join(",");
        else if (t4Obj(value)) value = t4First(value, ["v", "value", "id"]);
        value = t4Str(value).trim();
        if (value) chosen[key] = value;
      }
    }
    const build = (ac) => {
      const params = {ac, pg: page};
      // tid 为空/0 表示“全部”（class 缺失时合成的分类），不传 t 拿全量。
      if (typeId && typeId !== "0") params.t = typeId;
      if (Object.keys(chosen).length > 0) {
        // 筛选双发：ext=base64(筛选JSON)（FongMi type4 标准位，
        // 站点 ext 不占位）+ f=筛选JSON，同时展开为普通参数，
        // 三种服务端都兼容；不覆盖 ac/t/pg/ext/f 协议参数。
        const filterJson = JSON.stringify(chosen);
        params.f = filterJson;
        try { params.ext = btoa(filterJson); } catch (_) {}
        for (const key of Object.keys(chosen)) {
          if (!(key in params) && key !== "ext" && key !== "f") {
            params[key] = chosen[key];
          }
        }
      }
      return params;
    };
    const variants = [build("videolist")];
    // 备选 ac=list：首选报错时试；首选空结果时仅第 1 页试，
    // 避免翻到末尾后每页都多发一次请求。
    variants.push(build("list"));
    let data;
    try {
      data = await this.call(variants[0]);
      if (data.list.length === 0 && page === 1) {
        try {
          const retry = await this.call(variants[1]);
          if (retry.list.length > 0) data = retry;
        } catch (_) {}
      }
    } catch (firstError) {
      try {
        data = await this.call(variants[1]);
      } catch (_) {
        throw firstError;
      }
    }
    return this.normalizeList(data, page);
  }

  async searchContent(key, quick, pg) {
    const keyword = t4Str(key).trim();
    const page = t4Page(pg);
    if (!keyword) {
      return {list: [], page: 1, pagecount: 1, limit: 20, total: 0};
    }
    // ac=videolist 优先（标准 CMS 搜索形态），其余形态依次兜底。
    const variants = [
      {ac: "videolist", wd: keyword, pg: page},
      {wd: keyword, pg: page},
      {ac: "list", wd: keyword, pg: page},
    ];
    if (!quick) variants.push({ac: "detail", wd: keyword, pg: page});
    const data = await this.attempts(
      variants, (item) => item.list.length > 0);
    return this.normalizeList(data, page);
  }

  async detailContent(ids) {
    const list = (Array.isArray(ids) ? ids : [ids])
      .map((id) => t4Str(id).trim()).filter(Boolean);
    if (list.length === 0) return {list: []};
    const joined = list.join(",");
    const variants = [
      {ac: "detail", ids: joined},
      {ac: "videolist", ids: joined},
      {ac: "detail", id: joined},
    ];
    let data = null;
    for (let index = 0; index < variants.length; index++) {
      try {
        const candidate = await this.call(variants[index]);
        if (t4Str(candidate.url)) { data = candidate; break; }
        if (candidate.list.length === 0) continue;
        // 首选形态可信；备选形态若返回多条且 id 全不匹配，多半是接口
        // 忽略了 ids 参数回了列表页，不能串片，继续试下一种形态。
        const matched = candidate.list.some((vod) => t4Obj(vod) &&
          list.includes(t4Str(t4First(vod, ["vod_id", "id", "vodId"]))));
        if (index === 0 || matched || candidate.list.length === 1) {
          data = candidate;
          break;
        }
      } catch (_) {}
    }
    if (!data) return {list: []}; // 降级空详情，宿主给出统一提示，不崩
    let vods = (data.list || []).map(
      (vod) => this.normalizeVod(vod, list.length === 1 ? list[0] : ""));
    if (vods.length === 0 && t4Str(data.url)) {
      // 详情直接返回播放地址的形态：合成一条可播详情。
      vods = [this.normalizeVod({
        vod_id: list[0],
        vod_name: t4Str(data.vod_name || data.name),
        vod_play_from: t4Str(data.vod_play_from || data.flag) || "线路一",
        vod_play_url: "正片$" + t4Str(data.url),
      }, list[0])];
    }
    return {list: vods};
  }

  isDirectMedia(url) {
    const text = t4Str(url).trim();
    if (/^(data|blob):/i.test(text)) return true;
    return /\.(m3u8|mp4|mkv|flv|ts|mov|webm|m4v|avi|wmv|mpg|mpeg|mp3|m4a)(\?|#|$)/i
      .test(text) || /\/m3u8(\/|\?|#|$)/i.test(text) ||
      // 无扩展名签名直链（红果 CDN）：路径含 video/tos 或
      // 查询带 mime_type=video_mp4，与 Go isSniffMediaURL 同口径。
      /video\/tos\//i.test(text) || /mime_type=video/i.test(text) ||
      /mime=video/i.test(text);
  }

  // 播放头归一：对象 / JSON 文本 / "Key: Value" 多行文本 / 字符串数组。
  // ext 头打底，接口返回头覆盖；Referer 只透传显式给出的，不合成。
  normalizePlayHeader(raw) {
    const header = Object.assign({}, this.headers);
    let parsed = raw;
    if (typeof parsed === "string") {
      const asJson = this.parseJsonValue(parsed);
      if (t4Obj(asJson)) {
        parsed = asJson;
      } else {
        parsed = {};
        for (const line of t4Str(raw).split(/\r?\n/)) {
          const at = line.indexOf(":");
          if (at > 0) parsed[line.slice(0, at).trim()] = line.slice(at + 1).trim();
        }
      }
    }
    if (Array.isArray(parsed)) {
      const fromArray = {};
      for (const line of parsed) {
        const at = t4Str(line).indexOf(":");
        if (at > 0) {
          fromArray[t4Str(line).slice(0, at).trim()] =
            t4Str(line).slice(at + 1).trim();
        }
      }
      parsed = fromArray;
    }
    if (t4Obj(parsed)) {
      for (const key of Object.keys(parsed)) {
        const value = t4Str(parsed[key]).trim();
        if (!key.trim() || !value) continue;
        for (const existing of Object.keys(header)) {
          if (existing.toLowerCase() === key.trim().toLowerCase()) {
            delete header[existing];
          }
        }
        header[key.trim()] = value;
      }
    }
    // 不合成 Referer：接口没给就别加。唐三红果 CDN 对 api 站源
    // Referer 直接 403（实测 UA 单独 206、加 api Referer 403），
    // FongMi 也只透传接口给的 header。需要 Referer 的站会在
    // play 响应或 ext 里显式给出。
    return header;
  }

  // playUrl 解析前缀：支持 {url}/%s/${url} 占位符，否则按前缀拼接编码地址。
  applyPlayUrl(url) {
    if (!this.playUrl) return url;
    if (/\{url\}|%s|\$\{url\}/.test(this.playUrl)) {
      // 用函数替换：编码后地址里的 $& / $' 等不能被
      // String.replace 当替换模式展开。
      const encoded = encodeURIComponent(url);
      return this.playUrl.replace(/\{url\}|%s|\$\{url\}/g,
        () => encoded);
    }
    return this.playUrl + encodeURIComponent(url);
  }

  // 播放接口响应归一：parse/jx/playUrl/url/header 各形态收敛为
  // {parse, url, header, jx, playUrl}；无可用 url 返回 null 走降级。
  normalizePlayResult(data, fallbackUrl) {
    if (!t4Obj(data)) return null;
    let url = t4First(data, ["url", "playUrl", "play_url", "playurl", "address"]);
    if (Array.isArray(url)) {
      const picked = url.find((entry) => t4Str(
        t4Obj(entry) ? entry.url || entry.v : entry).trim());
      url = t4Obj(picked) ? picked.url || picked.v : picked;
    } else if (t4Obj(url) && Array.isArray(url.values)) {
      const chosen = url.values[t4Num(url.position)] || url.values[0] || {};
      url = chosen.v || chosen.url;
    }
    url = t4Str(url).trim();
    const jxRaw = t4First(data, ["jx", "is_jx", "need_parse"]);
    const jx = jxRaw === true || t4Num(jxRaw) === 1 ||
      t4Str(jxRaw).toLowerCase() === "true";
    if (!url && jx && fallbackUrl) url = fallbackUrl;
    if (!url) return null;
    if (/^(\/\/|\/|\.\/|\.\.\/)/.test(url)) url = this.resolveUrl(url);
    const header = this.normalizePlayHeader(
      t4First(data, ["header", "headers"]));
    let parse;
    const parseRaw = t4First(data, ["parse", "is_parse"]);
    if (parseRaw !== undefined) {
      parse = parseRaw === true || t4Num(parseRaw) === 1 ||
        t4Str(parseRaw).toLowerCase() === "true" ? 1 : 0;
    } else {
      parse = jx || !this.isDirectMedia(url) ? 1 : 0;
    }
    if (parse === 0 && parseRaw === undefined && !this.isDirectMedia(url) &&
        /^https?:\/\//i.test(url)) {
      parse = 1; // 未声明 parse 且非直链形态，交宿主嗅探更稳
    }
    // 接口显式 parse=0 必须尊重（FongMi 同口径）：唐三红果等站
    // 返回无扩展名签名 mp4（mime_type=video_mp4）+ drm clearkey，
    // 改判 parse=1 会走网页嗅探丢掉 drm/播放头，黑屏 0:00。
    if (jx && this.playUrl && parse === 1 &&
        !url.startsWith(this.playUrl)) {
      url = this.applyPlayUrl(url);
    }
    const result = {parse, url, header, jx: parse, playUrl: this.playUrl || ""};
    // drm/format 原样透传：clearkey 密钥由宿主 shim 转 cencKey
    // 走流代理解密，丢掉就是加密 mp4 黑屏。
    if (data.drm !== undefined && data.drm !== null) result.drm = data.drm;
    const format = t4Str(t4First(data, ["format", "mime", "mimeType"])).trim();
    if (format) result.format = format;
    return result;
  }

  async playerContent(flag, id, vipFlags) {
    let url = t4Str(id).trim();
    let embedded = null;
    if (url.startsWith("{")) {
      const parsed = this.parseJsonValue(url);
      if (t4Obj(parsed) && t4Str(parsed.url)) {
        embedded = parsed;
        url = t4Str(parsed.url).trim();
      }
    }
    const header = this.normalizePlayHeader(
      embedded && t4First(embedded, ["header", "headers"]));
    if (!url) {
      return {parse: 0, url: "", header, jx: 0, msg: "播放地址为空"};
    }
    if (embedded) {
      const result = this.normalizePlayResult(embedded, url);
      if (result) return result;
    }
    if (/^(\/\/|\/|\.\/|\.\.\/)/.test(url)) url = this.resolveUrl(url);
    if (this.isDirectMedia(url)) {
      return {parse: 0, url, header, jx: 0, playUrl: this.playUrl || ""};
    }
    // vip 判定：配置顶层 flags 与宿主传入 vipFlags 合并保留，
    // 任一来源标了该线路即走解析前缀；两边都空时维持旧口径
    // （有 playUrl 就拼，兼容未配 flags 的接口站）。
    const vipSet = new Set(this.flags);
    if (Array.isArray(vipFlags)) {
      for (const item of vipFlags) vipSet.add(t4Str(item).trim());
    }
    vipSet.delete("");
    const isVip = vipSet.has(t4Str(flag).trim());
    if (this.playUrl && (vipSet.size === 0 ||
        isVip || /^https?:\/\//i.test(url))) {
      // 配置了解析前缀：拼解析地址，标 parse=1 交宿主网页嗅探出直链。
      return {
        parse: 1, url: this.applyPlayUrl(url), header,
        jx: 1, playUrl: this.playUrl,
      };
    }
    // 无解析前缀：试接口站播放接口。FongMi type4 标准形态是
    // ?play=<id>&flag=，先试它；ac=play 是部分 CMS 的备选形态
    // （唐三红果 ac=play 会回首页列表，先试它纯浪费一次请求）。
    const variants = [
      {play: url, flag: t4Str(flag)},
      {ac: "play", flag: t4Str(flag), id: url},
    ];
    for (const params of variants) {
      try {
        const data = await this.call(params, 12000);
        const result = this.normalizePlayResult(data, url);
        if (result) return result;
      } catch (_) {}
    }
    if (this.playUrl) {
      return {
        parse: 1, url: this.applyPlayUrl(url), header,
        jx: 1, playUrl: this.playUrl,
      };
    }
    return {parse: 1, url, header, jx: 1, playUrl: ""};
  }
}
