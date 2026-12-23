package core

// idj1 插件订阅兼容（i短剧上游格式）：订阅 JSON
// {name, plugins:[{id,name,manifest,type,adult,version}], cms:[...]}
// 没有 sites，此前被 sites-only 过滤静默吞掉，Candy 根目录
// 放了也识别不出来。这里把 plugins 合成为 idj 站点、cms
// 合成为 type4 站点，走与 FongMi 配置相同的分类/选择/
// 安装链；插件包 .idjplugin（{manifest, files} JSON）
// 转成糖果模块（runtime catvod-js + catvod.idj 标记），
// 运行时由 catvod_shim 的 __idjAdapt 把 idj 契约
// （home/category/search/detail/play 单参数对象）适配成
// FongMi 五入口，复用同一 JS 引擎与网络策略，不另造孤岛。
// adult 插件照常列出并标限制级，默认不预选（选择对话框
// 口径在 Dart 侧），不静默全装 400 条。

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strings"
	"time"
)

// idjPluginTypes 糖果能播的插件类型；其余明确标注不支持。
var idjPlayableTypes = map[string]bool{"video": true, "shortdrama": true, "": true}

func idjTypeLabel(pluginType string) string {
	switch strings.ToLower(strings.TrimSpace(pluginType)) {
	case "video":
		return "视频"
	case "shortdrama":
		return "短剧"
	case "comic":
		return "漫画"
	case "novel":
		return "小说"
	case "music":
		return "音乐"
	case "live":
		return "直播"
	default:
		return pluginType
	}
}

// synthesizeSubscriptionSites 把无 sites 的上游订阅/多仓/
// 直播配置合成站点列表：plugins（idj 插件）、cms（苹果
// CMS 采集站 -> type4）、urls/storeHouse（多仓 -> 明确
// 提示逐个载入）、lives（直播已删 -> 明确标注）、单个
// .idjplugin 包 / 单个插件 manifest.json。识别不了返回 nil，
// 调用方仍按空配置给明确提示，不静默。
func synthesizeSubscriptionSites(fields flexFields) []catvodSite {
	return synthesizeSubscriptionSitesMode(fields, true)
}

// synthesizeSubscriptionSitesMode includeFallback=false 时
// 只合成 plugins/cms（与 sites 并存的混合配置），多仓/
// 直播/单插件兜底只在无 sites 时才合成，避免正常配置
// 带 lives 字段被多塞一个直播占位站。
func synthesizeSubscriptionSitesMode(fields flexFields, includeFallback bool) []catvodSite {
	var sites []catvodSite
	if raw, ok := fields.get("plugins", "plugin"); ok {
		var items []json.RawMessage
		if json.Unmarshal(raw, &items) == nil {
			for _, item := range items {
				if site, ok := idjPluginSite(item); ok {
					sites = append(sites, site)
				}
			}
		}
	}
	if raw, ok := fields.get("cms", "cmsSites", "collects"); ok {
		var items []json.RawMessage
		if json.Unmarshal(raw, &items) == nil {
			for _, item := range items {
				if site, ok := cmsSubscriptionSite(item); ok {
					sites = append(sites, site)
				}
			}
		}
	}
	if len(sites) > 0 || !includeFallback {
		return sites
	}
	// 多仓：urls/storeHouse 里是多个配置地址，单接口模型
	// 不能一次全载，逐个列出并说明，地址可复制单独载入。
	for _, key := range []string{"urls", "storeHouse", "storehouse", "repos"} {
		raw, ok := fields.get(key)
		if !ok {
			continue
		}
		var items []json.RawMessage
		if json.Unmarshal(raw, &items) != nil {
			continue
		}
		for _, item := range items {
			entry, err := decodeFlexFields(item)
			name, address := "", ""
			if err == nil {
				name = entry.string("name", "title")
				address = entry.string("url", "api", "address")
			} else {
				_ = json.Unmarshal(item, &address)
			}
			if address == "" {
				continue
			}
			if name == "" {
				name = address
			}
			sites = append(sites, catvodSite{
				Key: "repo:" + address, Name: name, API: address,
				Reason:    "多仓配置：请复制这个仓库地址单独载入（单接口一次载入一个仓库）",
				malformed: true,
			})
		}
		if len(sites) > 0 {
			return sites
		}
	}
	// 只有直播/解析的配置：明确说清，不报「没有 sites」。
	if raw, ok := fields.get("lives", "live"); ok {
		var items []json.RawMessage
		if json.Unmarshal(raw, &items) == nil && len(items) > 0 {
			return []catvodSite{{
				Key: "lives", Name: "直播源",
				Reason:    "这份配置只有直播源，糖果已不支持直播，请换带影视站点的配置",
				malformed: true,
			}}
		}
	}
	// 模块仓库索引 {modules:[{repo,tag,sha256}]} 不是影视
	// 配置：明确指去向，不报「没有 sites」。
	if raw, ok := fields.get("modules", "items", "list"); ok {
		var items []json.RawMessage
		if json.Unmarshal(raw, &items) == nil && len(items) > 0 {
			if entry, err := decodeFlexFields(items[0]); err == nil &&
				(entry.string("repo", "repository") != "" || entry.string("tag") != "") {
				return []catvodSite{{
					Key: "module-index", Name: "模块仓库索引",
					Reason:    "这是模块仓库索引（index.json），请在「模块 › 仓库与接口」填它的网络地址切换在线仓库，不要当影视配置载入",
					malformed: true,
				}}
			}
		}
	}
	// 单个插件包 {manifest, files} 或单个 manifest.json
	// {id, entry, type, ...}：合成一个 idj 站点，api 由
	// 调用方以配置地址补（粘贴文本时 ext 内嵌整包）。
	if site, ok := singleIdjSite(fields); ok {
		return []catvodSite{site}
	}
	return nil
}

func idjPluginSite(raw json.RawMessage) (catvodSite, bool) {
	entry, err := decodeFlexFields(raw)
	if err != nil {
		return catvodSite{}, false
	}
	id := entry.string("id", "key")
	manifest := entry.string("manifest", "url", "api", "download")
	name := entry.string("name", "title")
	if id == "" && manifest == "" {
		return catvodSite{}, false
	}
	if id == "" {
		id = manifest
	}
	if name == "" {
		name = id
	}
	adult, _ := entry.boolean("adult", "isAdult", "nsfw")
	searchable := 1
	return catvodSite{
		Key: id, Name: name, Type: 3, API: manifest,
		Adult: adult, Idj: true, Subscription: true,
		IdjType:    strings.ToLower(entry.string("type", "kind")),
		Version:    entry.string("version", "ver"),
		Searchable: &searchable,
	}, true
}

// cmsSubscriptionSite 苹果 CMS 采集站条目：字符串地址或
// {name, api/url/baseUrl}，映射 type4（内置适配器走
// CMS provide JSON 协议）。api 只给域名时补标准采集路径
// 不臆测：原样交给 type4 适配器容忍。
func cmsSubscriptionSite(raw json.RawMessage) (catvodSite, bool) {
	var address string
	if json.Unmarshal(raw, &address) == nil && strings.TrimSpace(address) != "" {
		address = strings.TrimSpace(address)
		return catvodSite{
			Key: "cms:" + address, Name: address, Type: 4, API: address,
			Subscription: true,
		}, true
	}
	entry, err := decodeFlexFields(raw)
	if err != nil {
		return catvodSite{}, false
	}
	address = entry.string("api", "url", "baseUrl", "base_url", "host", "address")
	if address == "" {
		return catvodSite{}, false
	}
	name := entry.string("name", "title")
	if name == "" {
		name = address
	}
	key := entry.string("id", "key")
	if key == "" {
		key = "cms:" + address
	}
	adult, _ := entry.boolean("adult", "isAdult", "nsfw")
	site := catvodSite{
		Key: key, Name: name, Type: 4, API: address,
		Adult: adult, Subscription: true,
		Version: entry.string("version", "ver"),
	}
	if headerRaw, ok := entry.get("header", "headers"); ok {
		site.Header = append(json.RawMessage{}, headerRaw...)
	}
	return site, true
}

func singleIdjSite(fields flexFields) (catvodSite, bool) {
	// {manifest:{...}, files:{...}} 整包。
	if raw, ok := fields.get("manifest"); ok {
		manifestFields, err := decodeFlexFields(raw)
		if err == nil && manifestFields.string("id") != "" {
			adult, _ := manifestFields.boolean("adult", "isAdult", "nsfw")
			searchable := 1
			return catvodSite{
				Key:  manifestFields.string("id"),
				Name: manifestFields.string("name", "title"),
				Type: 3, Adult: adult, Idj: true,
				IdjType:    strings.ToLower(manifestFields.string("type", "kind")),
				Version:    manifestFields.string("version", "ver"),
				Searchable: &searchable,
			}, true
		}
	}
	// 单个 manifest.json：有 id+entry+type 且无 sites。
	if fields.string("id") != "" && fields.string("entry") != "" &&
		fields.string("type") != "" {
		adult, _ := fields.boolean("adult", "isAdult", "nsfw")
		searchable := 1
		return catvodSite{
			Key: fields.string("id"), Name: fields.string("name", "title"),
			Type: 3, Adult: adult, Idj: true,
			IdjType:    strings.ToLower(fields.string("type", "kind")),
			Version:    fields.string("version", "ver"),
			Searchable: &searchable,
		}, true
	}
	return catvodSite{}, false
}

// classifyIdjSite idj 插件站点分类：影视类可装，漫画/
// 小说/音乐/直播明确标注；api 相对地址按配置地址补全
// （本地 Candy 订阅里写相对 .idjplugin 路径同样通）。
func classifyIdjSite(site *catvodSite, base *url.URL) {
	if base != nil && site.API != "" {
		site.API = resolveCatvodRelative(base, site.API)
	}
	if !idjPlayableTypes[site.IdjType] {
		site.Reason = fmt.Sprintf("%s插件暂不支持（糖果只播影视/短剧），已跳过", idjTypeLabel(site.IdjType))
		return
	}
	if site.API == "" {
		// 单插件粘贴文本：整包在 ext 里，api 由配置地址补；
		// 两者都没有才是不支持。
		if len(site.Ext) == 0 && base == nil {
			site.Reason = "插件没有下载地址，无法安装"
			return
		}
		if base != nil {
			site.API = base.String()
		}
	}
	if !catvodAPIAddressSupported(site.API, base) && len(site.Ext) == 0 {
		site.Reason = "插件地址不是 http(s) 链接（相对路径需从订阅地址或本地文件导入）"
		return
	}
	site.Supported = true
}

type idjManifest struct {
	ID           string   `json:"id"`
	Name         string   `json:"name"`
	Version      string   `json:"version"`
	Description  string   `json:"description"`
	Type         string   `json:"type"`
	Adult        bool     `json:"adult"`
	Entry        string   `json:"entry"`
	Capabilities []string `json:"capabilities"`
	Permissions  struct {
		HTTP    []string `json:"http"`
		Media   []string `json:"media"`
		Storage bool     `json:"storage"`
		Login   bool     `json:"login"`
	} `json:"permissions"`
	Settings []struct {
		Key     string `json:"key"`
		Default any    `json:"default"`
	} `json:"settings"`
	Update struct {
		URL string `json:"url"`
	} `json:"update"`
	Integrity struct {
		Files map[string]string `json:"files"`
	} `json:"integrity"`
}

// parseIdjPackage 解析 .idjplugin 整包 {manifest, files}，
// 校验 integrity 的 sha256（有则必验）；manifest-only
// （无 files）返回 code=nil，调用方按 entry 同目录补脚本。
func parseIdjPackage(raw []byte) (idjManifest, []byte, error) {
	var manifest idjManifest
	trimmed := bytes.TrimSpace(trimJSONBOM(raw))
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return manifest, nil, errors.New("不是 idj 插件包")
	}
	var pack struct {
		Manifest json.RawMessage   `json:"manifest"`
		Files    map[string]string `json:"files"`
	}
	if json.Unmarshal(trimmed, &pack) == nil && len(pack.Manifest) > 0 {
		if err := json.Unmarshal(pack.Manifest, &manifest); err != nil {
			return manifest, nil, fmt.Errorf("插件 manifest 无法解析：%w", err)
		}
		entry := manifest.Entry
		if entry == "" {
			entry = "main.js"
		}
		code, ok := pack.Files[entry]
		if !ok {
			// files 里只有一份脚本时用它，不因 entry 写法卡死。
			if len(pack.Files) == 1 {
				for _, only := range pack.Files {
					code, ok = only, true
				}
			}
		}
		if !ok {
			return manifest, nil, fmt.Errorf("插件包里缺少入口脚本 %s", entry)
		}
		if expected := manifest.Integrity.Files[entry]; expected != "" {
			sum := sha256.Sum256([]byte(code))
			actual := "sha256-" + base64.StdEncoding.EncodeToString(sum[:])
			if actual != expected {
				return manifest, nil, errors.New("插件包校验失败（integrity 不匹配），已拒绝安装")
			}
		}
		return manifest, []byte(code), nil
	}
	// 单个 manifest.json。
	if err := json.Unmarshal(trimmed, &manifest); err != nil || manifest.ID == "" {
		return manifest, nil, errors.New("不是 idj 插件包")
	}
	return manifest, nil, nil
}

func isIdjPackageBytes(raw []byte) bool {
	_, _, err := parseIdjPackage(raw)
	return err == nil
}

// idjModuleManifest 把 idj manifest 转成糖果模块清单：
// id 与站点 key 同派生（catvodModuleID），Dart 侧
// androidSpiderSiteId 同规则，keepIds/排序不分叉。
func idjModuleManifest(manifest idjManifest, site catvodSite, code []byte) ModuleManifest {
	adult := manifest.Adult || site.Adult
	name := strings.TrimSpace(manifest.Name)
	if name == "" {
		name = site.Name
	}
	version := strings.TrimSpace(manifest.Version)
	if version == "" {
		version = site.Version
	}
	if version == "" {
		version = "1.0.0"
	}
	pluginType := strings.ToLower(strings.TrimSpace(manifest.Type))
	if pluginType == "" {
		pluginType = site.IdjType
	}
	description := strings.TrimSpace(manifest.Description)
	note := "idj 插件（" + idjTypeLabel(pluginType) + "）。该插件可访问其声明的公网域名，请只安装你信任的来源。"
	if description != "" {
		description += " " + note
	} else {
		description = note
	}
	// settings 默认值进 ext，运行时 host.settings 读它；
	// 用户改设置不在本批范围，默认值保证插件能跑。
	settings := map[string]any{}
	for _, setting := range manifest.Settings {
		if setting.Key != "" && setting.Default != nil {
			settings[setting.Key] = setting.Default
		}
	}
	ext, _ := json.Marshal(settings)
	capabilities := []string{}
	for _, capability := range manifest.Capabilities {
		if capability == "search" {
			capabilities = append(capabilities, "search")
		}
	}
	if len(capabilities) == 0 && site.searchableValue() != 0 {
		capabilities = append(capabilities, "search")
	}
	apiURL := site.API
	if manifest.Update.URL != "" {
		apiURL = manifest.Update.URL
	}
	return ModuleManifest{
		ID:                catvodModuleID(manifest.ID),
		Name:              name,
		Version:           version,
		Description:       description,
		Runtime:           moduleRuntimeCatvod,
		API:               1,
		Hosts:             []string{},
		Capabilities:      capabilities,
		Adult:             &adult,
		RequiresLogin:     manifest.Permissions.Login,
		AllowEmptyCatalog: true,
		Catvod: &ModuleCatvod{
			SiteKey: manifest.ID, Type: 3, Ext: ext,
			Searchable:  site.searchableValue(),
			QuickSearch: intValue(site.QuickSearch),
			Filterable:  site.filterableValue(),
			ConfigURL:   stripCatvodLocalToken(site.ConfigURL),
			APIURL:      stripCatvodLocalToken(apiURL),
			CodeHash:    catvodCodeHash(code),
			UpdatedAt:   time.Now().UTC().Format(time.RFC3339),
			Idj:         true,
			IdjType:     pluginType,
		},
	}
}

// fetchIdjPlugin 取插件包并转模块清单+代码：ext 内嵌整包
// （粘贴）、api 远程/本地文件、manifest-only 时按 entry
// 同目录补脚本，三条路同一出口。
func (engine *nativeEngine) fetchIdjPlugin(
	ctx context.Context, site catvodSite,
) (ModuleManifest, []byte, error) {
	var raw []byte
	if len(site.Ext) > 0 {
		// ext 可能是整包 JSON 对象或 JSON 文本字符串。
		var text string
		if json.Unmarshal(site.Ext, &text) == nil && strings.HasPrefix(strings.TrimSpace(text), "{") {
			raw = []byte(text)
		} else if isIdjPackageBytes(site.Ext) {
			raw = site.Ext
		}
	}
	if len(raw) == 0 {
		if site.API == "" {
			return ModuleManifest{}, nil, errors.New("插件没有下载地址，无法安装")
		}
		fetched, err := engine.fetchCatvodCode(ctx, site.API)
		if err != nil {
			return ModuleManifest{}, nil, fmt.Errorf("下载插件失败：%w", err)
		}
		raw = fetched
	}
	manifest, code, err := parseIdjPackage(raw)
	if err != nil {
		return ModuleManifest{}, nil, err
	}
	if !idjPlayableTypes[strings.ToLower(strings.TrimSpace(manifest.Type))] {
		return ModuleManifest{}, nil, fmt.Errorf(
			"%s插件暂不支持（糖果只播影视/短剧）", idjTypeLabel(manifest.Type))
	}
	if code == nil {
		// manifest-only：entry 脚本在 manifest 同目录。
		entry := manifest.Entry
		if entry == "" {
			entry = "main.js"
		}
		base, parseErr := url.Parse(site.API)
		if parseErr != nil || base.Host == "" && base.Scheme != "file" {
			return ModuleManifest{}, nil, errors.New("插件 manifest 缺少入口脚本且无同目录地址可补")
		}
		entryURL := *base
		entryURL.Path = path.Join(path.Dir(base.Path), path.Base(entry))
		entryURL.RawQuery = ""
		fetched, err := engine.fetchCatvodCode(ctx, entryURL.String())
		if err != nil {
			return ModuleManifest{}, nil, fmt.Errorf("下载插件脚本失败：%w", err)
		}
		code = fetched
	}
	if len(code) > moduleEntryBytes {
		return ModuleManifest{}, nil, fmt.Errorf("插件脚本超过 %d MB", moduleEntryBytes>>20)
	}
	return idjModuleManifest(manifest, site, code), code, nil
}

// packIdjModule 把 idj 整包字节转成糖果模块 zip（热加载/
// 文件/地址直接装 .idjplugin 时走 prepareModule 同链）。
func packIdjModule(raw []byte) ([]byte, error) {
	manifest, code, err := parseIdjPackage(raw)
	if err != nil {
		return nil, err
	}
	if code == nil {
		return nil, errors.New("插件包缺少入口脚本（只有 manifest 时请用订阅或地址导入）")
	}
	if !idjPlayableTypes[strings.ToLower(strings.TrimSpace(manifest.Type))] {
		return nil, fmt.Errorf("%s插件暂不支持（糖果只播影视/短剧）", idjTypeLabel(manifest.Type))
	}
	converted := idjModuleManifest(manifest, catvodSite{
		Key: manifest.ID, Name: manifest.Name, Adult: manifest.Adult,
		IdjType: strings.ToLower(manifest.Type), Version: manifest.Version,
	}, code)
	manifestRaw, err := json.Marshal(converted)
	if err != nil {
		return nil, err
	}
	var packed bytes.Buffer
	archive := zip.NewWriter(&packed)
	for name, content := range map[string][]byte{
		moduleManifest: manifestRaw, moduleEntry: code,
	} {
		writer, err := archive.Create(name)
		if err != nil {
			return nil, err
		}
		if _, err := writer.Write(content); err != nil {
			return nil, err
		}
	}
	if err := archive.Close(); err != nil {
		return nil, err
	}
	return packed.Bytes(), nil
}

// refreshIdjModule 已装 idj 插件更新检查：按记录的插件
// 地址（update.url 优先）拉新版，比代码哈希，有变化才
// 写盘热重载；失败保留旧版并报错，不静默。
func (engine *nativeEngine) refreshIdjModule(
	ctx context.Context, id string, manifest ModuleManifest, directory string,
) (catvodRefreshResult, error) {
	result := catvodRefreshResult{ID: id, Name: manifest.Name}
	site := catvodSite{
		Key: manifest.Catvod.SiteKey, Name: manifest.Name,
		API: manifest.Catvod.APIURL, ConfigURL: manifest.Catvod.ConfigURL,
		Idj: true, IdjType: manifest.Catvod.IdjType,
		Adult: manifest.Adult != nil && *manifest.Adult,
	}
	if site.API == "" {
		return result, errors.New("插件没有记录来源地址，无法检查更新")
	}
	updated, code, err := engine.fetchIdjPlugin(ctx, site)
	if err != nil {
		return result, err
	}
	stamp := filepath.Join(directory, ".catvod-checked")
	if updated.Catvod.CodeHash == manifest.Catvod.CodeHash &&
		updated.Version == manifest.Version {
		_ = writeFileAtomic(stamp, []byte(time.Now().UTC().Format(time.RFC3339)), 0o600)
		return result, nil
	}
	manifestRaw, err := json.Marshal(updated)
	if err != nil {
		return result, err
	}
	module, err := parseModule(manifestRaw, code)
	if err != nil {
		return result, fmt.Errorf("新版插件无法加载，保留旧版：%w", err)
	}
	localRaw, _ := os.ReadFile(filepath.Join(directory, catvodLocalFile))
	d := engine.downloader
	loadedModules.Lock()
	defer loadedModules.Unlock()
	if err := d.writeModuleLocked(id, manifestRaw, code); err != nil {
		return result, err
	}
	if len(localRaw) > 0 {
		_ = writeFileAtomic(filepath.Join(directory, catvodLocalFile), localRaw, 0o600)
	}
	_ = writeFileAtomic(stamp, []byte(time.Now().UTC().Format(time.RFC3339)), 0o600)
	d.replaceModuleLocked(module)
	result.Updated = true
	result.Name = updated.Name
	return result, nil
}
