// catvod 兼容层（FongMi QuickJS 爬虫）：在糖果 goja 模块运行时内提供
// Spider 基类与宿主门面，并把爬虫五入口适配成糖果标准模块函数。
// 本文件由 Go 核心内嵌，加载 catvod-js 模块时拼在爬虫代码之前。
// MVP 范围：net.req/json/batch/map/cached、local、加密工具、htmlQuery、
// page/link；dialog/WebSocket/proxy/download/WASM 明确抛错，不静默失败。

function __cvStr(value) {
  return value === undefined || value === null ? "" : String(value);
}
function __cvObj(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}
function __cvBytes(value) {
  if (value instanceof Uint8Array) return value;
  if (value instanceof ArrayBuffer) return new Uint8Array(value);
  if (Array.isArray(value)) return new Uint8Array(value);
  return host.utf8Encode(__cvStr(value));
}
function __cvHex(bytes) {
  return host.hexEncode(bytes);
}
function __cvIsHex(text) {
  return typeof text === "string" && text.length > 0 && text.length % 2 === 0 &&
    /^[0-9a-fA-F]+$/.test(text);
}

// ---- Web 标准面补齐（goja 缺失部分）----
if (typeof globalThis.TextEncoder === "undefined") {
  globalThis.TextEncoder = class {
    encode(text) { return host.utf8Encode(__cvStr(text)); }
  };
}
if (typeof globalThis.TextDecoder === "undefined") {
  globalThis.TextDecoder = class {
    constructor(label) { this.encoding = __cvStr(label || "utf-8").toLowerCase(); }
    decode(data) {
      // MVP 只支持 UTF-8；GBK/Big5 老站待二期 Go 侧解码宿主函数。
      return host.utf8Decode(__cvBytes(data === undefined ? new Uint8Array(0) : data));
    }
  };
}
if (typeof globalThis.atob === "undefined") {
  globalThis.atob = function (text) { return host.utf8Decode(host.base64Decode(__cvStr(text))); };
  globalThis.btoa = function (text) { return host.base64Encode(host.utf8Encode(__cvStr(text))); };
}
if (typeof globalThis.structuredClone === "undefined") {
  globalThis.structuredClone = function (value) {
    return value === undefined ? undefined : JSON.parse(JSON.stringify(value));
  };
}
if (typeof globalThis.AbortController === "undefined") {
  globalThis.AbortController = class {
    constructor() {
      this.signal = {aborted: false, addEventListener() {}, removeEventListener() {}};
    }
    abort() { this.signal.aborted = true; }
  };
}
if (typeof globalThis.URLSearchParams === "undefined") {
  globalThis.URLSearchParams = class {
    constructor(init) {
      this.pairs = [];
      if (typeof init === "string") {
        for (const part of init.replace(/^\?/, "").split("&")) {
          if (!part) continue;
          const at = part.indexOf("=");
          const key = at < 0 ? part : part.slice(0, at);
          const value = at < 0 ? "" : part.slice(at + 1);
          this.pairs.push([decodeURIComponent(key.replace(/\+/g, " ")),
            decodeURIComponent(value.replace(/\+/g, " "))]);
        }
      } else if (init && typeof init === "object") {
        for (const key of Object.keys(init)) this.pairs.push([key, __cvStr(init[key])]);
      }
    }
    get(key) { const hit = this.pairs.find((p) => p[0] === key); return hit ? hit[1] : null; }
    set(key, value) { this.delete(key); this.pairs.push([key, __cvStr(value)]); }
    append(key, value) { this.pairs.push([key, __cvStr(value)]); }
    delete(key) { this.pairs = this.pairs.filter((p) => p[0] !== key); }
    has(key) { return this.pairs.some((p) => p[0] === key); }
    toString() {
      return this.pairs.map((p) => encodeURIComponent(p[0]) + "=" + encodeURIComponent(p[1])).join("&");
    }
  };
}
if (typeof globalThis.URL === "undefined") {
  globalThis.URL = class {
    constructor(url, base) {
      const href = base ? host.resolveUrl(__cvStr(base), __cvStr(url)) : __cvStr(url);
      const parsed = host.parseUrl(href);
      this.href = parsed.href;
      this.protocol = parsed.scheme ? parsed.scheme + ":" : "";
      this.host = parsed.host;
      this.hostname = parsed.hostname;
      this.port = parsed.port;
      this.pathname = parsed.path;
      this.search = parsed.query ? "?" + parsed.query : "";
      this.hash = parsed.fragment ? "#" + parsed.fragment : "";
      this.origin = parsed.scheme && parsed.host ? parsed.scheme + "://" + parsed.host : "null";
      this.searchParams = new URLSearchParams(parsed.query || "");
    }
    toString() { return this.href; }
  };
}
if (typeof globalThis.setTimeout === "undefined" && host.__setTimer) {
  globalThis.setTimeout = function (callback, delay) {
    const args = Array.prototype.slice.call(arguments, 2);
    return host.__setTimer(Math.max(0, Number(delay) || 0), false, function () {
      if (typeof callback === "function") callback.apply(undefined, args);
    });
  };
  globalThis.setInterval = function (callback, delay) {
    const args = Array.prototype.slice.call(arguments, 2);
    return host.__setTimer(Math.max(1, Number(delay) || 0), true, function () {
      if (typeof callback === "function") callback.apply(undefined, args);
    });
  };
  globalThis.clearTimeout = function (id) { host.__clearTimer(id); };
  globalThis.clearInterval = function (id) { host.__clearTimer(id); };
}
if (typeof globalThis.crypto === "undefined") {
  globalThis.crypto = {
    getRandomValues(array) {
      const bytes = host.randomBytes(array.byteLength);
      new Uint8Array(array.buffer, array.byteOffset, array.byteLength).set(bytes);
      return array;
    },
    randomUUID() {
      const bytes = host.randomBytes(16);
      bytes[6] = (bytes[6] & 0x0f) | 0x40;
      bytes[8] = (bytes[8] & 0x3f) | 0x80;
      const hex = __cvHex(bytes);
      return hex.slice(0, 8) + "-" + hex.slice(8, 12) + "-" + hex.slice(12, 16) +
        "-" + hex.slice(16, 20) + "-" + hex.slice(20);
    },
  };
}
if (typeof globalThis.console === "undefined" || !globalThis.console.log) {
  const write = function () {
    host.log(Array.prototype.map.call(arguments, function (v) {
      return typeof v === "string" ? v : JSON.stringify(v);
    }).join(" "));
  };
  globalThis.console = {log: write, info: write, warn: write, error: write, debug: write};
}

// ---- 加密与工具（catvod 导出面）----
function __cvKeyBytes(value, lengths) {
  if (value instanceof Uint8Array || value instanceof ArrayBuffer || Array.isArray(value)) {
    return __cvBytes(value);
  }
  const text = __cvStr(value);
  if (__cvIsHex(text) && lengths.includes(text.length / 2)) return host.hexDecode(text);
  return host.utf8Encode(text);
}
function aesX(mode, encrypt, input, inBase64, key, iv, outBase64) {
  const name = __cvStr(mode).toUpperCase();
  const keyBytes = __cvKeyBytes(key, [16, 24, 32]);
  let data;
  if (input instanceof Uint8Array || input instanceof ArrayBuffer || Array.isArray(input)) {
    data = __cvBytes(input);
  } else if (inBase64) {
    data = host.base64Decode(__cvStr(input));
  } else if (!encrypt && __cvIsHex(__cvStr(input))) {
    data = host.hexDecode(__cvStr(input));
  } else {
    data = host.utf8Encode(__cvStr(input));
  }
  let result;
  if (name.includes("GCM")) {
    const nonce = __cvKeyBytes(iv, [12, 16]);
    result = encrypt
      ? host.aesGcmSeal(keyBytes, nonce, data, new Uint8Array(0))
      : host.aesGcmOpen(keyBytes, nonce, data, new Uint8Array(0));
  } else if (name.includes("CBC")) {
    const vector = __cvKeyBytes(iv, [16]);
    if (encrypt) {
      const pad = 16 - (data.length % 16);
      const padded = new Uint8Array(data.length + pad);
      padded.set(data);
      padded.fill(pad, data.length);
      result = host.aesCbcEncrypt(keyBytes, vector, padded);
    } else {
      const plain = host.aesCbcDecrypt(keyBytes, vector, data);
      const pad = plain.length ? plain[plain.length - 1] : 0;
      result = pad > 0 && pad <= 16 && pad <= plain.length
        ? plain.slice(0, plain.length - pad) : plain;
    }
  } else {
    throw new Error("aesX 暂不支持模式 " + mode);
  }
  return outBase64 ? host.base64Encode(result) : __cvHex(result);
}
function sha256X(text) { return __cvHex(host.sha256(host.utf8Encode(__cvStr(text)))); }
function md5X(text) { return __cvHex(host.md5(host.utf8Encode(__cvStr(text)))); }
function randomX(length) {
  const size = Math.max(1, Math.min(1024, Number(length) || 16));
  return __cvHex(host.randomBytes(Math.ceil(size / 2))).slice(0, size);
}
function page(list, pg, size) {
  const items = Array.isArray(list) ? list : [];
  const pageSize = Math.max(1, Number(size) || 20);
  const current = Math.max(1, parseInt(pg, 10) || 1);
  const pageCount = Math.max(1, Math.ceil(items.length / pageSize));
  return {
    list: items.slice((current - 1) * pageSize, current * pageSize),
    page: current,
    pagecount: pageCount,
    limit: pageSize,
    total: items.length,
  };
}
function link(name, extra) {
  return Object.assign({vod_id: __cvStr(name), vod_name: __cvStr(name)}, extra || {});
}

// ---- htmlQuery（host.parseHtml 树上的选择器子集）----
function __cvParseSelector(selector) {
  return __cvStr(selector).split(",").map(function (group) {
    const steps = [];
    let combinator = "descendant";
    for (const token of group.trim().split(/\s+/)) {
      if (!token) continue;
      if (token === ">") { combinator = "child"; continue; }
      const parts = token.split(">");
      parts.forEach(function (part, index) {
        if (!part) return;
        steps.push({combinator: index === 0 ? combinator : "child", simple: __cvParseSimple(part)});
        combinator = "descendant";
      });
    }
    return steps;
  }).filter((steps) => steps.length > 0);
}
function __cvParseSimple(text) {
  const simple = {tag: "", id: "", classes: [], attrs: [], nthChild: 0};
  const pattern = /(^[a-zA-Z][\w-]*)|(\.[\w-]+)|(#[\w-]+)|(\[[^\]]+\])|(:nth-child\(\d+\))/g;
  let match;
  let consumed = "";
  while ((match = pattern.exec(text)) !== null) {
    consumed += match[0];
    if (match[1]) simple.tag = match[1].toLowerCase();
    else if (match[2]) simple.classes.push(match[2].slice(1).toLowerCase());
    else if (match[3]) simple.id = match[3].slice(1);
    else if (match[4]) {
      const inner = match[4].slice(1, -1).trim();
      const eq = inner.indexOf("=");
      if (eq < 0) simple.attrs.push([inner.toLowerCase(), null]);
      else {
        simple.attrs.push([inner.slice(0, eq).trim().toLowerCase(),
          inner.slice(eq + 1).trim().replace(/^["']|["']$/g, "")]);
      }
    } else if (match[5]) {
      simple.nthChild = Number(match[5].match(/\d+/)[0]);
    }
  }
  if (consumed !== text) throw new Error("htmlQuery 不支持的选择器：" + text);
  return simple;
}
function __cvMatchSimple(node, simple, siblingIndex) {
  if (!node.tag) return false;
  if (simple.tag && node.tag.toLowerCase() !== simple.tag) return false;
  const attrs = node.attrs || {};
  if (simple.id && attrs.id !== simple.id) return false;
  if (simple.classes.length) {
    const owned = __cvStr(attrs.class).toLowerCase().split(/\s+/);
    for (const name of simple.classes) if (!owned.includes(name)) return false;
  }
  for (const [name, value] of simple.attrs) {
    if (!(name in attrs)) return false;
    if (value !== null && attrs[name] !== value) return false;
  }
  if (simple.nthChild && siblingIndex !== simple.nthChild) return false;
  return true;
}
function __cvQueryAll(root, selector, includeRoot) {
  const groups = __cvParseSelector(selector);
  const found = [];
  const seen = new Set();
  for (const steps of groups) {
    let current = [{node: root, index: 1}];
    steps.forEach(function (step, stepIndex) {
      const next = [];
      for (const entry of current) {
        const pool = [];
        if (step.combinator === "child" || (stepIndex === 0 && !includeRoot)) {
          (entry.node.children || []).forEach(function (child, i) {
            pool.push({node: child, index: i + 1});
          });
          if (step.combinator === "descendant" && stepIndex > 0) {
            // 后代：子孙全部入池（child 已含直接子级，下面补更深层）
            const walk = function (node) {
              (node.children || []).forEach(function (child, i) {
                pool.push({node: child, index: i + 1});
                walk(child);
              });
            };
            pool.length = 0;
            walk(entry.node);
          }
        } else {
          if (includeRoot) pool.push(entry);
          const walk = function (node) {
            (node.children || []).forEach(function (child, i) {
              pool.push({node: child, index: i + 1});
              walk(child);
            });
          };
          walk(entry.node);
        }
        for (const candidate of pool) {
          if (__cvMatchSimple(candidate.node, step.simple, candidate.index)) next.push(candidate);
        }
      }
      current = next;
    });
    for (const entry of current) {
      if (!seen.has(entry.node)) { seen.add(entry.node); found.push(entry.node); }
    }
  }
  return found;
}
function __cvNodeText(node) {
  if (node.text !== undefined && !node.tag) return node.text;
  return (node.children || []).map(__cvNodeText).join("");
}
function htmlQuery(source, plan) {
  if (!__cvObj(plan) || !__cvObj(plan.queries)) throw new Error("htmlQuery 需要 plan.queries");
  const root = host.parseHtml(__cvStr(source));
  const result = {};
  for (const name of Object.keys(plan.queries)) {
    const query = plan.queries[name] || {};
    const maxRows = Math.max(1, Math.min(1024, Number(query.maxRows) || 1024));
    const rows = __cvQueryAll(root, query.selector, true).slice(0, maxRows);
    result[name] = rows.map(function (row) {
      const record = {};
      for (const field of Object.keys(query.fields || {})) {
        const spec = query.fields[field] || {};
        const nodes = spec.selector ? __cvQueryAll(row, spec.selector, false) : [row];
        const read = function (node) {
          if (!node) return null;
          if (spec.attribute) {
            const attrs = node.attrs || {};
            return spec.attribute in attrs ? attrs[spec.attribute] : null;
          }
          return __cvNodeText(node);
        };
        record[field] = spec.all ? nodes.map(read) : read(nodes[0] || null);
      }
      return record;
    });
  }
  return result;
}

// ---- net / local 门面 ----
const __cvUserAgent =
  "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36";
function __cvCookieJar() {
  const jar = new Map(); // host -> Map(name -> value)
  return {
    header(url) {
      try {
        const hostName = host.parseUrl(url).hostname;
        const owned = jar.get(hostName);
        if (!owned || owned.size === 0) return "";
        return Array.from(owned.entries()).map(([k, v]) => k + "=" + v).join("; ");
      } catch (_) { return ""; }
    },
    store(url, setCookieValues) {
      let hostName;
      try { hostName = host.parseUrl(url).hostname; } catch (_) { return; }
      if (!jar.has(hostName)) jar.set(hostName, new Map());
      const owned = jar.get(hostName);
      for (const line of setCookieValues || []) {
        const pair = __cvStr(line).split(";")[0];
        const at = pair.indexOf("=");
        if (at <= 0) continue;
        const name = pair.slice(0, at).trim();
        const value = pair.slice(at + 1).trim();
        if (/max-age=0/i.test(line) || value === "") owned.delete(name);
        else owned.set(name, value);
      }
    },
    get(url) { return this.header(url); },
    set(url, cookie) { this.store(url, [cookie]); },
  };
}
function __cvFormEncode(data) {
  return Object.keys(data || {}).map(function (key) {
    return encodeURIComponent(key) + "=" + encodeURIComponent(__cvStr(data[key]));
  }).join("&");
}
function __cvMultipart(data) {
  const boundary = "----candy" + __cvHex(host.randomBytes(8));
  let body = "";
  for (const key of Object.keys(data || {})) {
    body += "--" + boundary + "\r\nContent-Disposition: form-data; name=\"" + key +
      "\"\r\n\r\n" + __cvStr(data[key]) + "\r\n";
  }
  body += "--" + boundary + "--\r\n";
  return {body, contentType: "multipart/form-data; boundary=" + boundary};
}
function __cvMakeNet(jar) {
  const cache = new Map();
  const net = {
    getUserAgent() { return __cvUserAgent; },
    sleep(ms) {
      return new Promise(function (resolve) { setTimeout(resolve, Math.max(0, Number(ms) || 0)); });
    },
    getCookie(url) { return jar.get(url); },
    setCookie(url, cookie) { jar.set(url, cookie); },
    session() { return __cvMakeNet(__cvCookieJar()); },
    req(url, options) {
      const opts = __cvObj(options) ? options : {};
      let target = __cvStr(url);
      if (__cvObj(opts.params)) {
        const query = __cvFormEncode(opts.params);
        if (query) target += (target.includes("?") ? "&" : "?") + query;
      }
      const headers = {};
      for (const key of Object.keys(opts.headers || {})) headers[key] = __cvStr(opts.headers[key]);
      const hasHeader = function (name) {
        return Object.keys(headers).some((k) => k.toLowerCase() === name);
      };
      if (!hasHeader("user-agent")) headers["User-Agent"] = __cvUserAgent;
      let body = opts.body !== undefined ? opts.body : opts.data;
      const postType = __cvStr(opts.postType || "").toLowerCase();
      if (body !== undefined && body !== null && typeof body === "object" &&
          !(body instanceof Uint8Array) && !(body instanceof ArrayBuffer)) {
        if (postType === "form") {
          body = __cvFormEncode(body);
          if (!hasHeader("content-type")) headers["Content-Type"] = "application/x-www-form-urlencoded";
        } else if (postType === "form-data") {
          const packed = __cvMultipart(body);
          body = packed.body;
          if (!hasHeader("content-type")) headers["Content-Type"] = packed.contentType;
        } else {
          body = JSON.stringify(body);
          if (!hasHeader("content-type")) headers["Content-Type"] = "application/json";
        }
      }
      if (opts.cookie) {
        const owned = jar.header(target);
        if (owned && !hasHeader("cookie")) headers["Cookie"] = owned;
      }
      const request = {
        method: __cvStr(opts.method || (body !== undefined && body !== null ? "POST" : "GET")),
        url: target,
        headers,
        body: body === undefined || body === null ? undefined
          : (typeof body === "string" || body instanceof Uint8Array || body instanceof ArrayBuffer
            ? body : __cvStr(body)),
        binary: true,
        timeoutMs: Number(opts.callTimeout || opts.timeout) || 0,
        followRedirects: opts.redirect !== false,
        noRedirect: opts.redirect === false,
        anyStatus: true,
      };
      return new Promise(function (resolve) {
        host.__asyncFetch(request, function (response) {
          const responseHeaders = {};
          for (const key of Object.keys(response.headers || {})) {
            const values = response.headers[key] || [];
            responseHeaders[key.toLowerCase()] = values.join(", ");
            if (key.toLowerCase() === "set-cookie" && opts.cookie) {
              jar.store(response.url || target, values);
            }
          }
          const bytes = response.body instanceof Uint8Array
            ? response.body : host.utf8Encode(__cvStr(response.body));
          const mode = Number(opts.buffer) || 0;
          let content;
          if (mode === 1) content = Array.from(bytes);
          else if (mode === 2) content = host.base64Encode(bytes);
          else if (mode === 3) content = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
          else content = host.utf8Decode(bytes);
          resolve({
            code: response.status,
            content,
            headers: responseHeaders,
            url: response.url || target,
            contentType: responseHeaders["content-type"] || "",
            error: response.error || undefined,
          });
        });
      });
    },
    async json(url, options) {
      const response = await net.req(url, options);
      if (response.error) throw new Error(response.error);
      if (response.code < 200 || response.code >= 300) throw new Error("HTTP " + response.code);
      return JSON.parse(typeof response.content === "string"
        ? response.content : host.utf8Decode(__cvBytes(response.content)));
    },
    async batch(requests, limit) {
      const list = Array.isArray(requests) ? requests : [];
      return __cvLimit(list, limit, function (item) {
        return net.req(item.url, item.options || item);
      });
    },
    async map(items, mapper, limit) {
      const list = Array.isArray(items) ? items : [];
      return __cvLimit(list, limit, function (item, index) { return mapper(item, index); });
    },
    async cached(key, options, producer) {
      const opts = __cvObj(options) ? options : {};
      const hit = cache.get(key);
      if (hit && hit.expires > Date.now()) return hit.value;
      const value = await producer();
      cache.set(key, {value, expires: Date.now() + (Number(opts.ttl) || 60000)});
      return value;
    },
    peek(key) {
      const hit = cache.get(key);
      return hit && hit.expires > Date.now() ? hit.value : null;
    },
    async refresh(key, options, producer) {
      const opts = __cvObj(options) ? options : {};
      const value = await producer();
      cache.set(key, {value, expires: Date.now() + (Number(opts.ttl) || 60000)});
      return value;
    },
    clearCache(key) {
      if (key === undefined) cache.clear();
      else cache.delete(key);
    },
    download() { return Promise.reject(new Error("catvod 兼容层暂不支持 net.download")); },
    ws() { return Promise.reject(new Error("catvod 兼容层暂不支持 WebSocket")); },
    connect() { throw new Error("catvod 兼容层暂不支持 WebSocket"); },
  };
  return net;
}
async function __cvLimit(list, limit, worker) {
  const width = Math.max(1, Math.min(8, Number(limit) || 4));
  const results = new Array(list.length);
  let next = 0;
  async function run() {
    while (next < list.length) {
      const index = next++;
      results[index] = await worker(list[index], index);
    }
  }
  await Promise.all(Array.from({length: Math.min(width, list.length)}, run));
  return results;
}
function __cvMakeLocal() {
  const prefix = "catvod:";
  return {
    get(key) {
      const raw = host.cacheGet(prefix + key);
      if (raw === null || raw === undefined) return null;
      try { return JSON.parse(raw); } catch (_) { return raw; }
    },
    set(key, value) {
      host.cacheSet(prefix + key, JSON.stringify(value === undefined ? null : value), 0);
    },
    delete(key) { host.cacheSet(prefix + key, null, 0); },
  };
}

// ---- Spider 基类 ----
class Spider {
  constructor() {
    this.net = __cvMakeNet(__cvCookieJar());
    this.local = __cvMakeLocal();
    this.dialog = {
      show() { return Promise.reject(new Error("catvod 兼容层暂不支持 dialog")); },
    };
  }
  init(extend) {}
  homeContent(filter) { return {class: []}; }
  homeVideoContent() { return {list: []}; }
  categoryContent(tid, pg, filter, extend) { return {list: [], page: 1, pagecount: 1}; }
  detailContent(ids) { return {list: []}; }
  searchContent(key, quick, pg) { return {list: [], page: 1, pagecount: 1}; }
  playerContent(flag, id, vipFlags) { return {parse: 0, url: ""}; }
  action(value) { return {}; }
  destroy() {}
  proxyUrl(params) { throw new Error("catvod 兼容层暂不支持本机代理"); }
  danmakuUrl(id) { throw new Error("catvod 兼容层暂不支持即时弹幕"); }
}

const __catvod = {
  Spider,
  aesX,
  sha256X,
  md5X,
  randomX,
  htmlQuery,
  page,
  link,
  net: __cvMakeNet(__cvCookieJar()),
  local: __cvMakeLocal(),
  dialog: {
    show() { return Promise.reject(new Error("catvod 兼容层暂不支持 dialog")); },
  },
  js: {
    eval() { return Promise.reject(new Error("catvod 兼容层暂不支持 js.eval")); },
  },
  proxyUrl() { throw new Error("catvod 兼容层暂不支持本机代理"); },
};

// ---- 五入口适配器：Spider -> 糖果标准模块函数 ----
function __cvStripHtml(text) {
  return __cvStr(text).replace(/<[^>]*>/g, "").trim();
}
function __cvDrama(vod) {
  const item = __cvObj(vod) ? vod : {};
  const sourceId = __cvStr(item.vod_id);
  return {
    id: host.dramaId(sourceId),
    sourceId,
    title: __cvStripHtml(item.vod_name),
    cover: __cvStr(item.vod_pic),
    remark: __cvStr(item.vod_remarks),
    category: __cvStr(item.vod_class || item.type_name),
    desc: __cvStripHtml(item.vod_content),
    score: __cvStr(item.vod_score),
    onlineDate: __cvStr(item.vod_year),
    episodes: Number(item.vod_total) || 0,
  };
}
function __cvPageResult(result, pg) {
  const data = __cvObj(result) ? result : {};
  const list = Array.isArray(data.list) ? data.list : [];
  const current = Number(data.page) || Number(pg) || 1;
  const pageCount = Number(data.pagecount) || 0;
  const limit = Number(data.limit) || 20;
  return {
    items: list.map(__cvDrama).filter((item) => item.sourceId && item.title),
    hasMore: pageCount > 0 ? current < pageCount : list.length >= limit,
  };
}
function __catvodAdapt(SpiderClass, extend) {
  if (typeof SpiderClass !== "function") {
    throw new Error("catvod 爬虫未默认导出 Spider 子类");
  }
  const spider = new SpiderClass();
  let categoryIds = null;
  let initialized = null;
  function ensureInit() {
    if (!initialized) {
      initialized = Promise.resolve().then(function () { return spider.init(extend); });
    }
    return initialized;
  }
  return {
    __init: async function () { await ensureInit(); return null; },
    validCategory: function (category) {
      return categoryIds === null || categoryIds.has(__cvStr(category));
    },
    categories: async function (force) {
      await ensureInit();
      const result = await spider.homeContent(true);
      const classes = __cvObj(result) && Array.isArray(result.class) ? result.class : [];
      const categories = classes
        .map(function (item) {
          return {id: __cvStr(item.type_id), name: __cvStr(item.type_name)};
        })
        .filter((item) => item.id && item.name);
      categoryIds = new Set(categories.map((item) => item.id));
      return categories;
    },
    catalogPage: async function (pg, category) {
      await ensureInit();
      const result = await spider.categoryContent(__cvStr(category), String(pg), true, {});
      return __cvPageResult(result, pg);
    },
    search: async function (pg, query) {
      await ensureInit();
      const result = await spider.searchContent(__cvStr(query), false, String(pg));
      return __cvPageResult(result, pg);
    },
    detail: async function (sourceId) {
      await ensureInit();
      const result = await spider.detailContent([__cvStr(sourceId)]);
      const list = __cvObj(result) && Array.isArray(result.list) ? result.list : [];
      if (list.length === 0) {
        throw new Error(__cvStr(result && result.msg) || "站源未返回详情");
      }
      const vod = list[0];
      const drama = __cvDrama(vod);
      if (!drama.sourceId) drama.sourceId = __cvStr(sourceId);
      if (!drama.id) drama.id = host.dramaId(drama.sourceId);
      const flags = __cvStr(vod.vod_play_from).split("$$$");
      const lines = __cvStr(vod.vod_play_url).split("$$$");
      // MVP 多线路取第一条非空线路；线路切换待二期。
      let flag = "";
      let line = "";
      for (let i = 0; i < lines.length; i++) {
        if (lines[i].trim()) { flag = flags[i] || ""; line = lines[i]; break; }
      }
      const chapters = line.split("#").filter((part) => part.trim()).map(function (part, index) {
        const at = part.indexOf("$");
        const title = at < 0 ? "第" + (index + 1) + "集" : part.slice(0, at).trim();
        const playId = at < 0 ? part.trim() : part.slice(at + 1).trim();
        return {
          id: host.chapterId(drama.sourceId, flag + "|" + playId),
          title: title || "第" + (index + 1) + "集",
          videoUrl: JSON.stringify({flag, id: playId}),
          currentEpisode: index + 1,
        };
      });
      drama.episodes = chapters.length;
      return {drama, chapters};
    },
    resolveMedia: async function (task) {
      await ensureInit();
      let flag = "";
      let playId = "";
      try {
        const parsed = JSON.parse(__cvStr(task && task.chapter && task.chapter.videoUrl));
        flag = __cvStr(parsed.flag);
        playId = __cvStr(parsed.id);
      } catch (_) {
        playId = __cvStr(task && task.chapter && task.chapter.videoUrl);
      }
      const result = await spider.playerContent(flag, playId, []);
      const data = __cvObj(result) ? result : {};
      if (Number(data.parse) === 1) {
        throw new Error("该站源需要网页嗅探解析，糖果暂不支持");
      }
      let url = data.url;
      if (__cvObj(url) && Array.isArray(url.values)) {
        const chosen = url.values[Number(url.position) || 0] || url.values[0] || {};
        url = chosen.v || chosen.url || "";
      }
      url = __cvStr(url);
      if (!url) throw new Error(__cvStr(data.msg) || "站源未返回播放地址");
      const headers = __cvObj(data.header) ? data.header : {};
      let referer = "";
      const credentials = {};
      for (const key of Object.keys(headers)) {
        const lower = key.toLowerCase();
        if (lower === "referer") referer = __cvStr(headers[key]);
        else if (lower === "cookie") credentials.cookie = __cvStr(headers[key]);
        else if (lower === "user-agent") credentials.userAgent = __cvStr(headers[key]);
        else if (lower === "origin") credentials.origin = __cvStr(headers[key]);
      }
      const media = {url, referer};
      if (Object.keys(credentials).length > 0) media.credentials = credentials;
      return media;
    },
  };
}
