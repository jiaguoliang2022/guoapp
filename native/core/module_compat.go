package core

// 模块/索引/配置的表示层兼容：上游与社区文件里同一字段的写法
// 并不统一（数字写成字符串、布尔写成 0/1、单值不套数组、
// 字段别名、版本带 v 前缀或少段、哈希大写等）。严格类型解码
// 会让一个字段写法不同就整包/整份配置导入失败。
//
// 这里只放宽「表示」：类型宽松、别名、缺字段默认值、未知字段
// 忽略。语义与安全校验不在这里放宽——hosts 的 SSRF 校验、
// dynamicHosts 来源须在 hosts 内、索引签名验签、sha256 比对
// 仍按原口径执行（见 module_dynamic_hosts.go、
// module_index_signature.go、module_index.go）。

import (
	"bytes"
	"encoding/json"
	"strconv"
	"strings"
)

// trimJSONBOM 去掉 UTF-8 BOM：Windows 记事本/部分工具导出的
// JSON 带 BOM，encoding/json 直接报 invalid character。
func trimJSONBOM(raw []byte) []byte {
	return bytes.TrimPrefix(bytes.TrimSpace(raw), []byte{0xEF, 0xBB, 0xBF})
}

// flexFields 是顶层对象的原始字段表，供别名/宽松类型取值。
type flexFields map[string]json.RawMessage

func decodeFlexFields(raw []byte) (flexFields, error) {
	var fields flexFields
	if err := json.Unmarshal(trimJSONBOM(raw), &fields); err != nil {
		return nil, err
	}
	if fields == nil {
		fields = flexFields{}
	}
	return fields, nil
}

// get 按别名顺序取第一个存在且非 null 的字段。
func (fields flexFields) get(keys ...string) (json.RawMessage, bool) {
	for _, key := range keys {
		if raw, ok := fields[key]; ok && strings.TrimSpace(string(raw)) != "null" {
			return raw, true
		}
	}
	return nil, false
}

func (fields flexFields) string(keys ...string) string {
	if raw, ok := fields.get(keys...); ok {
		if value, ok := flexRawString(raw); ok {
			return value
		}
	}
	return ""
}

func (fields flexFields) boolean(keys ...string) (bool, bool) {
	if raw, ok := fields.get(keys...); ok {
		return flexRawBool(raw)
	}
	return false, false
}

func (fields flexFields) integer(keys ...string) (int, bool) {
	if raw, ok := fields.get(keys...); ok {
		return flexRawInt(raw)
	}
	return 0, false
}

func (fields flexFields) stringList(keys ...string) []string {
	if raw, ok := fields.get(keys...); ok {
		return flexRawStringList(raw)
	}
	return nil
}

// flexRawString 接受字符串/数字/布尔并归一为字符串
// （version 写成 1.2、name 写成数字等）。
func flexRawString(raw json.RawMessage) (string, bool) {
	text := strings.TrimSpace(string(raw))
	if text == "" || text == "null" {
		return "", false
	}
	var quoted string
	if json.Unmarshal(raw, &quoted) == nil {
		return strings.TrimSpace(quoted), true
	}
	if text == "true" || text == "false" {
		return text, true
	}
	var number json.Number
	decoder := json.NewDecoder(strings.NewReader(text))
	decoder.UseNumber()
	if decoder.Decode(&number) == nil {
		return number.String(), true
	}
	return "", false
}

// flexRawBool 接受布尔、0/1 数字、"true"/"yes"/"on" 等字符串。
func flexRawBool(raw json.RawMessage) (bool, bool) {
	text := strings.TrimSpace(string(raw))
	switch text {
	case "true":
		return true, true
	case "false":
		return false, true
	case "", "null":
		return false, false
	}
	if value, ok := flexRawString(raw); ok {
		switch strings.ToLower(value) {
		case "true", "yes", "on", "1":
			return true, true
		case "false", "no", "off", "0", "":
			return false, true
		}
	}
	var number float64
	if json.Unmarshal(raw, &number) == nil {
		return number != 0, true
	}
	return false, false
}

// flexRawInt 接受数字、数字字符串、布尔（api: "2"、api: 2.0）。
func flexRawInt(raw json.RawMessage) (int, bool) {
	if value := catvodFlexibleIntPointer(raw); value != nil {
		return *value, true
	}
	if text, ok := flexRawString(raw); ok {
		switch strings.ToLower(text) {
		case "true", "yes", "on":
			return 1, true
		case "false", "no", "off":
			return 0, true
		}
		if parsed, err := strconv.ParseFloat(text, 64); err == nil {
			return int(parsed), true
		}
	}
	return 0, false
}

// flexRawStringList 接受数组（标量元素逐个字符串化、对象元素
// 丢弃）或单个字符串（逗号/分号/换行分隔也拆开）。
// hosts: "a.com"、capabilities: "search"、categories: "电影,电视剧"
// 这类写法不再让整份文件解码失败。
func flexRawStringList(raw json.RawMessage) []string {
	text := strings.TrimSpace(string(raw))
	if text == "" || text == "null" {
		return nil
	}
	if strings.HasPrefix(text, "[") {
		var items []json.RawMessage
		if json.Unmarshal(raw, &items) != nil {
			return nil
		}
		list := []string{}
		for _, item := range items {
			if value, ok := flexRawString(item); ok && value != "" {
				list = append(list, value)
			}
		}
		return list
	}
	if value, ok := flexRawString(raw); ok {
		parts := strings.FieldsFunc(value, func(char rune) bool {
			return char == ',' || char == ';' || char == '\n' || char == '，'
		})
		list := []string{}
		for _, part := range parts {
			if part = strings.TrimSpace(part); part != "" {
				list = append(list, part)
			}
		}
		return list
	}
	return nil
}

// parseModuleVersionParts 解析宽松版本号：可选 v 前缀、
// 1~4 段数字、-beta/+build 后缀忽略。无法解析返回 nil。
func parseModuleVersionParts(version string) []int {
	text := strings.TrimSpace(version)
	text = strings.TrimPrefix(strings.TrimPrefix(text, "v"), "V")
	if index := strings.IndexAny(text, "-+"); index >= 0 {
		text = text[:index]
	}
	if text == "" {
		return nil
	}
	parts := strings.Split(text, ".")
	if len(parts) > 4 {
		return nil
	}
	numbers := make([]int, len(parts))
	for index, part := range parts {
		if part == "" || len(part) > 9 {
			return nil
		}
		number, err := strconv.Atoi(part)
		if err != nil || number < 0 {
			return nil
		}
		numbers[index] = number
	}
	return numbers
}

// normalizeModuleVersion 把可解析版本归一为 x.y.z
// （"v1.2" -> "1.2.0"），保证版本比较/更新判断口径一致；
// 不可解析的原样保留（dev、latest 等）。
func normalizeModuleVersion(version string) string {
	text := strings.TrimSpace(version)
	parts := parseModuleVersionParts(text)
	if parts == nil {
		return text
	}
	for len(parts) < 3 {
		parts = append(parts, 0)
	}
	segments := make([]string, len(parts))
	for index, part := range parts {
		segments[index] = strconv.Itoa(part)
	}
	return strings.Join(segments, ".")
}

// UnmarshalJSON 宽松解析模块清单：字段别名、类型宽松、
// 缺字段默认值（adult 缺省 false、runtime 缺省 js 在
// parseModuleManifest 归一）、未知字段忽略。
func (manifest *ModuleManifest) UnmarshalJSON(raw []byte) error {
	fields, err := decodeFlexFields(raw)
	if err != nil {
		return err
	}
	manifest.ID = strings.ToLower(fields.string("id", "moduleId", "module_id", "key"))
	manifest.Name = fields.string("name", "title")
	manifest.Version = normalizeModuleVersion(fields.string("version", "ver"))
	manifest.Description = fields.string("description", "desc", "summary")
	manifest.Runtime = fields.string("runtime", "engine")
	if manifest.Runtime == "" {
		// 个别清单用 type 声明运行时，只认已知值，避免与
		// catvod 站点 type 语义混淆。
		if value := strings.ToLower(fields.string("type")); value == moduleRuntimeJS ||
			value == moduleRuntimeCatvod || value == "javascript" || value == "catvod" {
			manifest.Runtime = value
		}
	}
	manifest.API, _ = fields.integer("api", "apiVersion", "api_version")
	manifest.Hosts = fields.stringList("hosts", "host", "domains", "allowedHosts", "allowed_hosts")
	if dynamicRaw, ok := fields.get("dynamicHosts", "dynamic_hosts"); ok {
		var dynamic ModuleDynamicHosts
		if json.Unmarshal(dynamicRaw, &dynamic) == nil {
			manifest.DynamicHosts = &dynamic
		}
		// dynamicHosts 形态完全不对时忽略该声明（模块按
		// 静态 hosts 运行，权限只减不增），不整包拒绝。
	}
	manifest.Capabilities = fields.stringList("capabilities", "capability", "features")
	adult := false
	if value, ok := fields.boolean("adult", "isAdult", "is_adult", "nsfw"); ok {
		adult = value
	}
	manifest.Adult = &adult
	manifest.RequiresLogin, _ = fields.boolean("requiresLogin", "requires_login", "needLogin", "loginRequired")
	manifest.AllowEmptyCatalog, _ = fields.boolean("allowEmptyCatalog", "allow_empty_catalog")
	manifest.Group = fields.string("group")
	manifest.GroupName = fields.string("groupName", "group_name")
	manifest.EntryName = fields.string("entryName", "entry_name")
	manifest.Entry = fields.string("entry", "main")
	manifest.SkipVIPPrompt, _ = fields.boolean("skipVipPrompt", "skipVIPPrompt", "skip_vip_prompt")
	manifest.Aliases = fields.stringList("aliases", "alias")
	manifest.HostSuffixes = fields.stringList("hostSuffixes", "host_suffixes")
	manifest.BaseURL = fields.string("baseUrl", "baseURL", "base_url")
	manifest.NoHostRotation, _ = fields.boolean("noHostRotation", "no_host_rotation")
	manifest.KeepDetailEpisodes, _ = fields.boolean("keepDetailEpisodes", "keep_detail_episodes")
	manifest.ContinuousFeed, _ = fields.boolean("continuousFeed", "continuous_feed")
	manifest.BrowserFingerprint, _ = fields.boolean("browserFingerprint", "browser_fingerprint")
	if rankingsRaw, ok := fields.get("rankings", "ranking", "boards"); ok {
		var items []json.RawMessage
		if json.Unmarshal(rankingsRaw, &items) == nil {
			for _, item := range items {
				var ranking ModuleRanking
				if json.Unmarshal(item, &ranking) == nil {
					manifest.Rankings = append(manifest.Rankings, ranking)
				}
			}
		}
	}
	manifest.MediaAuthPaths = fields.stringList("mediaAuthPaths", "media_auth_paths")
	if catvodRaw, ok := fields.get("catvod"); ok {
		var catvod ModuleCatvod
		if json.Unmarshal(catvodRaw, &catvod) == nil {
			manifest.Catvod = &catvod
		}
	}
	return nil
}

// UnmarshalJSON 宽松解析榜单声明；纯字符串形态按 id=name 处理。
func (ranking *ModuleRanking) UnmarshalJSON(raw []byte) error {
	if value, ok := flexRawString(raw); ok {
		ranking.ID, ranking.Name = value, value
		return nil
	}
	fields, err := decodeFlexFields(raw)
	if err != nil {
		return err
	}
	ranking.ID = fields.string("id", "key")
	ranking.Name = fields.string("name", "title")
	ranking.Description = fields.string("description", "desc")
	ranking.Group = fields.string("group")
	ranking.GroupName = fields.string("groupName", "group_name")
	return nil
}

// UnmarshalJSON 宽松解析 dynamicHosts 声明（类型/别名），
// 语义校验仍在 validateDynamicHosts。
func (cfg *ModuleDynamicHosts) UnmarshalJSON(raw []byte) error {
	fields, err := decodeFlexFields(raw)
	if err != nil {
		return err
	}
	cfg.Mode = strings.ToLower(fields.string("mode", "type"))
	cfg.Sources = fields.stringList("sources", "source", "urls")
	cfg.Max, _ = fields.integer("max", "limit", "count")
	if value, ok := fields.boolean("httpsOnly", "https_only"); ok {
		cfg.HTTPSOnly = &value
	}
	cfg.IncludeSubdomains, _ = fields.boolean("includeSubdomains", "include_subdomains")
	return nil
}

// UnmarshalJSON 宽松解析 catvod 站点记录（旧版糖果写回的
// manifest 与上游变体同口径）。
func (catvod *ModuleCatvod) UnmarshalJSON(raw []byte) error {
	fields, err := decodeFlexFields(raw)
	if err != nil {
		return err
	}
	catvod.SiteKey = fields.string("siteKey", "site_key", "key")
	catvod.Type, _ = fields.integer("type")
	catvod.PlayURL = fields.string("playUrl", "playURL", "play_url")
	catvod.Categories = fields.stringList("categories", "category", "classes")
	if headerRaw, ok := fields.get("header", "headers"); ok {
		catvod.Header = append(json.RawMessage{}, headerRaw...)
	}
	catvod.Flags = fields.stringList("flags", "vipFlags")
	if extRaw, ok := fields.get("ext"); ok {
		catvod.Ext = append(json.RawMessage{}, extRaw...)
	}
	catvod.Searchable, _ = fields.integer("searchable")
	catvod.QuickSearch, _ = fields.integer("quickSearch", "quick_search")
	catvod.Filterable, _ = fields.integer("filterable")
	catvod.ConfigURL = fields.string("configUrl", "configURL", "config_url")
	catvod.APIURL = fields.string("apiUrl", "apiURL", "api_url", "api")
	catvod.CodeHash = strings.ToLower(fields.string("codeHash", "code_hash"))
	catvod.UpdatedAt = fields.string("updatedAt", "updated_at")
	catvod.Idj, _ = fields.boolean("idj")
	catvod.IdjType = fields.string("idjType", "idj_type")
	return nil
}

// UnmarshalJSON 宽松解析在线索引条目：repo 可写完整 GitHub
// 地址、tag 可不带 v、sha256 键别名与大写哈希归一、
// api/adult 等类型宽松。哈希值本身仍在下载时逐字节比对。
func (entry *moduleIndexEntry) UnmarshalJSON(raw []byte) error {
	fields, err := decodeFlexFields(raw)
	if err != nil {
		return err
	}
	entry.ID = strings.ToLower(fields.string("id", "moduleId", "module_id", "key"))
	entry.Name = fields.string("name", "title")
	if entry.Name == "" {
		entry.Name = entry.ID
	}
	entry.Version = normalizeModuleVersion(fields.string("version", "ver"))
	entry.Description = fields.string("description", "desc", "summary")
	entry.API, _ = fields.integer("api", "apiVersion", "api_version")
	if entry.API < 1 {
		entry.API = 1
	}
	entry.Adult, _ = fields.boolean("adult", "isAdult", "nsfw")
	entry.RequiresLogin, _ = fields.boolean("requiresLogin", "requires_login", "needLogin", "loginRequired")
	entry.Repo = normalizeIndexRepo(fields.string("repo", "repository", "github"))
	entry.Path = strings.Trim(fields.string("path", "dir", "directory"), "/")
	entry.Tag = fields.string("tag", "release", "versionTag")
	if entry.Tag == "" && entry.Version != "" {
		// 未声明 tag 时按 v<version> 推导（上游索引惯例）。
		entry.Tag = "v" + entry.Version
	}
	entry.Bundled, _ = fields.boolean("bundled")
	entry.SHA256 = map[string]string{}
	if hashesRaw, ok := fields.get("sha256", "hashes", "checksums"); ok {
		var hashes flexFields
		if json.Unmarshal(hashesRaw, &hashes) == nil {
			aliases := map[string][]string{
				moduleManifest: {moduleManifest, "manifest"},
				moduleEntry:    {moduleEntry, "main", "code", "entry", "index.js"},
			}
			for name, keys := range aliases {
				if value := strings.ToLower(hashes.string(keys...)); value != "" {
					entry.SHA256[name] = value
				}
			}
		}
	}
	return nil
}

// normalizeIndexRepo 把 https://github.com/owner/repo(.git)
// 形态归一为 owner/repo，其余原样返回交 usable 校验。
func normalizeIndexRepo(repo string) string {
	text := strings.TrimSpace(repo)
	for _, prefix := range []string{
		"https://github.com/", "http://github.com/",
		"github.com/", "git@github.com:",
	} {
		if rest, ok := strings.CutPrefix(text, prefix); ok {
			text = rest
			break
		}
	}
	text = strings.TrimSuffix(strings.Trim(text, "/"), ".git")
	return text
}

// UnmarshalJSON 宽松解析云更新清单：format 类型宽松、
// apis 键与条目字段别名；sha256/sig 校验在调用方不变。
func (manifest *managedModuleManifest) UnmarshalJSON(raw []byte) error {
	fields, err := decodeFlexFields(raw)
	if err != nil {
		return err
	}
	manifest.Format, _ = fields.integer("format", "version")
	manifest.APIs = map[string]managedModuleRelease{}
	if apisRaw, ok := fields.get("apis", "api", "releases"); ok {
		var releases map[string]json.RawMessage
		if json.Unmarshal(apisRaw, &releases) == nil {
			for key, item := range releases {
				var release managedModuleRelease
				if json.Unmarshal(item, &release) == nil {
					manifest.APIs[key] = release
				}
			}
		}
	}
	return nil
}

func (release *managedModuleRelease) UnmarshalJSON(raw []byte) error {
	fields, err := decodeFlexFields(raw)
	if err != nil {
		return err
	}
	release.Version = normalizeModuleVersion(fields.string("version", "ver"))
	release.SHA256 = strings.ToLower(fields.string("sha256", "hash", "checksum"))
	release.Sig = fields.string("sig", "signature")
	release.Path = strings.Trim(fields.string("path", "file", "name"), "/")
	return nil
}
