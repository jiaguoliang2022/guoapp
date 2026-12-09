package core

// FongMi JS 爬虫兼容（runtime: "catvod-js"）MVP。
// 爬虫原文存 main.js，加载时做 import/export 轻量变换并注入 catvod_shim.js，
// 适配成糖果标准模块函数，复用 jsProvider 实例池与 Provider 接口。
// 网络策略：爬虫域名事先未知，放开域名白名单，但只许公网标准端口，
// 禁内网/环回/本地服务端口（PublicNetworkOnly 在拨号层再验一遍）。

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/dop251/goja"
)

const (
	moduleRuntimeCatvod = "catvod-js"
	catvodConfigBytes   = 4 << 20
	catvodAsyncLimit    = 8
	catvodTimerLimit    = 64
)

//go:embed catvod_shim.js
var catvodShim string

type ModuleCatvod struct {
	SiteKey     string          `json:"siteKey"`
	Ext         json.RawMessage `json:"ext,omitempty"`
	Searchable  int             `json:"searchable,omitempty"`
	QuickSearch int             `json:"quickSearch,omitempty"`
	Filterable  int             `json:"filterable,omitempty"`
	ConfigURL   string          `json:"configUrl,omitempty"`
	APIURL      string          `json:"apiUrl,omitempty"`
}

var (
	catvodImportPattern  = regexp.MustCompile(`(?m)^[ \t]*import\s+(?:\{([^}]*)\}|\*\s+as\s+([A-Za-z_$][\w$]*)|([A-Za-z_$][\w$]*))\s+from\s+["']catvod["'];?[ \t]*$`)
	catvodSideImport     = regexp.MustCompile(`(?m)^[ \t]*import\s+["']catvod["'];?[ \t]*$`)
	catvodAnyImport      = regexp.MustCompile(`(?m)^[ \t]*import\s+.*\sfrom\s+["'][^"']+["']`)
	catvodExportDefault  = regexp.MustCompile(`(?m)^([ \t]*)export\s+default\s+`)
	catvodExportNamed    = regexp.MustCompile(`(?m)^([ \t]*)export\s+((?:async\s+)?(?:class|function|const|let|var)\s)`)
	catvodExportList     = regexp.MustCompile(`(?m)^[ \t]*export\s*\{([^}]*)\};?[ \t]*$`)
	catvodAsyncGenerator = regexp.MustCompile(`\basync\s*\*\s*`)
	catvodYield          = regexp.MustCompile(`(^|[^.\w$])yield\s+`)
)

// transformCatvodSpider 把 ESM 形态的爬虫改写成可在 goja 里求值的代码：
// import {...} from "catvod" 改为从 shim 取值，export default 改为赋值。
// 变换后仍有外部 import 说明是多文件爬虫，安装阶段直接报错。
func transformCatvodSpider(code string) (string, error) {
	code = catvodSideImport.ReplaceAllString(code, "")
	code = catvodImportPattern.ReplaceAllStringFunc(code, func(line string) string {
		parts := catvodImportPattern.FindStringSubmatch(line)
		switch {
		case parts[1] != "":
			names := []string{}
			for _, name := range strings.Split(parts[1], ",") {
				name = strings.TrimSpace(name)
				if name == "" {
					continue
				}
				if alias := strings.Split(name, " as "); len(alias) == 2 {
					names = append(names, strings.TrimSpace(alias[0])+": "+strings.TrimSpace(alias[1]))
				} else {
					names = append(names, name)
				}
			}
			return "const {" + strings.Join(names, ", ") + "} = __catvod;"
		case parts[2] != "":
			return "const " + parts[2] + " = __catvod;"
		default:
			return "const " + parts[3] + " = __catvod.Spider;"
		}
	})
	if catvodAnyImport.MatchString(code) {
		return "", errors.New("该爬虫引用了外部文件，暂不支持多文件爬虫")
	}
	code = catvodExportList.ReplaceAllStringFunc(code, func(line string) string {
		parts := catvodExportList.FindStringSubmatch(line)
		statements := []string{}
		for _, name := range strings.Split(parts[1], ",") {
			name = strings.TrimSpace(name)
			if alias := strings.Split(name, " as "); len(alias) == 2 &&
				strings.TrimSpace(alias[1]) == "default" {
				statements = append(statements,
					"__catvodExports.default = "+strings.TrimSpace(alias[0])+";")
			}
		}
		return strings.Join(statements, "\n")
	})
	code = catvodExportDefault.ReplaceAllString(code, "${1}__catvodExports.default = ")
	code = catvodExportNamed.ReplaceAllString(code, "${1}${2}")
	// goja 不支持 async generator：降级为普通 async 函数，yield 改 await。
	// 流式读取本就不在 MVP 范围，降级只保证其余入口能加载运行。
	if catvodAsyncGenerator.MatchString(code) {
		code = catvodAsyncGenerator.ReplaceAllString(code, "async ")
		code = catvodYield.ReplaceAllString(code, "${1}await ")
	}
	return code, nil
}

func catvodProgram(manifest ModuleManifest, code []byte) (*goja.Program, error) {
	transformed, err := transformCatvodSpider(string(code))
	if err != nil {
		return nil, err
	}
	// FongMi 的 init(extend) 永远收到字符串：配置里 ext 是对象时序列化为 JSON 文本。
	extend := `""`
	if manifest.Catvod != nil && len(manifest.Catvod.Ext) > 0 {
		raw := strings.TrimSpace(string(manifest.Catvod.Ext))
		if strings.HasPrefix(raw, `"`) {
			extend = raw
		} else if quoted, err := json.Marshal(raw); err == nil {
			extend = string(quoted)
		}
	}
	wrapped := "(function(module, exports, host) {\n" + catvodShim +
		"\nvar __catvodExports = {};\n(function() {\n" + transformed +
		"\n})();\nmodule.exports = __catvodAdapt(__catvodExports.default, " + extend + ");\n})"
	return goja.Compile(manifest.ID+"/"+moduleEntry, wrapped, true)
}

func (module *jsModule) isCatvod() bool {
	return module.manifest.Runtime == moduleRuntimeCatvod
}

// catvodAddress 是 catvod 模块的网络策略：任意公网域名，但禁内网/环回/
// 本地服务端口与认证信息。返回 dynamic=true 让拨号层走 PublicNetworkOnly，
// 防 DNS 解析到内网地址（重绑定）。
func catvodAddress(raw string) (bool, error) {
	address, err := url.Parse(raw)
	if err != nil || address.Scheme != "https" && address.Scheme != "http" ||
		address.Hostname() == "" {
		return false, errors.New("请求地址无效")
	}
	if address.User != nil {
		return false, errors.New("爬虫请求不能包含认证信息")
	}
	if !isStandardPort(strings.ToLower(address.Scheme), address.Port()) {
		return false, fmt.Errorf("爬虫仅允许访问标准端口，%s 已拒绝", address.Host)
	}
	hostname := strings.ToLower(address.Hostname())
	if hostname == "localhost" || strings.HasSuffix(hostname, ".local") ||
		strings.HasSuffix(hostname, ".internal") || strings.HasSuffix(hostname, ".lan") ||
		strings.HasSuffix(hostname, ".home") {
		return false, fmt.Errorf("爬虫不能访问本地地址 %s", hostname)
	}
	if ip := net.ParseIP(hostname); ip != nil &&
		(ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() ||
			ip.IsLinkLocalMulticast() || ip.IsUnspecified() || ip.IsMulticast()) {
		return false, fmt.Errorf("爬虫不能访问内网地址 %s", hostname)
	}
	return true, nil
}

// ---- Promise 泵与异步宿主原语 ----

type catvodCompletion struct {
	deliver func()
}

type catvodTimer struct {
	id       int64
	deadline time.Time
	interval time.Duration
	fire     goja.Callable
}

type catvodRuntime struct {
	completions chan catvodCompletion
	semaphore   chan struct{}
	timers      map[int64]*catvodTimer
	nextTimer   int64
}

func newCatvodRuntime() *catvodRuntime {
	return &catvodRuntime{
		completions: make(chan catvodCompletion, 64),
		semaphore:   make(chan struct{}, catvodAsyncLimit),
		timers:      map[int64]*catvodTimer{},
	}
}

var catvodAsyncInvoker = goja.MustCompile("catvod-invoker", `(function(exports) {
	return function(name, encoded, done) {
		var target = exports[name];
		if (typeof target !== "function") {
			done(JSON.stringify({error: "模块未导出函数 " + name}));
			return;
		}
		var result;
		try {
			result = target.apply(exports, JSON.parse(encoded));
		} catch (error) {
			done(JSON.stringify({error: String(error && error.message || error)}));
			return;
		}
		Promise.resolve(result).then(function(value) {
			done(JSON.stringify({value: value === undefined ? null : value}));
		}, function(error) {
			done(JSON.stringify({error: String(error && error.message || error)}));
		});
	};
})`, true)

type catvodCallResult struct {
	Value json.RawMessage `json:"value"`
	Error string          `json:"error"`
}

// callAsync 在 VM 线程上跑 Promise 泵：异步 fetch 在 goroutine 执行，
// 完成回调与定时器都回到泵里执行，保证 goja 只被单线程触碰。
func (p *jsProvider) callAsync(ctx context.Context, instance *jsInstance,
	function string, result any, arguments ...any) error {
	encoded, err := json.Marshal(arguments)
	if err != nil {
		return err
	}
	if instance.catvod == nil {
		instance.catvod = newCatvodRuntime()
	}
	runtime := instance.catvod
	settled := false
	var outcome catvodCallResult
	done := func(payload string) {
		if settled {
			return
		}
		settled = true
		_ = json.Unmarshal([]byte(payload), &outcome)
	}
	noop, _ := goja.AssertFunction(instance.vm.Get("__catvodNoop"))
	if noop == nil {
		noopValue, err := instance.vm.RunString("(function() {})")
		if err != nil {
			return err
		}
		noop, _ = goja.AssertFunction(noopValue)
		_ = instance.vm.Set("__catvodNoop", noopValue)
	}
	interrupted := make(chan struct{})
	stop := context.AfterFunc(ctx, func() {
		instance.vm.Interrupt(ctx.Err())
		close(interrupted)
	})
	defer func() {
		if !stop() {
			<-interrupted
			instance.vm.ClearInterrupt()
		}
	}()
	if _, err := instance.invokeAsync(goja.Undefined(),
		instance.vm.ToValue(function), instance.vm.ToValue(string(encoded)),
		instance.vm.ToValue(done)); err != nil {
		return moduleError(ctx, err)
	}
	for !settled {
		// 先排空已完成回调与到期定时器，并借 noop 调用触发 goja 微任务队列。
		progressed := false
		for {
			select {
			case completion := <-runtime.completions:
				completion.deliver()
				progressed = true
			default:
				goto drained
			}
		}
	drained:
		now := time.Now()
		for id, timer := range runtime.timers {
			if !timer.deadline.After(now) {
				if timer.interval > 0 {
					timer.deadline = now.Add(timer.interval)
				} else {
					delete(runtime.timers, id)
				}
				if _, err := timer.fire(goja.Undefined()); err != nil {
					return moduleError(ctx, err)
				}
				progressed = true
			}
		}
		if _, err := noop(goja.Undefined()); err != nil {
			return moduleError(ctx, err)
		}
		if settled {
			break
		}
		if ctx.Err() != nil {
			instance.broken = true
			return ctx.Err()
		}
		var wait <-chan time.Time
		if len(runtime.timers) > 0 {
			nearest := time.Hour
			for _, timer := range runtime.timers {
				if remaining := time.Until(timer.deadline); remaining < nearest {
					nearest = remaining
				}
			}
			if nearest < 0 {
				nearest = 0
			}
			wait = time.After(nearest)
		}
		if !progressed && len(runtime.semaphore) == 0 && len(runtime.timers) == 0 {
			instance.broken = true
			return errors.New("爬虫异步任务无进展（等待的 Promise 永不落定）")
		}
		select {
		case completion := <-runtime.completions:
			completion.deliver()
		case <-wait:
		case <-ctx.Done():
			instance.broken = true
			return ctx.Err()
		}
	}
	if outcome.Error != "" {
		return errors.New(outcome.Error)
	}
	if len(outcome.Value) == 0 {
		outcome.Value = json.RawMessage("null")
	}
	return json.Unmarshal(outcome.Value, result)
}

// catvodHostMembers 是 shim 需要的异步原语，只注入 catvod 模块。
func (p *jsProvider) catvodHostMembers(instance *jsInstance) map[string]any {
	return map[string]any{
		"__asyncFetch": func(request jsFetchRequest, resolve goja.Callable) {
			if instance.catvod == nil {
				instance.catvod = newCatvodRuntime()
			}
			runtime := instance.catvod
			ctx := instance.ctx
			var body []byte
			if request.Body != nil && !goja.IsUndefined(request.Body) &&
				!goja.IsNull(request.Body) {
				body = instance.bytesOf(request.Body)
			}
			select {
			case runtime.semaphore <- struct{}{}:
			case <-ctx.Done():
				return
			}
			go func() {
				defer func() { <-runtime.semaphore }()
				response, err := p.fetch(ctx, request, body)
				result := jsFetchResponse{Status: response.Status,
					Headers: response.Header, URL: response.URL,
					Blocked: response.Blocked, Oversized: response.Oversized}
				body := response.Body
				payload := map[string]any{
					"status": result.Status, "headers": result.Headers,
					"url":     result.URL,
					"blocked": result.Blocked, "oversized": result.Oversized,
				}
				if err != nil {
					payload["error"] = err.Error()
				}
				runtime.completions <- catvodCompletion{deliver: func() {
					payload["body"] = instance.bytesValue(body)
					_, _ = resolve(goja.Undefined(), instance.vm.ToValue(payload))
				}}
			}()
		},
		"__setTimer": func(delayMS int64, interval bool, fire goja.Callable) int64 {
			if instance.catvod == nil {
				instance.catvod = newCatvodRuntime()
			}
			runtime := instance.catvod
			if len(runtime.timers) >= catvodTimerLimit {
				panic(instance.vm.NewTypeError("定时器数量超过上限"))
			}
			runtime.nextTimer++
			id := runtime.nextTimer
			timer := &catvodTimer{id: id, fire: fire,
				deadline: time.Now().Add(time.Duration(delayMS) * time.Millisecond)}
			if interval {
				timer.interval = time.Duration(delayMS) * time.Millisecond
			}
			runtime.timers[id] = timer
			return id
		},
		"__clearTimer": func(id int64) {
			if instance.catvod != nil {
				delete(instance.catvod.timers, id)
			}
		},
	}
}

// ---- 配置 JSON 导入 ----

type catvodSite struct {
	Key         string          `json:"key"`
	Name        string          `json:"name"`
	Type        int             `json:"type"`
	API         string          `json:"api"`
	Ext         json.RawMessage `json:"ext,omitempty"`
	Searchable  int             `json:"searchable,omitempty"`
	QuickSearch int             `json:"quickSearch,omitempty"`
	Filterable  int             `json:"filterable,omitempty"`
	Supported   bool            `json:"supported"`
	Reason      string          `json:"reason,omitempty"`
	ConfigURL   string          `json:"configUrl,omitempty"`
}

type catvodConfig struct {
	Sites []catvodSite `json:"sites"`
}

func classifyCatvodSite(site *catvodSite, base *url.URL) {
	site.API = strings.TrimSpace(site.API)
	if site.Name == "" {
		site.Name = site.Key
	}
	switch {
	case strings.HasPrefix(site.API, "csp_"):
		site.Reason = "Java 爬虫，暂不支持"
		return
	case strings.HasSuffix(strings.ToLower(site.API), ".py"):
		site.Reason = "Python 爬虫，暂不支持"
		return
	case site.Type != 3:
		site.Reason = "CMS 直连，暂不支持"
		return
	case !strings.HasSuffix(strings.ToLower(strings.Split(site.API, "?")[0]), ".js"):
		site.Reason = "不是 JS 爬虫，暂不支持"
		return
	}
	if base != nil {
		if resolved, err := base.Parse(site.API); err == nil {
			site.API = resolved.String()
		}
		// ext 是相对地址字符串时补全为绝对地址，爬虫 init 后自行拉取。
		var extText string
		if json.Unmarshal(site.Ext, &extText) == nil && extText != "" &&
			!strings.Contains(extText, "://") && !strings.HasPrefix(extText, "{") {
			if resolved, err := base.Parse(extText); err == nil {
				site.Ext, _ = json.Marshal(resolved.String())
			}
		}
	}
	if !strings.HasPrefix(site.API, "https://") && !strings.HasPrefix(site.API, "http://") {
		site.Reason = "爬虫地址不是 http(s) 链接"
		return
	}
	site.Supported = true
}

// catvodSites 解析 FongMi/TVBox 配置（地址或粘贴文本），列出站点与支持情况。
func (engine *nativeEngine) catvodSites(ctx context.Context, address, text string) (map[string]any, error) {
	raw := []byte(strings.TrimSpace(text))
	var base *url.URL
	if len(raw) == 0 {
		parsed, err := url.Parse(strings.TrimSpace(address))
		if err != nil || parsed.Scheme != "https" && parsed.Scheme != "http" ||
			parsed.Host == "" {
			return nil, errors.New("请填写配置地址，或粘贴配置 JSON")
		}
		base = parsed
		raw, err = engine.fetchLimited(ctx, parsed.String(), catvodConfigBytes)
		if err != nil {
			return nil, fmt.Errorf("下载配置失败：%w", err)
		}
	}
	var config catvodConfig
	if err := json.Unmarshal(raw, &config); err != nil {
		return nil, errors.New("配置不是有效的 JSON（带注释的配置请先去掉注释）")
	}
	if len(config.Sites) == 0 {
		return nil, errors.New("配置里没有 sites 站点列表")
	}
	for index := range config.Sites {
		classifyCatvodSite(&config.Sites[index], base)
		if base != nil {
			config.Sites[index].ConfigURL = base.String()
		}
	}
	return map[string]any{"sites": config.Sites}, nil
}

func catvodModuleID(siteKey string) string {
	var builder strings.Builder
	builder.WriteString("catvod-")
	for _, char := range strings.ToLower(siteKey) {
		if char >= 'a' && char <= 'z' || char >= '0' && char <= '9' ||
			char == '_' || char == '-' {
			builder.WriteRune(char)
		} else {
			builder.WriteByte('-')
		}
	}
	id := strings.Trim(builder.String(), "-")
	if len(id) > 32 {
		id = strings.Trim(id[:32], "-")
	}
	if id == "catvod" {
		id = "catvod-site"
	}
	return id
}

// prepareCatvodSite 下载单个 JS 爬虫，生成 manifest 并走现有暂存→确认→安装链。
func (engine *nativeEngine) prepareCatvodSite(ctx context.Context, raw json.RawMessage) (nativeModuleInfo, error) {
	var site catvodSite
	if err := json.Unmarshal(raw, &site); err != nil {
		return nativeModuleInfo{}, errors.New("站点信息无效")
	}
	classifyCatvodSite(&site, nil)
	if !site.Supported {
		return nativeModuleInfo{}, errors.New(site.Reason)
	}
	code, err := engine.fetchLimited(ctx, site.API, moduleEntryBytes)
	if err != nil {
		return nativeModuleInfo{}, fmt.Errorf("下载爬虫失败：%w", err)
	}
	adult := false
	manifest := ModuleManifest{
		ID:                catvodModuleID(site.Key),
		Name:              site.Name,
		Version:           "1.0.0",
		Description:       "FongMi JS 爬虫（catvod 兼容层）。该模块可访问任意公网网站，请只安装你信任的来源。",
		Runtime:           moduleRuntimeCatvod,
		API:               1,
		Hosts:             []string{},
		Capabilities:      []string{},
		Adult:             &adult,
		AllowEmptyCatalog: true,
		Catvod: &ModuleCatvod{
			SiteKey: site.Key, Ext: site.Ext,
			Searchable: site.Searchable, QuickSearch: site.QuickSearch,
			Filterable: site.Filterable, ConfigURL: site.ConfigURL,
			APIURL: site.API,
		},
	}
	if site.Searchable != 0 {
		manifest.Capabilities = append(manifest.Capabilities, "search")
	}
	manifestRaw, err := json.Marshal(manifest)
	if err != nil {
		return nativeModuleInfo{}, err
	}
	module, err := parseModule(manifestRaw, code)
	if err != nil {
		return nativeModuleInfo{}, fmt.Errorf("爬虫无法加载：%w", err)
	}
	if err := moduleConflict(module.manifest); err != nil {
		return nativeModuleInfo{}, err
	}
	var packed bytes.Buffer
	archive := zip.NewWriter(&packed)
	for name, content := range map[string][]byte{
		moduleManifest: manifestRaw, moduleEntry: code,
	} {
		writer, err := archive.Create(name)
		if err != nil {
			return nativeModuleInfo{}, err
		}
		if _, err := writer.Write(content); err != nil {
			return nativeModuleInfo{}, err
		}
	}
	if err := archive.Close(); err != nil {
		return nativeModuleInfo{}, err
	}
	folder := filepath.Join(engine.cacheDirectory, modulePackageFolder)
	if err := os.MkdirAll(folder, 0o700); err != nil {
		return nativeModuleInfo{}, err
	}
	tokenBytes := make([]byte, 16)
	if _, err := rand.Read(tokenBytes); err != nil {
		return nativeModuleInfo{}, err
	}
	info := moduleInfo(module.manifest)
	info.Token = hex.EncodeToString(tokenBytes)
	if err := os.WriteFile(filepath.Join(folder, info.Token+".zip"),
		packed.Bytes(), 0o600); err != nil {
		return nativeModuleInfo{}, err
	}
	if installed, err := readModule(filepath.Join(
		engine.downloader.moduleRoot(), module.manifest.ID)); err == nil {
		info.Installed, info.Previous = true, installed.manifest.Version
	}
	return info, nil
}
