package core

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf16"
	"unicode/utf8"

	"github.com/dop251/goja"
)

const (
	moduleMinAPIVersion = 1
	moduleAPIVersion    = 2
	moduleRuntimeJS     = "js"
	moduleDirectory     = "modules"
	moduleManifest      = "manifest.json"
	moduleEntry         = "main.js"
	moduleEntryBytes    = 4 << 20
	moduleStatePrefix   = "module-"
)

// 模块标识：小写字母/数字开头，允许下划线、连字符与点
// （反域名式 com.example.foo），最长 64。斜杠不允许，
// 标识直接用作安装目录名，不能穿越路径。
var moduleIDPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,63}$`)

var moduleCapabilityTypes = map[string][]reflect.Type{
	"search":          {reflect.TypeFor[Searcher](), reflect.TypeFor[WarningSearcher]()},
	"account":         {reflect.TypeFor[AccountProvider]()},
	"suggestions":     {reflect.TypeFor[Suggester]()},
	"recommendations": {reflect.TypeFor[Recommender]()},
	"danmaku":         {reflect.TypeFor[DanmakuProvider]()},
	"reviews":         {reflect.TypeFor[ReviewsProvider]()},
	"devices":         {reflect.TypeFor[DeviceProvider]()},
	"rankings":        {reflect.TypeFor[Ranker]()},
	"seasons":         {reflect.TypeFor[SeasonProvider]()},
	"cover":           {reflect.TypeFor[CoverResolver]()},
	"coverDecrypt":    {reflect.TypeFor[CoverDecryptProvider]()},
	"metadata":        {reflect.TypeFor[MetadataEnricher]()},
	"catalogState":    {reflect.TypeFor[CatalogStateful]()},
	"mediaAuth":       {reflect.TypeFor[MediaAuthorizer]()},
}

type ModuleRanking struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Description string `json:"description"`
	Group       string `json:"group,omitempty"`
	GroupName   string `json:"groupName,omitempty"`
}

type ModuleManifest struct {
	ID                string              `json:"id"`
	Name              string              `json:"name"`
	Version           string              `json:"version"`
	Description       string              `json:"description"`
	Runtime           string              `json:"runtime"`
	API               int                 `json:"api"`
	Hosts             []string            `json:"hosts"`
	DynamicHosts      *ModuleDynamicHosts `json:"dynamicHosts,omitempty"`
	Capabilities      []string            `json:"capabilities"`
	Adult             *bool               `json:"adult"`
	RequiresLogin     bool                `json:"requiresLogin"`
	AllowEmptyCatalog bool                `json:"allowEmptyCatalog"`

	Group              string   `json:"group"`
	GroupName          string   `json:"groupName"`
	EntryName          string   `json:"entryName"`
	Entry              string   `json:"entry,omitempty"`
	SkipVIPPrompt      bool     `json:"skipVipPrompt"`
	Aliases            []string `json:"aliases"`
	HostSuffixes       []string `json:"hostSuffixes"`
	BaseURL            string   `json:"baseUrl"`
	NoHostRotation     bool     `json:"noHostRotation"`
	KeepDetailEpisodes bool     `json:"keepDetailEpisodes"`
	ContinuousFeed     bool     `json:"continuousFeed"`
	BrowserFingerprint bool     `json:"browserFingerprint"`

	Rankings       []ModuleRanking `json:"rankings"`
	MediaAuthPaths []string        `json:"mediaAuthPaths"`

	Catvod *ModuleCatvod `json:"catvod,omitempty"`
}

type jsModule struct {
	manifest  ModuleManifest
	directory string
	// compileMu 串行懒编译：成功结果缓存复用，失败不缓存
	// （见 compiledProgram），下次调用重读文件重试。
	compileMu      sync.Mutex
	program        *goja.Program
	capabilities   map[reflect.Type]bool
	active         atomic.Pointer[jsProvider]
	dynamicMu      sync.RWMutex
	dynamicEntries []dynamicHostEntry
	discovered     map[string]time.Time
}

// compiledProgram 懒编译入口脚本：成功后缓存复用；失败
// （文件暂缺/读失败/语法错）不缓存——旧 sync.Once 把首次
// 失败钉死整个进程生命周期，文件修好/补回也恒报旧错，
// 只能重启。失败后下次调用重读重编，可自愈重试；并发
// 调用串行，不重复编译成功结果。
func (module *jsModule) compiledProgram() (*goja.Program, error) {
	module.compileMu.Lock()
	defer module.compileMu.Unlock()
	if module.program != nil {
		return module.program, nil
	}
	entryPath := filepath.Join(module.directory, moduleEntry)
	info, err := os.Stat(entryPath)
	if err != nil {
		return nil, err
	}
	if info.Size() > moduleEntryBytes {
		return nil, fmt.Errorf("%s 超过 %d MB", moduleEntry, moduleEntryBytes>>20)
	}
	code, err := os.ReadFile(entryPath)
	if err != nil {
		return nil, err
	}
	// 启动懒加载（readModuleManifest）不预编译，首次调用才
	// 走到这里：catvod 爬虫必须与安装时 parseModule 同口径
	// 过 catvodProgram（import/export 变换 + shim + ext 注入），
	// 旧实现一律普通模块包裹，重启后 JS 站点首次打开恒
	// SyntaxError 未载入，直到重装/刷新才恢复。
	code = normalizeModuleCode(code)
	var program *goja.Program
	if module.manifest.Runtime == moduleRuntimeCatvod {
		program, err = catvodProgram(module.manifest, code)
	} else {
		program, err = goja.Compile(
			module.manifest.ID+"/"+moduleEntry,
			"(function(module, exports, host) {"+string(code)+"\n})",
			true,
		)
	}
	if err != nil {
		return nil, err
	}
	module.program = program
	return program, nil
}

// normalizeModuleCode 把脚本源码归一为 UTF-8：本地 js 文件
// 常见 Windows 记事本存的 UTF-16（带/不带 BOM）与 ANSI/GBK
// 编码，原样喂 goja 不是 SyntaxError 就是中文字符串乱码。
// UTF-8 BOM 去掉；UTF-16 按 BOM 或 NUL 分布判定解码；
// 不是合法 UTF-8 的按 GB18030 解（GBK 是其子集）。合法
// UTF-8 原样返回，不改动正常脚本一字节。落盘文件不改写，
// 每次编译前归一，安装/懒加载/刷新三条链同口径。
func normalizeModuleCode(code []byte) []byte {
	if bytes.HasPrefix(code, []byte{0xEF, 0xBB, 0xBF}) {
		return code[3:]
	}
	if decoded, ok := decodeUTF16ModuleCode(code); ok {
		return decoded
	}
	if utf8.Valid(code) {
		return code
	}
	return []byte(decodeLegacyText(code, "gb18030"))
}

func decodeUTF16ModuleCode(code []byte) ([]byte, bool) {
	littleEndian := false
	body := code
	switch {
	case bytes.HasPrefix(code, []byte{0xFF, 0xFE}):
		littleEndian, body = true, code[2:]
	case bytes.HasPrefix(code, []byte{0xFE, 0xFF}):
		body = code[2:]
	default:
		// 无 BOM：ASCII 为主的 UTF-16 里 NUL 集中在同一奇偶位。
		sample := code
		if len(sample) > 512 {
			sample = sample[:512]
		}
		if len(sample) < 16 {
			return nil, false
		}
		var evenNul, oddNul int
		for index, value := range sample {
			if value != 0 {
				continue
			}
			if index%2 == 0 {
				evenNul++
			} else {
				oddNul++
			}
		}
		pairs := len(sample) / 2
		switch {
		case oddNul > pairs/3 && evenNul == 0:
			littleEndian = true
		case evenNul > pairs/3 && oddNul == 0:
		default:
			return nil, false
		}
	}
	if len(body)%2 != 0 {
		body = body[:len(body)-1]
	}
	units := make([]uint16, len(body)/2)
	for index := range units {
		if littleEndian {
			units[index] = uint16(body[2*index]) | uint16(body[2*index+1])<<8
		} else {
			units[index] = uint16(body[2*index])<<8 | uint16(body[2*index+1])
		}
	}
	return []byte(string(utf16.Decode(units))), true
}

var loadedModules = struct {
	sync.Mutex
	ids map[string]bool
}{ids: map[string]bool{}}

// readLimitedFile 限量读文件：磁盘上异常大的 manifest/main.js
// 不能在列表/启动加载时全量进内存 OOM。
func readLimitedFile(path string, limit int64) ([]byte, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, fmt.Errorf("%s 过大", filepath.Base(path))
	}
	return data, nil
}

func readModuleManifest(directory string) (*jsModule, error) {
	raw, err := readLimitedFile(filepath.Join(directory, moduleManifest), moduleManifestBytes)
	if err != nil {
		return nil, err
	}
	info, err := os.Stat(filepath.Join(directory, moduleEntry))
	if err != nil {
		return nil, err
	}
	if info.Size() > moduleEntryBytes {
		return nil, fmt.Errorf("%s 超过 %d MB", moduleEntry, moduleEntryBytes>>20)
	}
	manifest, capabilities, err := parseModuleManifest(raw)
	if err != nil {
		return nil, err
	}
	return &jsModule{manifest: manifest, directory: directory, capabilities: capabilities}, nil
}

func readModule(directory string) (*jsModule, error) {
	raw, err := readLimitedFile(filepath.Join(directory, moduleManifest), moduleManifestBytes)
	if err != nil {
		return nil, err
	}
	info, err := os.Stat(filepath.Join(directory, moduleEntry))
	if err != nil {
		return nil, err
	}
	if info.Size() > moduleEntryBytes {
		return nil, fmt.Errorf("%s 超过 %d MB", moduleEntry, moduleEntryBytes>>20)
	}
	code, err := readLimitedFile(filepath.Join(directory, moduleEntry), moduleEntryBytes)
	if err != nil {
		return nil, err
	}
	module, err := parseModule(raw, code)
	if err == nil {
		module.directory = directory
	}
	return module, err
}

func parseModuleManifest(raw []byte) (ModuleManifest, map[reflect.Type]bool, error) {
	var manifest ModuleManifest
	if err := json.Unmarshal(trimJSONBOM(raw), &manifest); err != nil {
		return manifest, nil, fmt.Errorf("%s 无法解析：%w", moduleManifest, err)
	}
	if !moduleIDPattern.MatchString(manifest.ID) {
		return manifest, nil, errors.New("模块标识只能用小写字母、数字、下划线、连字符和点，最长 64 个字符")
	}
	if strings.TrimSpace(manifest.Name) == "" {
		// 缺名称用标识兜底显示，不整包拒绝。
		manifest.Name = manifest.ID
	}
	// runtime 写法归一：缺省/空为 js，大小写与别名认齐；
	// 真正不认识的运行时仍拒绝（代码无从执行）。
	switch strings.ToLower(strings.TrimSpace(manifest.Runtime)) {
	case "", moduleRuntimeJS, "javascript":
		manifest.Runtime = moduleRuntimeJS
	case moduleRuntimeCatvod, "catvod", "catvod_js":
		manifest.Runtime = moduleRuntimeCatvod
	default:
		return manifest, nil, fmt.Errorf("不支持的模块运行时 %q", manifest.Runtime)
	}
	// 能力名大小写不敏感归一到规范名，未知能力（上游新版
	// 新增）丢弃该项而非整包拒绝，模块其余功能照常。
	manifest.Capabilities = normalizeCapabilities(manifest.Capabilities)
	// api 缺省按声明推导：用了 api2 特性（dynamicHosts /
	// coverDecrypt）即 api2，否则 api1。api 高于当前版本
	// （上游新模块）同样接受：未知能力已丢弃，宿主接口
	// 缺失只影响对应功能，不整包拒绝。显式 api1 却声明
	// api2 特性仍按原口径拒绝（声明自相矛盾）。
	if manifest.API < moduleMinAPIVersion {
		manifest.API = moduleMinAPIVersion
		if manifest.DynamicHosts != nil || slices.Contains(manifest.Capabilities, "coverDecrypt") {
			manifest.API = 2
		}
	}
	if manifest.Adult == nil {
		adult := false
		manifest.Adult = &adult
	}
	if err := validateStaticHosts(&manifest); err != nil {
		return manifest, nil, err
	}
	if err := validateDynamicHosts(&manifest); err != nil {
		return manifest, nil, err
	}
	capabilities := map[reflect.Type]bool{}
	for _, name := range manifest.Capabilities {
		for _, capability := range moduleCapabilityTypes[name] {
			capabilities[capability] = true
		}
	}
	if capabilities[reflect.TypeFor[CoverDecryptProvider]()] && manifest.API < 2 {
		return manifest, nil, errors.New("coverDecrypt 能力需要 api 为 2")
	}
	// mediaAuthPaths 缺前导斜杠自动补；只声明路径未声明能力
	// 时补能力（声明意图明确），只声明能力无路径时丢能力。
	paths := manifest.MediaAuthPaths[:0]
	for _, path := range manifest.MediaAuthPaths {
		if path = strings.TrimSpace(path); path != "" {
			if !strings.HasPrefix(path, "/") {
				path = "/" + path
			}
			paths = append(paths, path)
		}
	}
	manifest.MediaAuthPaths = paths
	if len(paths) > 0 && !capabilities[reflect.TypeFor[MediaAuthorizer]()] {
		manifest.Capabilities = append(manifest.Capabilities, "mediaAuth")
		for _, capability := range moduleCapabilityTypes["mediaAuth"] {
			capabilities[capability] = true
		}
	}
	if len(paths) == 0 && capabilities[reflect.TypeFor[MediaAuthorizer]()] {
		manifest.Capabilities = slices.DeleteFunc(manifest.Capabilities,
			func(name string) bool { return name == "mediaAuth" })
		delete(capabilities, reflect.TypeFor[MediaAuthorizer]())
	}
	// 榜单单条无效（缺标识/名称、重复）只丢该条。
	rankings := map[string]bool{}
	kept := manifest.Rankings[:0]
	for _, ranking := range manifest.Rankings {
		if strings.TrimSpace(ranking.ID) == "" || rankings[ranking.ID] {
			continue
		}
		if strings.TrimSpace(ranking.Name) == "" {
			ranking.Name = ranking.ID
		}
		rankings[ranking.ID] = true
		kept = append(kept, ranking)
	}
	manifest.Rankings = kept
	return manifest, capabilities, nil
}

// normalizeCapabilities 能力名归一：大小写不敏感匹配规范名、
// 去重、未知能力丢弃。
func normalizeCapabilities(names []string) []string {
	canonical := map[string]string{}
	for name := range moduleCapabilityTypes {
		canonical[strings.ToLower(name)] = name
	}
	seen := map[string]bool{}
	normalized := []string{}
	for _, name := range names {
		if known, ok := canonical[strings.ToLower(strings.TrimSpace(name))]; ok && !seen[known] {
			seen[known] = true
			normalized = append(normalized, known)
		}
	}
	return normalized
}

const (
	coverDecryptMaxRules     = 4
	coverDecryptMaxXORKeyLen = 256
	coverDecryptDefaultText  = 4096
)

var coverDecryptBlockCache = struct {
	sync.RWMutex
	blocks map[string]cipher.Block
}{blocks: map[string]cipher.Block{}}

func cachedCoverAESBlock(key []byte) (cipher.Block, error) {
	id := string(key)
	coverDecryptBlockCache.RLock()
	block, ok := coverDecryptBlockCache.blocks[id]
	coverDecryptBlockCache.RUnlock()
	if ok {
		return block, nil
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	coverDecryptBlockCache.Lock()
	if len(coverDecryptBlockCache.blocks) >= 64 {
		clear(coverDecryptBlockCache.blocks)
	}
	coverDecryptBlockCache.blocks[id] = block
	coverDecryptBlockCache.Unlock()
	return block, nil
}

func prepareCoverDecrypt(decrypt *CoverDecrypt) error {
	if decrypt == nil {
		return errors.New("coverDecrypt 项无效")
	}
	if decrypt.Limit < 0 {
		return errors.New("coverDecrypt.limit 不能为负数")
	}
	switch decrypt.Type {
	case "aes-cbc":
		key, err := hex.DecodeString(decrypt.Key)
		if err != nil || (len(key) != 16 && len(key) != 24 && len(key) != 32) {
			return errors.New("coverDecrypt.key 须为 16、24 或 32 字节的十六进制字符串")
		}
		iv, err := hex.DecodeString(decrypt.IV)
		if err != nil || len(iv) != aes.BlockSize {
			return errors.New("coverDecrypt.iv 须为 16 字节的十六进制字符串")
		}
		if decrypt.Padding != "" && decrypt.Padding != "pkcs7" && decrypt.Padding != "none" {
			return fmt.Errorf("coverDecrypt.padding 只支持 pkcs7 或 none，不支持 %q", decrypt.Padding)
		}
		if decrypt.Limit != 0 {
			return errors.New("coverDecrypt 为 aes-cbc 时不支持 limit")
		}
		block, err := cachedCoverAESBlock(key)
		if err != nil {
			return err
		}
		decrypt.block = block
		decrypt.keyBytes = key
		decrypt.ivBytes = iv
		return nil
	case "aes-ecb":
		key, err := hex.DecodeString(decrypt.Key)
		if err != nil || (len(key) != 16 && len(key) != 24 && len(key) != 32) {
			return errors.New("coverDecrypt.key 须为 16、24 或 32 字节的十六进制字符串")
		}
		if decrypt.IV != "" {
			return errors.New("coverDecrypt 为 aes-ecb 时不能声明 iv")
		}
		if decrypt.Padding != "" && decrypt.Padding != "none" && decrypt.Padding != "pkcs7" {
			return fmt.Errorf("coverDecrypt.padding 只支持 none 或 pkcs7，不支持 %q", decrypt.Padding)
		}
		if decrypt.Limit != 0 {
			return errors.New("coverDecrypt 为 aes-ecb 时不支持 limit")
		}
		block, err := cachedCoverAESBlock(key)
		if err != nil {
			return err
		}
		decrypt.block = block
		decrypt.keyBytes = key
		decrypt.ivBytes = nil
		return nil
	case "xor":
		key, err := hex.DecodeString(decrypt.Key)
		if err != nil || len(key) == 0 || len(key) > coverDecryptMaxXORKeyLen {
			return fmt.Errorf("coverDecrypt.key 须为 1 到 %d 字节的十六进制字符串", coverDecryptMaxXORKeyLen)
		}
		if decrypt.IV != "" {
			return errors.New("coverDecrypt 为 xor 时不能声明 iv")
		}
		if decrypt.Padding != "" {
			return errors.New("coverDecrypt 为 xor 时不能声明 padding")
		}
		decrypt.block = nil
		decrypt.keyBytes = key
		decrypt.ivBytes = nil
		return nil
	case "text-xor":
		key, err := hex.DecodeString(decrypt.Key)
		if err != nil || len(key) != 1 {
			return errors.New("coverDecrypt 为 text-xor 时 key 须为 1 字节的十六进制字符串")
		}
		if decrypt.IV != "" {
			return errors.New("coverDecrypt 为 text-xor 时不能声明 iv")
		}
		if decrypt.Padding != "" {
			return errors.New("coverDecrypt 为 text-xor 时不能声明 padding")
		}
		decrypt.block = nil
		decrypt.keyBytes = key
		decrypt.ivBytes = nil
		return nil
	default:
		return fmt.Errorf("coverDecrypt 只支持 aes-cbc、aes-ecb、xor 或 text-xor，不支持 %q", decrypt.Type)
	}
}

func validateCoverDecryptRules(rules []CoverDecrypt) error {
	if len(rules) == 0 {
		return nil
	}
	if len(rules) > coverDecryptMaxRules {
		return fmt.Errorf("coverDecrypt 最多声明 %d 条规则", coverDecryptMaxRules)
	}
	for index := range rules {
		if err := prepareCoverDecrypt(&rules[index]); err != nil {
			return err
		}
	}
	return nil
}

func parseModule(raw, code []byte) (*jsModule, error) {
	manifest, capabilities, err := parseModuleManifest(raw)
	if err != nil {
		return nil, err
	}
	if len(code) > moduleEntryBytes {
		return nil, fmt.Errorf("%s 超过 %d MB", moduleEntry, moduleEntryBytes>>20)
	}
	code = normalizeModuleCode(code)
	var program *goja.Program
	if manifest.Runtime == moduleRuntimeCatvod {
		program, err = catvodProgram(manifest, code)
	} else {
		program, err = goja.Compile(manifest.ID+"/"+moduleEntry, "(function(module, exports, host) {"+string(code)+"\n})", true)
	}
	if err != nil {
		return nil, err
	}
	return &jsModule{manifest: manifest, program: program, capabilities: capabilities}, nil
}

func (module *jsModule) descriptor() SourceDescriptor {
	var rankings []RankingBoard
	for _, ranking := range module.manifest.Rankings {
		rankings = append(rankings, RankingBoard{ID: ranking.ID, Source: module.manifest.ID, Name: ranking.Name, Description: ranking.Description, Group: ranking.Group, GroupName: ranking.GroupName})
	}
	var matchesHost func(string) bool
	if module.manifest.DynamicHosts != nil {
		matchesHost = module.allowsDynamicHost
	}
	return SourceDescriptor{
		Rankings:          rankings,
		ID:                module.manifest.ID,
		Name:              module.manifest.Name,
		Description:       module.manifest.Description,
		AllowEmptyCatalog: module.manifest.AllowEmptyCatalog,
		ValidCategory:     module.validCategory,

		Group:              module.manifest.Group,
		GroupName:          module.manifest.GroupName,
		EntryName:          module.manifest.EntryName,
		Adult:              *module.manifest.Adult,
		QuickSearch:        module.manifest.Catvod != nil && module.manifest.Catvod.QuickSearch != 0,
		SkipVIPPrompt:      module.manifest.SkipVIPPrompt,
		Aliases:            module.manifest.Aliases,
		HostSuffixes:       module.manifest.HostSuffixes,
		StaticHosts:        module.manifest.Hosts,
		MatchesHost:        matchesHost,
		BaseURL:            module.manifest.BaseURL,
		NoHostRotation:     module.manifest.NoHostRotation,
		KeepDetailEpisodes: module.manifest.KeepDetailEpisodes,
		ContinuousFeed:     module.manifest.ContinuousFeed,
		BrowserFingerprint: module.manifest.BrowserFingerprint,
	}
}

func (module *jsModule) allowsHost(host string) bool {
	return module.allowsStaticHost(host) || module.allowsDynamicHost(host)
}

func (d *Downloader) loadModules() {
	loadedModules.Lock()
	defer loadedModules.Unlock()
	for id := range loadedModules.ids {
		if previous, ok := d.provider(id); ok {
			if prevJS, ok := previous.(*jsProvider); ok {
				prevJS.shutdown()
			}
		}
		Unregister(id)
	}
	clear(loadedModules.ids)
	// 先收拾上次换位崩溃残留（退位旧版搬回/暂存清理），
	// 再装内置、扫目录，模块不因崩溃窗口永久消失。
	d.recoverModuleSwapsLocked()
	d.installBundledModulesLocked()
	entries, err := os.ReadDir(d.moduleRoot())
	if err != nil {
		if !errors.Is(err, fs.ErrNotExist) {
			d.recordModuleFailure("", err)
		}
		return
	}
	var names []string
	for _, entry := range entries {
		if entry.IsDir() && !strings.HasPrefix(entry.Name(), ".") {
			names = append(names, entry.Name())
		}
	}
	if len(names) <= 1 {
		for _, name := range names {
			d.registerModuleLocked(name)
		}
		return
	}
	type loadedModule struct {
		module *jsModule
		err    error
	}
	results := make([]loadedModule, len(names))
	root := d.moduleRoot()
	var wg sync.WaitGroup
	wg.Add(len(names))
	for index, name := range names {
		safeGo("module-manifest-load", func() {
			defer wg.Done()
			defer func() {
				if recovered := recover(); recovered != nil {
					results[index] = loadedModule{err: fmt.Errorf("模块清单读取异常：%v", recovered)}
					panic(recovered)
				}
			}()
			module, err := readModuleManifest(filepath.Join(root, name))
			results[index] = loadedModule{module: module, err: err}
		})
	}
	wg.Wait()
	for index, name := range names {
		loaded := results[index]
		module, err := loaded.module, loaded.err
		if err == nil && module.manifest.ID != name {
			err = fmt.Errorf("模块文件夹名应与标识 %q 一致", module.manifest.ID)
		}
		if err == nil {
			err = moduleConflict(module.manifest)
		}
		if err != nil {
			d.recordModuleFailure(name, err)
			continue
		}
		d.loadModuleDynamicHosts(module)
		Register(module.descriptor(), module.provider)
		loadedModules.ids[module.manifest.ID] = true
	}
}

func (d *Downloader) moduleRoot() string { return filepath.Join(d.cfg.dataDir, moduleDirectory) }

func (d *Downloader) reloadModuleLocked(id string) {
	if _, err := os.Stat(filepath.Join(d.moduleRoot(), id)); err != nil {
		if loadedModules.ids[id] {
			if previous, ok := d.provider(id); ok {
				if prevJS, ok := previous.(*jsProvider); ok {
					prevJS.shutdown()
				}
			}
			Unregister(id)
			delete(loadedModules.ids, id)
		}
		return
	}
	module, err := readModule(filepath.Join(d.moduleRoot(), id))
	if err == nil && module.manifest.ID != id {
		err = fmt.Errorf("模块文件夹名应与标识 %q 一致", module.manifest.ID)
	}
	if err == nil {
		err = moduleConflict(module.manifest)
	}
	if err != nil {
		d.recordModuleFailure(id, err)
		return
	}
	d.replaceModuleLocked(module)
}

func (d *Downloader) replaceModuleLocked(module *jsModule) {
	id := module.manifest.ID
	// parseModule 生成的新模块 directory 为空，catvod 本地持久化
	// 路径随之为空、热替换后 local 存储失效；统一补到安装目录。
	if module.directory == "" {
		module.directory = filepath.Join(d.moduleRoot(), id)
	}
	var state json.RawMessage
	var carriedHosts []string
	var carriedDiscovered []string
	var previousJS *jsProvider
	if previous, ok := d.provider(id); ok {
		if prevJS, ok := previous.(*jsProvider); ok {
			previousJS = prevJS
		}
		if stateful, ok := providerAs[CatalogStateful](previous); ok {
			state = stateful.CatalogState()
		}
		if prevJS, ok := previous.(*jsProvider); ok &&
			prevJS.module.manifest.DynamicHosts != nil &&
			module.manifest.DynamicHosts != nil &&
			prevJS.module.manifest.DynamicHosts.fingerprint() == module.manifest.DynamicHosts.fingerprint() {
			carriedHosts = prevJS.module.dynamicHostsSnapshot()
			carriedDiscovered = prevJS.module.discoveredHostsSnapshot()
		}
	}
	d.loadModuleDynamicHosts(module)
	if len(carriedHosts) > 0 && len(module.dynamicHostsSnapshot()) == 0 {
		module.restoreDynamicHosts(carriedHosts)
	}
	if len(carriedDiscovered) > 0 {
		module.recordDiscoveredHosts(carriedDiscovered...)
	}
	Replace(module.descriptor(), module.provider)
	loadedModules.ids[id] = true
	// 旧 provider 的代理/局域网监听/WS 必须关掉，否则旧爬虫
	// 继续占端口运行、播放地址仍分发到旧代码。
	if previousJS != nil {
		previousJS.shutdown()
	}
	if len(state) > 0 {
		if next, ok := d.provider(id); ok {
			if stateful, ok := providerAs[CatalogStateful](next); ok {
				stateful.RestoreCatalogState(state)
			}
		}
	}
}

func (d *Downloader) registerModuleLocked(name string) {
	module, err := readModuleManifest(filepath.Join(d.moduleRoot(), name))
	if err == nil && module.manifest.ID != name {
		err = fmt.Errorf("模块文件夹名应与标识 %q 一致", module.manifest.ID)
	}
	if err == nil {
		err = moduleConflict(module.manifest)
	}
	if err != nil {
		d.recordModuleFailure(name, err)
		return
	}
	d.loadModuleDynamicHosts(module)
	Register(module.descriptor(), module.provider)
	loadedModules.ids[module.manifest.ID] = true
}

func moduleConflict(manifest ModuleManifest) error {
	for _, name := range append([]string{manifest.ID}, manifest.Aliases...) {
		if owner, taken := registeredStaticSource(name); taken && owner != manifest.ID {
			return fmt.Errorf("模块标识或别名 %q 与已有站源 %q 重复", name, owner)
		}
	}
	return nil
}

func (d *Downloader) recordModuleFailure(module string, err error) {
	d.recordDiagnostic(diagnosticEvent{Time: time.Now(), Level: "error", Event: "module_load", Source: module, Message: err.Error()})
}
