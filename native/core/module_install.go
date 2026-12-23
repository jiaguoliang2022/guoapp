package core

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
)

const (
	modulePackageBytes  = 8 << 20
	moduleManifestBytes = 64 << 10
	modulePackageFolder = "module-packages"
	modulePackageTTL    = time.Hour
)

var modulePackageToken = regexp.MustCompile(`^[0-9a-f]{32}$`)

type nativeModuleDynamicHosts struct {
	Mode              string   `json:"mode"`
	Sources           []string `json:"sources,omitempty"`
	Max               int      `json:"max"`
	HTTPSOnly         bool     `json:"httpsOnly"`
	IncludeSubdomains bool     `json:"includeSubdomains,omitempty"`
	Active            []string `json:"active,omitempty"`
}

type nativeModuleInfo struct {
	ID              string                    `json:"id"`
	Name            string                    `json:"name"`
	Version         string                    `json:"version"`
	Description     string                    `json:"description"`
	API             int                       `json:"api,omitempty"`
	Hosts           []string                  `json:"hosts"`
	DynamicHosts    *nativeModuleDynamicHosts `json:"dynamicHosts,omitempty"`
	Capabilities    []string                  `json:"capabilities"`
	Adult           bool                      `json:"adult"`
	RequiresLogin   bool                      `json:"requiresLogin,omitempty"`
	Installed       bool                      `json:"installed"`
	Bundled         bool                      `json:"bundled,omitempty"`
	BundledOriginal bool                      `json:"bundledOriginal"`
	Previous        string                    `json:"previous,omitempty"`
	Token           string                    `json:"token,omitempty"`
	Error           string                    `json:"error,omitempty"`
	Runtime         string                    `json:"runtime,omitempty"`
	ConfigURL       string                    `json:"configUrl,omitempty"`
	// SiteType 是影视配置站点 type（type4 在线接口为 4）：
	// type4 与 JS 爬虫共用 catvod-js 运行时，靠它在界面分类，
	// 不把在线接口混进 JS 文件夹。普通模块为 0。
	SiteType int `json:"siteType,omitempty"`
}

func moduleInfo(manifest ModuleManifest) nativeModuleInfo {
	var dynamic *nativeModuleDynamicHosts
	if cfg := manifest.DynamicHosts; cfg != nil {
		dynamic = &nativeModuleDynamicHosts{
			Mode:              cfg.Mode,
			Sources:           cfg.Sources,
			Max:               cfg.effectiveMax(),
			HTTPSOnly:         cfg.httpsOnly(),
			IncludeSubdomains: cfg.IncludeSubdomains,
		}
	}
	return nativeModuleInfo{
		ID:            manifest.ID,
		Name:          manifest.Name,
		Version:       manifest.Version,
		Description:   manifest.Description,
		API:           manifest.API,
		Hosts:         manifest.Hosts,
		DynamicHosts:  dynamic,
		Capabilities:  manifest.Capabilities,
		Adult:         manifest.Adult != nil && *manifest.Adult,
		RequiresLogin: manifest.RequiresLogin,
		Runtime:       manifest.Runtime,
		ConfigURL:     catvodConfigURL(manifest),
		SiteType:      catvodSiteType(manifest),
	}
}

// catvodSiteType 透传影视配置站点 type，供界面把 type4 在线
// 接口与 JS 爬虫分开分类（两者运行时同为 catvod-js）。
func catvodSiteType(manifest ModuleManifest) int {
	if manifest.Catvod == nil {
		return 0
	}
	return manifest.Catvod.Type
}

func (engine *nativeEngine) activeModuleDynamicHosts(module *jsModule) []string {
	if module == nil || module.manifest.DynamicHosts == nil {
		return nil
	}
	if p, ok := engine.downloader.provider(module.manifest.ID); ok {
		if active, ok := p.(*jsProvider); ok {
			return active.module.dynamicHostsSnapshot()
		}
	}
	return engine.downloader.readStoredDynamicHosts(module)
}

func (engine *nativeEngine) modules() ([]nativeModuleInfo, error) {
	entries, err := os.ReadDir(engine.downloader.moduleRoot())
	if errors.Is(err, os.ErrNotExist) {
		return []nativeModuleInfo{}, nil
	}
	if err != nil {
		return nil, err
	}
	items := []nativeModuleInfo{}
	for _, entry := range entries {
		if !entry.IsDir() || strings.HasPrefix(entry.Name(), ".") {
			continue
		}
		module, err := readModuleManifest(filepath.Join(engine.downloader.moduleRoot(), entry.Name()))
		if err != nil {
			items = append(items, nativeModuleInfo{ID: entry.Name(), Name: entry.Name(), Error: err.Error()})
			continue
		}
		info := moduleInfo(module.manifest)
		info.Bundled = isBundledModule(module.manifest.ID)
		info.BundledOriginal = info.Bundled && engine.downloader.isBundledOriginalLocked(module.manifest.ID)
		if info.DynamicHosts != nil {
			info.DynamicHosts.Active = engine.activeModuleDynamicHosts(module)
		}
		if !registeredProviderSource(module.manifest.ID) {
			info.Error = "模块未能加载，详见诊断日志"
		}
		items = append(items, info)
	}
	return items, nil
}

func (engine *nativeEngine) prepareModule(ctx context.Context, file, address, indexed string, bundled bool) (nativeModuleInfo, error) {
	var raw []byte
	var err error
	switch {
	case indexed != "":
		raw, err = engine.indexedModulePackage(ctx, indexed, bundled, address)
	case address != "":
		raw, err = engine.downloadModulePackage(ctx, address)
	default:
		raw, err = readModulePackage(file)
	}
	if err != nil {
		return nativeModuleInfo{}, err
	}
	// .idjplugin 整包（JSON）直接装：转成模块 zip 再走
	// 同一条暂存→安装链，热加载/文件/地址三入口一致。
	if isIdjPackageBytes(raw) {
		packed, packErr := packIdjModule(raw)
		if packErr != nil {
			return nativeModuleInfo{}, packErr
		}
		raw = packed
	}
	module, err := unpackModule(raw)
	if err != nil {
		return nativeModuleInfo{}, err
	}
	if indexed != "" && module.manifest.ID != indexed {
		return nativeModuleInfo{}, fmt.Errorf("索引里的 %s 实际是模块 %s", indexed, module.manifest.ID)
	}
	if err := moduleConflict(module.manifest); err != nil {
		return nativeModuleInfo{}, err
	}
	folder := filepath.Join(engine.cacheDirectory, modulePackageFolder)
	if err := os.MkdirAll(folder, 0o700); err != nil {
		return nativeModuleInfo{}, err
	}
	if entries, err := os.ReadDir(folder); err == nil {
		cutoff := time.Now().Add(-modulePackageTTL)
		for _, entry := range entries {
			if info, err := entry.Info(); err == nil && info.ModTime().Before(cutoff) {
				_ = os.Remove(filepath.Join(folder, entry.Name()))
			}
		}
	}
	token := make([]byte, 16)
	_, _ = rand.Read(token)
	info := moduleInfo(module.manifest)
	info.Token = hex.EncodeToString(token)
	info.Bundled = isBundledModule(module.manifest.ID)
	if err := os.WriteFile(filepath.Join(folder, info.Token+".zip"), raw, 0o600); err != nil {
		return nativeModuleInfo{}, err
	}
	if installed, err := readModuleManifest(filepath.Join(engine.downloader.moduleRoot(), module.manifest.ID)); err == nil {
		info.Installed, info.Previous = true, installed.manifest.Version
	}
	return info, nil
}

func (engine *nativeEngine) installModule(token string) (map[string]any, error) {
	if !modulePackageToken.MatchString(token) {
		return nil, errors.New("安装包已失效，请重新选择")
	}
	staged := filepath.Join(engine.cacheDirectory, modulePackageFolder, token+".zip")
	raw, err := os.ReadFile(staged)
	if err != nil {
		return nil, errors.New("安装包已失效，请重新选择")
	}
	manifest, code, err := modulePackageFiles(raw)
	if err != nil {
		return nil, err
	}
	module, err := parseModule(manifest, code)
	if err != nil {
		return nil, err
	}
	d := engine.downloader
	loadedModules.Lock()
	defer loadedModules.Unlock()
	if err := moduleConflict(module.manifest); err != nil {
		return nil, err
	}
	id := module.manifest.ID
	if err := d.writeModuleLocked(id, manifest, code); err != nil {
		return nil, err
	}
	if err := d.markBundledRemoved(id, false); err != nil {
		return nil, err
	}
	_ = os.Remove(staged)
	d.replaceModuleLocked(module)
	if !registeredProviderSource(id) {
		return nil, errors.New("模块已写入但未能加载，详见诊断日志")
	}
	return map[string]any{"source": id, "sources": engine.sourceList()}, nil
}

func (engine *nativeEngine) uninstallModule(name string) (map[string]any, error) {
	if name == "" || !filepath.IsLocal(name) || filepath.Base(name) != name || strings.HasPrefix(name, ".") {
		return nil, errors.New("模块标识无效")
	}
	d := engine.downloader
	loadedModules.Lock()
	defer loadedModules.Unlock()
	// 内置模块（红果）不能删除：装的是内置原版时直接拒绝；
	// 第三方同名替换版卸载后恢复内置原版，不算删除内置。
	bundledOriginal := false
	if isBundledModule(name) {
		bundledOriginal = d.isBundledOriginalLocked(name)
		if bundledOriginal {
			return nil, errors.New("内置站源不能删除")
		}
	}
	if err := os.RemoveAll(filepath.Join(d.moduleRoot(), name)); err != nil {
		return nil, err
	}
	d.removeModuleDynamicHosts(name)
	if isBundledModule(name) {
		if err := d.restoreBundledModuleLocked(name); err != nil {
			return nil, err
		}
	} else {
		d.reloadModuleLocked(name)
	}
	return map[string]any{"sources": engine.sourceList()}, nil
}

// isBundledOriginalLocked 判断磁盘上装的是否为随包内置原版（清单与脚本
// 字节与内置一致）。文件缺失/损坏视为原版，同样受内置保护、不可删除。
func (d *Downloader) isBundledOriginalLocked(id string) bool {
	modules, _ := readBundledModules()
	module, ok := modules[id]
	if !ok {
		return false
	}
	raw, err := os.ReadFile(filepath.Join(d.moduleRoot(), id, moduleManifest))
	if err != nil {
		return true
	}
	code, err := os.ReadFile(filepath.Join(d.moduleRoot(), id, moduleEntry))
	if err != nil {
		return true
	}
	return bytes.Equal(raw, module.raw) && bytes.Equal(code, module.code)
}

// writeFileSync 写文件并 fsync 后才返回：落盘内容在
// rename 就位前已 durable，断电不留半截文件。目录同步
// 尽力而为（Windows 不支持目录 fsync，忽略错误）。
func writeFileSync(path string, raw []byte, perm os.FileMode) error {
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, perm)
	if err != nil {
		return err
	}
	if _, err := file.Write(raw); err != nil {
		_ = file.Close()
		return err
	}
	if err := file.Sync(); err != nil {
		_ = file.Close()
		return err
	}
	return file.Close()
}

func syncDirBestEffort(directory string) {
	if handle, err := os.Open(directory); err == nil {
		_ = handle.Sync()
		_ = handle.Close()
	}
}

// writeFileAtomic 同目录临时文件 + rename 原子替换：读者
// 只见旧版或新版，不见截断中的半截内容。
func writeFileAtomic(path string, raw []byte, perm os.FileMode) error {
	temporary := path + ".tmp"
	if err := writeFileSync(temporary, raw, perm); err != nil {
		return err
	}
	if err := os.Rename(temporary, path); err != nil {
		_ = os.Remove(temporary)
		return err
	}
	syncDirBestEffort(filepath.Dir(path))
	return nil
}

// recoverModuleSwapsLocked 收拾 writeModuleLocked 换位
// 中途崩溃的残留：新版未就位（target 缺失）就把退位的
// 旧版搬回；新版已就位则删退位旧版；未完成的暂存目录
// 直接清。启动 loadModules 与每次写模块前调用，模块
// 不因一次崩溃永久消失。
func (d *Downloader) recoverModuleSwapsLocked() {
	root := d.moduleRoot()
	entries, err := os.ReadDir(root)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		name := entry.Name()
		switch {
		case strings.HasPrefix(name, ".") && strings.HasSuffix(name, ".installing"):
			_ = os.RemoveAll(filepath.Join(root, name))
		case strings.HasPrefix(name, ".") && strings.HasSuffix(name, ".retired"):
			id := strings.TrimSuffix(strings.TrimPrefix(name, "."), ".retired")
			target := filepath.Join(root, id)
			if _, err := os.Stat(target); os.IsNotExist(err) {
				_ = os.Rename(filepath.Join(root, name), target)
			} else {
				_ = os.RemoveAll(filepath.Join(root, name))
			}
		}
	}
}

// writeModuleLocked 原子换位写模块：新版先完整写进同级
// 暂存目录（含保留的本地持久化并 fsync），旧版退位到
// .<id>.retired 后暂存 rename 就位，最后删退位旧版。
// 旧实现先 RemoveAll(target) 再 rename，中间崩溃/断电
// 模块整包消失；现在任一步失败旧版原样保留（退位后
// 就位失败立即搬回），崩溃残留由 recoverModuleSwapsLocked
// 在下次启动/写入时收拾。
func (d *Downloader) writeModuleLocked(id string, manifest, code []byte) error {
	root := d.moduleRoot()
	if err := os.MkdirAll(root, 0o700); err != nil {
		return err
	}
	d.recoverModuleSwapsLocked()
	temporary := filepath.Join(root, "."+id+".installing")
	if err := os.RemoveAll(temporary); err != nil {
		return err
	}
	if err := os.MkdirAll(temporary, 0o700); err != nil {
		return err
	}
	defer os.RemoveAll(temporary)
	if err := writeFileSync(filepath.Join(temporary, moduleManifest), manifest, 0o600); err != nil {
		return err
	}
	if err := writeFileSync(filepath.Join(temporary, moduleEntry), code, 0o600); err != nil {
		return err
	}
	target := filepath.Join(root, id)
	// 热替换保留模块本地持久化（catvod local 键值与刷新戳）：
	// 整目录替换会把登录态/本地存储一并删掉，更新后失效。
	// 刷新戳连 mtime 一起保留：节流按 mtime 算，只保留内容
	// 重写会把 mtime 刷成现在，每次重装都把 24 小时节流
	// 重新计时，远程更新检查被无限推迟。保留文件写进
	// 暂存目录随换位一起就位，不在就位后补写留窗口。
	for _, name := range []string{catvodLocalFile, ".catvod-checked"} {
		path := filepath.Join(target, name)
		raw, err := os.ReadFile(path)
		if err != nil || len(raw) == 0 {
			continue
		}
		staged := filepath.Join(temporary, name)
		if err := writeFileSync(staged, raw, 0o600); err != nil {
			return err
		}
		if info, err := os.Stat(path); err == nil {
			_ = os.Chtimes(staged, info.ModTime(), info.ModTime())
		}
	}
	syncDirBestEffort(temporary)
	retired := filepath.Join(root, "."+id+".retired")
	if _, err := os.Stat(target); err == nil {
		if err := os.RemoveAll(retired); err != nil {
			return err
		}
		if err := os.Rename(target, retired); err != nil {
			return err
		}
	}
	if err := os.Rename(temporary, target); err != nil {
		// 就位失败把旧版搬回，不留空目录。
		if _, statErr := os.Stat(retired); statErr == nil {
			_ = os.Rename(retired, target)
		}
		return err
	}
	syncDirBestEffort(root)
	_ = os.RemoveAll(retired)
	return nil
}

func (engine *nativeEngine) downloadModulePackage(ctx context.Context, address string) ([]byte, error) {
	parsed, err := url.Parse(strings.TrimSpace(address))
	if err != nil || (parsed.Scheme != "https" && parsed.Scheme != "http") || parsed.Host == "" {
		return nil, errors.New("请填写以 http:// 或 https:// 开头的安装包地址")
	}
	raw, err := engine.fetchLimited(ctx, parsed.String(), modulePackageBytes)
	if err != nil {
		return nil, fmt.Errorf("下载安装包失败：%w", err)
	}
	return raw, nil
}

func (engine *nativeEngine) fetchLimited(ctx context.Context, address string, limit int) ([]byte, error) {
	return engine.fetchLimitedUA(ctx, address, limit, "")
}

// fetchLimitedUA 同 fetchLimited，但显式设置 User-Agent（空 = 客户端默认）。
// FongMi/TVBox 接口站常按 UA 下发配置，导入链路需要伪装影视类 UA。
func (engine *nativeEngine) fetchLimitedUA(ctx context.Context, address string, limit int, userAgent string) ([]byte, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return nil, err
	}
	if userAgent != "" {
		request.Header.Set("User-Agent", userAgent)
	}
	// 地址带 user:pass@ 时转 Basic Auth 头并清掉 URL 凭据，
	// 避免重定向/错误信息里带出密码。
	if request.URL.User != nil {
		password, _ := request.URL.User.Password()
		request.SetBasicAuth(request.URL.User.Username(), password)
		request.URL.User = nil
	}
	response, err := engine.downloader.client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d", response.StatusCode)
	}
	return readLimitedBody(response.Body, limit)
}

func readLimitedBody(reader io.Reader, limit int) ([]byte, error) {
	raw, err := io.ReadAll(io.LimitReader(reader, int64(limit)+1))
	if err != nil {
		return nil, err
	}
	if len(raw) > limit {
		if limit >= 1<<20 {
			return nil, fmt.Errorf("文件超过 %d MB", limit>>20)
		}
		return nil, fmt.Errorf("文件超过 %d KB", limit>>10)
	}
	return raw, nil
}

func readModulePackage(file string) ([]byte, error) {
	handle, err := os.Open(file)
	if err != nil {
		return nil, errors.New("无法读取所选文件")
	}
	defer handle.Close()
	raw, err := io.ReadAll(io.LimitReader(handle, modulePackageBytes+1))
	if err != nil {
		return nil, errors.New("无法读取所选文件")
	}
	if len(raw) > modulePackageBytes {
		return nil, fmt.Errorf("安装包超过 %d MB", modulePackageBytes>>20)
	}
	return raw, nil
}

func unpackModule(raw []byte) (*jsModule, error) {
	manifest, code, err := modulePackageFiles(raw)
	if err != nil {
		return nil, err
	}
	return parseModule(manifest, code)
}

// modulePackageFiles 从模块包 zip 取清单与入口脚本。
// 兼容形态：清单在根目录或任意层文件夹（外部工具多套一层）、
// __MACOSX/点文件等打包垃圾忽略、多份清单取最浅且同目录有
// 脚本的一份、入口可由清单 entry/main 声明或用 index.js、
// 清单文件名大小写不敏感。路径穿越条目一律不认。
func modulePackageFiles(raw []byte) (manifest, code []byte, err error) {
	archive, err := zip.NewReader(bytes.NewReader(raw), int64(len(raw)))
	if err != nil {
		return nil, nil, errors.New("安装包不是有效的 zip 文件")
	}
	files := map[string]*zip.File{}
	var manifests []string
	for _, file := range archive.File {
		name := strings.TrimPrefix(strings.ReplaceAll(file.Name, `\`, "/"), "./")
		if name == "" || strings.HasSuffix(name, "/") ||
			strings.HasPrefix(name, "__MACOSX/") ||
			strings.Contains(name, "/__MACOSX/") {
			continue
		}
		traversal := false
		for _, segment := range strings.Split(name, "/") {
			if segment == ".." {
				traversal = true
			}
		}
		if traversal {
			continue
		}
		files[name] = file
		if strings.EqualFold(path.Base(name), moduleManifest) &&
			!strings.HasPrefix(path.Base(name), ".") {
			manifests = append(manifests, name)
		}
	}
	if len(manifests) == 0 {
		return nil, nil, fmt.Errorf("安装包里应有 %s 和 %s", moduleManifest, moduleEntry)
	}
	// 最浅的清单优先，同层按路径排序保证确定性。
	slices.SortFunc(manifests, func(a, b string) int {
		if depth := strings.Count(a, "/") - strings.Count(b, "/"); depth != 0 {
			return depth
		}
		return strings.Compare(a, b)
	})
	var lastErr error
	for _, manifestName := range manifests {
		manifestData, readErr := readPackageFile(files[manifestName], moduleManifestBytes)
		if readErr != nil {
			lastErr = readErr
			continue
		}
		folder, _ := path.Split(manifestName)
		codeFile := packageEntryFile(files, folder, manifestData)
		if codeFile == nil {
			lastErr = fmt.Errorf("安装包里缺少 %s", moduleEntry)
			continue
		}
		codeData, readErr := readPackageFile(codeFile, moduleEntryBytes)
		if readErr != nil {
			lastErr = readErr
			continue
		}
		return manifestData, codeData, nil
	}
	return nil, nil, lastErr
}

// packageEntryFile 在清单同目录找入口脚本：清单 entry/main
// 声明（只认同目录文件名，不认路径穿越）> main.js >
// index.js > 同目录唯一 .js/.mjs；同目录没有时退到包内
// 最浅的 main.js/index.js（清单与脚本分目录打包形态）。
func packageEntryFile(files map[string]*zip.File, folder string, manifestRaw []byte) *zip.File {
	// 入口文件名大小写不敏感：Windows 打包常见 Main.JS /
	// INDEX.JS，清单 MANIFEST.JSON 本就 EqualFold 认，入口
	// 只认小写时多脚本包会报缺少 main.js。精确命中优先，
	// 其次同目录大小写变体（排序保证确定性）。
	find := func(name string) *zip.File {
		if file := files[name]; file != nil {
			return file
		}
		var variants []string
		for candidate := range files {
			if strings.EqualFold(candidate, name) {
				variants = append(variants, candidate)
			}
		}
		if len(variants) == 0 {
			return nil
		}
		slices.Sort(variants)
		return files[variants[0]]
	}
	var declared ModuleManifest
	if json.Unmarshal(trimJSONBOM(manifestRaw), &declared) == nil && declared.Entry != "" {
		entry := path.Base(strings.ReplaceAll(declared.Entry, `\`, "/"))
		if entry != "." && entry != "/" {
			if file := find(folder + entry); file != nil {
				return file
			}
		}
	}
	for _, name := range []string{moduleEntry, "index.js", "main.mjs", "index.mjs"} {
		if file := find(folder + name); file != nil {
			return file
		}
	}
	var scripts []string
	for name := range files {
		if dir, base := path.Split(name); dir == folder &&
			(strings.HasSuffix(strings.ToLower(base), ".js") ||
				strings.HasSuffix(strings.ToLower(base), ".mjs")) {
			scripts = append(scripts, name)
		}
	}
	if len(scripts) == 1 {
		return files[scripts[0]]
	}
	// 包内任意位置最浅的 main.js/index.js 兜底。
	var fallback []string
	for name := range files {
		if base := path.Base(name); strings.EqualFold(base, moduleEntry) ||
			strings.EqualFold(base, "index.js") {
			fallback = append(fallback, name)
		}
	}
	if len(fallback) > 0 {
		slices.SortFunc(fallback, func(a, b string) int {
			if depth := strings.Count(a, "/") - strings.Count(b, "/"); depth != 0 {
				return depth
			}
			return strings.Compare(a, b)
		})
		return files[fallback[0]]
	}
	return nil
}

func readPackageFile(file *zip.File, limit int) ([]byte, error) {
	if file == nil {
		return nil, fmt.Errorf("安装包里缺少 %s", moduleEntry)
	}
	if file.UncompressedSize64 > uint64(limit) {
		return nil, fmt.Errorf("%s 超过 %d KB", path.Base(file.Name), limit>>10)
	}
	reader, err := file.Open()
	if err != nil {
		return nil, fmt.Errorf("无法解压 %s", path.Base(file.Name))
	}
	defer reader.Close()
	data, err := io.ReadAll(io.LimitReader(reader, int64(limit)+1))
	if err != nil {
		return nil, fmt.Errorf("无法解压 %s", path.Base(file.Name))
	}
	if len(data) > limit {
		return nil, fmt.Errorf("%s 超过 %d KB", path.Base(file.Name), limit>>10)
	}
	return data, nil
}

// exportModule 返回模块的清单与脚本原文，供客户端导出成可再次安装的模块包，
// 或与在线版本做逐行对比。先查已安装目录，再回退到随包内置的版本。
func (engine *nativeEngine) exportModule(source string) (map[string]any, error) {
	if source == "" || !filepath.IsLocal(source) || filepath.Base(source) != source || strings.HasPrefix(source, ".") {
		return nil, errors.New("模块标识无效")
	}
	directory := filepath.Join(engine.downloader.moduleRoot(), source)
	raw, err := os.ReadFile(filepath.Join(directory, moduleManifest))
	code, codeErr := os.ReadFile(filepath.Join(directory, moduleEntry))
	if err != nil || codeErr != nil {
		bundled, failures := readBundledModules()
		item, ok := bundled[source]
		if !ok {
			if len(failures) > 0 {
				return nil, failures[0]
			}
			return nil, errors.New("模块不存在")
		}
		raw, code = item.raw, item.code
	}
	var manifest ModuleManifest
	if err := json.Unmarshal(raw, &manifest); err != nil {
		return nil, fmt.Errorf("%s 无法解析：%w", moduleManifest, err)
	}
	return map[string]any{
		"id":       manifest.ID,
		"name":     manifest.Name,
		"version":  manifest.Version,
		"manifest": string(raw),
		"code":     string(code),
	}, nil
}

// exportModulePackage 把 prepareModule 暂存的原始安装包返回给客户端，
// 用于把在线模块直接下载到设备目录而不安装。
func (engine *nativeEngine) exportModulePackage(token string) (map[string]any, error) {
	if !modulePackageToken.MatchString(token) {
		return nil, errors.New("安装包已失效，请重新下载")
	}
	raw, err := os.ReadFile(filepath.Join(engine.cacheDirectory, modulePackageFolder, token+".zip"))
	if err != nil {
		return nil, errors.New("安装包已失效，请重新下载")
	}
	return map[string]any{
		"name": base64.StdEncoding.EncodeToString(raw),
		"size": len(raw),
	}, nil
}

// catvodConfigURL 透传爬虫站点的订阅配置地址，供已导入配置管理分组。
func catvodConfigURL(manifest ModuleManifest) string {
	if manifest.Catvod == nil {
		return ""
	}
	return manifest.Catvod.ConfigURL
}
