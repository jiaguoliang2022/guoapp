package core

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

const (
	managedModuleFormat    = 1
	managedModuleMetaBytes = 64 << 10
	managedModuleTimeout   = 15 * time.Second
	managedModuleClient    = "guoapp"
)

var (
	nativeModuleUpdateServer    = ""
	nativeModuleUpdatePublicKey = ""
	managedModulePathPattern    = regexp.MustCompile(`^[A-Za-z0-9._-]+$`)
)

type managedModuleManifest struct {
	Format int                             `json:"format"`
	APIs   map[string]managedModuleRelease `json:"apis"`
}

type managedModuleRelease struct {
	Version string `json:"version"`
	SHA256  string `json:"sha256"`
	Sig     string `json:"sig"`
	Path    string `json:"path"`
}

// managedModuleUpdateResult 一次检查的完整结论。310 前只有
// updated/version，手动检查把「已最新」与「检查失败」混成
// 一句，失败原因只进诊断日志用户看不到。Status 区分：
// updated 已更新 / latest 已最新 / failed 检查或安装失败 /
// rolled_back 新版探活失败已保留（回滚）上一版 / skipped
// 未检查（无内置模块/已移除等）。Version 为检查后实际在用
// 版本，LatestVersion 为通道版本，Message 为失败原因。
type managedModuleUpdateResult struct {
	Updated        bool               `json:"updated"`
	Status         string             `json:"status,omitempty"`
	ID             string             `json:"id,omitempty"`
	Version        string             `json:"version,omitempty"`
	CurrentVersion string             `json:"currentVersion,omitempty"`
	LatestVersion  string             `json:"latestVersion,omitempty"`
	Message        string             `json:"message,omitempty"`
	CheckedAt      string             `json:"checkedAt,omitempty"`
	Sources        []nativeSourceInfo `json:"sources,omitempty"`
}

const (
	managedModuleStatusUpdated    = "updated"
	managedModuleStatusLatest     = "latest"
	managedModuleStatusFailed     = "failed"
	managedModuleStatusRolledBack = "rolled_back"
	managedModuleStatusSkipped    = "skipped"

	// 上次检查结论落盘：设置页回显「当前版本 · 上次检查
	// 时间/结果」，重启不丢；自动检查同样刷新。
	managedModuleUpdateStateFile = "managed-module-update.json"
)

// managedModuleProbeTimeout 新版探活上限。红果 categories
// 本地分类立即可返，标签分类联网失败也只标 incomplete；
// 25 秒足够区分「模块坏了」与「网络慢」，不拖手动检查。
var managedModuleProbeTimeout = 25 * time.Second

// 未配置更新服务器时默认从本仓库 docs 拉取内置模块清单：
// raw 直连优先、Pages 次之，gh-proxy 镜像只作包传输加速。
// 无公钥时清单（含 sha256）只能来自直连官方源，包可经镜像
// 传输并以清单 sha256 校验——镜像篡改清单+包同源伪造
// 因此不成立；镜像本身永不作信任源。
var defaultModuleUpdateServers = []string{
	"https://raw.githubusercontent.com/jiaguoliang2022/guoapp/main/docs",
	"https://jiaguoliang2022.github.io/guoapp",
	"https://gh-proxy.org/https://raw.githubusercontent.com/jiaguoliang2022/guoapp/main/docs",
}

// moduleUpdateServerTrusted 精确匹配官方直连源：scheme/host/
// path 全等，无 userinfo/非标端口/query。子串包含判断会被
// evil.com/jiaguoliang2022.github.io/guoapp、
// jiaguoliang2022.github.io.evil.com 等绕过，禁止再用。
func moduleUpdateServerTrusted(server string) bool {
	parsed, err := url.Parse(strings.TrimSpace(server))
	if err != nil || parsed.Scheme != "https" || parsed.User != nil ||
		parsed.RawQuery != "" || parsed.Fragment != "" {
		return false
	}
	if port := parsed.Port(); port != "" && port != "443" {
		return false
	}
	path := strings.TrimSuffix(parsed.Path, "/")
	switch strings.ToLower(parsed.Hostname()) {
	case "raw.githubusercontent.com":
		return path == "/jiaguoliang2022/guoapp/main/docs"
	case "jiaguoliang2022.github.io":
		return path == "/guoapp"
	}
	return false
}

// moduleUpdateServersTrusted 是否含至少一个可信清单源。
func moduleUpdateServersTrusted(servers []string) bool {
	return len(trustedManifestServers(servers)) > 0
}

// trustedManifestServers 过滤出可信直连源，raw 优先于 Pages。
func trustedManifestServers(servers []string) []string {
	var raw, pages []string
	for _, server := range servers {
		if !moduleUpdateServerTrusted(server) {
			continue
		}
		if strings.Contains(server, "raw.githubusercontent.com") {
			raw = append(raw, server)
		} else {
			pages = append(pages, server)
		}
	}
	return append(raw, pages...)
}

func nativeModuleUpdateServers() []string {
	raw := strings.TrimSpace(nativeModuleUpdateServer)
	if raw == "" {
		raw = nativeUpdateServer
	}
	if strings.TrimSpace(raw) == "" {
		return append([]string{}, defaultModuleUpdateServers...)
	}
	servers := []string{}
	for _, server := range strings.Split(raw, ",") {
		if server = strings.TrimRight(strings.TrimSpace(server), "/"); server != "" {
			servers = append(servers, server)
		}
	}
	return servers
}

func managedModulePublicKey() (ed25519.PublicKey, error) {
	encoded := strings.TrimSpace(nativeModuleUpdatePublicKey)
	if encoded == "" {
		// 未配置签名时返回 nil：默认仓库源以 HTTPS + sha256 校验；
		// 自定义服务器无签名则在 updateBundledModules 里拒绝。
		return nil, nil
	}
	decoded, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		decoded, err = base64.RawStdEncoding.DecodeString(encoded)
	}
	if err != nil || len(decoded) != ed25519.PublicKeySize {
		return nil, errors.New("模块更新签名公钥无效")
	}
	return ed25519.PublicKey(decoded), nil
}

func parseManagedModuleRelease(raw []byte) (managedModuleRelease, int, bool, error) {
	var manifest managedModuleManifest
	if err := json.Unmarshal(trimJSONBOM(raw), &manifest); err != nil {
		return managedModuleRelease{}, 0, false, errors.New("云更新清单格式无效")
	}
	// format 缺省/字符串/更高版本都接受：条目仍逐项校验
	// sha256 与签名，format 写法不构成信任差异。
	var release managedModuleRelease
	selectedAPI := 0
	for key, candidate := range manifest.APIs {
		// API 封顶：只接受本壳子支持的槽位（api <= moduleAPIVersion），
		// 超限槽位是给新版壳子的，装进来模块调不到新接口会坏；
		// 有低槽位时回退选最高的受支持槽位，全超限则无更新保留旧版。
		if api, err := strconv.Atoi(strings.TrimSpace(key)); err == nil &&
			api >= moduleMinAPIVersion && api <= moduleAPIVersion && api > selectedAPI {
			release = candidate
			selectedAPI = api
		}
	}
	if selectedAPI == 0 {
		return managedModuleRelease{}, 0, false, nil
	}
	if strings.TrimSpace(release.Version) == "" ||
		!moduleIndexHash.MatchString(strings.ToLower(strings.TrimSpace(release.SHA256))) ||
		!managedModulePathPattern.MatchString(release.Path) ||
		strings.Contains(release.Path, "..") {
		return managedModuleRelease{}, 0, false, errors.New("云更新条目字段无效")
	}
	release.SHA256 = strings.ToLower(strings.TrimSpace(release.SHA256))
	return release, selectedAPI, true, nil
}

func verifyManagedModulePackage(raw []byte, release managedModuleRelease, publicKey ed25519.PublicKey) error {
	sum := sha256.Sum256(raw)
	if hex.EncodeToString(sum[:]) != release.SHA256 {
		return errors.New("云更新包校验和不符")
	}
	if publicKey == nil {
		return nil // 无签名配置：已通过 sha256 校验，来源为默认仓库源
	}
	signature, err := base64.StdEncoding.DecodeString(strings.TrimSpace(release.Sig))
	if err != nil {
		signature, err = base64.RawStdEncoding.DecodeString(strings.TrimSpace(release.Sig))
	}
	if err != nil || len(signature) != ed25519.SignatureSize {
		return errors.New("云更新包签名格式无效")
	}
	if !ed25519.Verify(publicKey, raw, signature) {
		return errors.New("云更新包签名校验失败")
	}
	return nil
}

func (engine *nativeEngine) fetchManagedModuleResource(ctx context.Context, address string, limit int) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, managedModuleTimeout)
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("X-App-Client", managedModuleClient)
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

// finishManagedModuleUpdate 给结论打检查时间并落盘（设置页
// 回显上次检查），所有出口统一走这里，失败不再静默。
func (engine *nativeEngine) finishManagedModuleUpdate(result managedModuleUpdateResult) managedModuleUpdateResult {
	result.CheckedAt = time.Now().Format(time.RFC3339)
	if result.Version == "" {
		result.Version = result.CurrentVersion
	}
	if engine.downloader != nil && engine.downloader.cfg.dataDir != "" {
		state := result
		state.Sources = nil
		if raw, err := json.Marshal(state); err == nil {
			_ = os.MkdirAll(engine.downloader.cfg.dataDir, 0o700)
			_ = writeFileAtomic(
				filepath.Join(engine.downloader.cfg.dataDir, managedModuleUpdateStateFile),
				raw, 0o600,
			)
		}
	}
	return result
}

// bundledModuleUpdateStatus 读上次检查结论 + 当前实际版本，
// 供设置页显示「当前版本 · 上次检查」，不触发网络检查。
func (engine *nativeEngine) bundledModuleUpdateStatus() managedModuleUpdateResult {
	var result managedModuleUpdateResult
	if engine.downloader != nil && engine.downloader.cfg.dataDir != "" {
		if raw, err := os.ReadFile(filepath.Join(
			engine.downloader.cfg.dataDir, managedModuleUpdateStateFile,
		)); err == nil {
			_ = json.Unmarshal(raw, &result)
		}
	}
	result.Sources = nil
	result.Updated = false
	if id, version := engine.currentBundledModuleVersion(); id != "" {
		if result.ID == "" {
			result.ID = id
		}
		if version != "" {
			result.CurrentVersion = version
			result.Version = version
		}
	}
	return result
}

// currentBundledModuleVersion 第一个内置模块（红果）的标识与
// 磁盘上实际版本，读不到版本时版本为空。
func (engine *nativeEngine) currentBundledModuleVersion() (string, string) {
	bundled, _ := readBundledModules()
	if len(bundled) == 0 || engine.downloader == nil {
		return "", ""
	}
	ids := make([]string, 0, len(bundled))
	for id := range bundled {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	installed, err := readModuleManifest(filepath.Join(engine.downloader.moduleRoot(), ids[0]))
	if err != nil {
		return ids[0], ""
	}
	return ids[0], installed.manifest.Version
}

func (engine *nativeEngine) updateBundledModules(ctx context.Context) (managedModuleUpdateResult, error) {
	id, currentVersion := engine.currentBundledModuleVersion()
	base := managedModuleUpdateResult{ID: id, CurrentVersion: currentVersion, Version: currentVersion}
	servers := nativeModuleUpdateServers()
	if len(servers) == 0 {
		base.Status = managedModuleStatusSkipped
		base.Message = "没有可用的模块更新服务器"
		return engine.finishManagedModuleUpdate(base), nil
	}
	publicKey, err := managedModulePublicKey()
	if err != nil {
		engine.recordManagedModuleUpdate("warn", "", err.Error())
		base.Status = managedModuleStatusFailed
		base.Message = err.Error()
		return engine.finishManagedModuleUpdate(base), nil
	}
	manifestServers := servers
	if publicKey == nil {
		manifestServers = trustedManifestServers(servers)
		if len(manifestServers) == 0 {
			message := "模块更新服务器非官方直连源且未配置签名公钥，拒绝无签名更新"
			engine.recordManagedModuleUpdate("warn", "", message)
			base.Status = managedModuleStatusFailed
			base.Message = message
			return engine.finishManagedModuleUpdate(base), nil
		}
	}
	bundled, _ := readBundledModules()
	if len(bundled) == 0 {
		base.Status = managedModuleStatusSkipped
		base.Message = "没有内置模块"
		return engine.finishManagedModuleUpdate(base), nil
	}
	d := engine.downloader
	removed := d.removedBundledModules()
	ids := make([]string, 0, len(bundled))
	for moduleID := range bundled {
		ids = append(ids, moduleID)
	}
	sort.Strings(ids)
	var outcomes []managedModuleUpdateResult
	for _, moduleID := range ids {
		installed, err := readModuleManifest(filepath.Join(d.moduleRoot(), moduleID))
		installedVersion := ""
		if err == nil {
			installedVersion = installed.manifest.Version
		}
		if removed[moduleID] {
			outcomes = append(outcomes, managedModuleUpdateResult{
				Status:         managedModuleStatusSkipped,
				ID:             moduleID,
				CurrentVersion: installedVersion,
				Version:        installedVersion,
				Message:        "内置模块已移除，未检查更新",
			})
			continue
		}
		if err != nil {
			message := fmt.Sprintf("读取当前模块版本失败：%v", err)
			engine.recordManagedModuleUpdate("error", moduleID, message)
			outcomes = append(outcomes, managedModuleUpdateResult{
				Status:  managedModuleStatusFailed,
				ID:      moduleID,
				Message: message,
			})
			continue
		}
		outcomes = append(outcomes, engine.updateManagedModule(
			ctx, servers, manifestServers, publicKey, moduleID, installedVersion,
		))
	}
	// 聚合：回滚/失败优先于已更新优先于已最新，手动检查
	// 一眼分清结论；任一真更新则带新站源列表给界面刷新。
	priority := map[string]int{
		managedModuleStatusSkipped:    0,
		managedModuleStatusLatest:     1,
		managedModuleStatusUpdated:    2,
		managedModuleStatusFailed:     3,
		managedModuleStatusRolledBack: 4,
	}
	primary := outcomes[0]
	anyUpdated := false
	var failures []string
	for _, outcome := range outcomes {
		if priority[outcome.Status] > priority[primary.Status] {
			primary = outcome
		}
		if outcome.Updated {
			anyUpdated = true
		}
		if (outcome.Status == managedModuleStatusFailed ||
			outcome.Status == managedModuleStatusRolledBack) && outcome.Message != "" {
			failures = append(failures, outcome.Message)
		}
	}
	primary.Updated = anyUpdated
	if len(failures) > 0 {
		primary.Message = strings.Join(failures, "；")
	}
	if anyUpdated {
		primary.Sources = engine.sourceList()
	}
	return engine.finishManagedModuleUpdate(primary), nil
}

func (engine *nativeEngine) updateManagedModule(
	ctx context.Context,
	servers []string,
	manifestServers []string,
	publicKey ed25519.PublicKey,
	id, installedVersion string,
) managedModuleUpdateResult {
	result := managedModuleUpdateResult{
		ID:             id,
		CurrentVersion: installedVersion,
		Version:        installedVersion,
	}
	fail := func(status, message string) managedModuleUpdateResult {
		level := "error"
		if status == managedModuleStatusFailed {
			level = "warn"
		}
		engine.recordManagedModuleUpdate(level, id, message)
		result.Status = status
		result.Message = message
		return result
	}
	release, selectedAPI, found, mirror, err := engine.fetchManagedModuleRelease(ctx, manifestServers, id)
	if err != nil {
		return fail(managedModuleStatusFailed, err.Error())
	}
	if !found {
		return fail(managedModuleStatusFailed,
			fmt.Sprintf("更新通道没有适用于当前版本的模块包，已保留当前版本 %s", installedVersion))
	}
	result.LatestVersion = release.Version
	if !newerModuleVersion(release.Version, installedVersion) {
		result.Status = managedModuleStatusLatest
		return result
	}
	raw, err := engine.fetchManagedModulePackage(ctx, servers, mirror, id, release, publicKey)
	if err != nil {
		return fail(managedModuleStatusFailed, err.Error())
	}
	manifest, code, err := modulePackageFiles(raw)
	if err != nil {
		return fail(managedModuleStatusFailed, err.Error())
	}
	module, err := parseModule(manifest, code)
	if err != nil {
		return fail(managedModuleStatusFailed, err.Error())
	}
	if module.manifest.ID != id {
		return fail(managedModuleStatusFailed, fmt.Sprintf("云更新包标识不符：%s", module.manifest.ID))
	}
	if module.manifest.API != selectedAPI {
		return fail(managedModuleStatusFailed,
			fmt.Sprintf("云更新包接口版本与槽位不一致：%d != %d", module.manifest.API, selectedAPI))
	}
	if module.manifest.API > moduleAPIVersion {
		// 清单选槽已封顶，这里再兜底：超限包拒绝安装保留旧版。
		return fail(managedModuleStatusFailed,
			fmt.Sprintf("云更新包接口版本超限：%d > %d，保留旧版", module.manifest.API, moduleAPIVersion))
	}
	if module.manifest.Version != release.Version {
		return fail(managedModuleStatusFailed,
			fmt.Sprintf("云更新包版本与清单不一致：%s != %s", module.manifest.Version, release.Version))
	}
	d := engine.downloader
	module.directory = filepath.Join(d.moduleRoot(), id)
	// 探活门禁（310）：此前只验解析（编译）不验能用，顶层
	// 抛错/导出缺失的新版照样装上顶掉能用的旧版。落盘前
	// 先用独立实例真跑 categories：红果本地分类立即可返，
	// 标签联网失败只标 incomplete 不算坏；探活不过不落盘，
	// 上一版原样保留。独立实例的熔断/代理不污染现行版。
	if err := engine.probeManagedModule(ctx, module); err != nil {
		return fail(managedModuleStatusRolledBack, fmt.Sprintf(
			"新版 %s 探活失败，已保留当前版本 %s：%v",
			module.manifest.Version, installedVersion, err,
		))
	}
	previousManifest, previousCode, previousVersion, decided := engine.installManagedModule(
		id, module, manifest, code, &result,
	)
	if decided != nil {
		return *decided
	}
	// 更新后探活：装上并热替换后再真跑一次（状态恢复等
	// 落盘后才暴露的问题），失败自动回滚上一版。探活不
	// 持 loadedModules 锁（联网标签分类可能慢），回滚时
	// 复核在用版本仍是本次新版才动手，不踩并发更新。
	if err := engine.probeInstalledModule(ctx, id); err != nil {
		if rollbackErr := engine.rollbackManagedModule(
			id, module.manifest.Version, previousManifest, previousCode,
		); rollbackErr != nil {
			result.CurrentVersion = module.manifest.Version
			result.Version = module.manifest.Version
			return fail(managedModuleStatusFailed, fmt.Sprintf(
				"新版 %s 更新后探活失败且回滚失败：%v（探活：%v）",
				module.manifest.Version, rollbackErr, err,
			))
		}
		result.CurrentVersion = previousVersion
		result.Version = previousVersion
		return fail(managedModuleStatusRolledBack, fmt.Sprintf(
			"新版 %s 更新后探活失败，已自动回滚到上一版 %s：%v",
			module.manifest.Version, previousVersion, err,
		))
	}
	engine.recordManagedModuleUpdate("info", id, fmt.Sprintf(
		"云更新成功：%s -> %s", previousVersion, module.manifest.Version,
	))
	result.Status = managedModuleStatusUpdated
	result.Updated = true
	result.CurrentVersion = module.manifest.Version
	result.Version = module.manifest.Version
	return result
}

// installManagedModule 持锁落盘+热替换。返回上一版字节供
// 更新后探活失败回滚；decided 非 nil 表示已有结论（跳过/
// 已最新/失败）直接返回。上一版先备份到 .<id>.previous
// 再覆盖，备份不了就取消更新——不拿能用的旧版冒险。
func (engine *nativeEngine) installManagedModule(
	id string,
	module *jsModule,
	manifest, code []byte,
	result *managedModuleUpdateResult,
) (previousManifest, previousCode []byte, previousVersion string, decided *managedModuleUpdateResult) {
	d := engine.downloader
	loadedModules.Lock()
	defer loadedModules.Unlock()
	decide := func(status, message string) *managedModuleUpdateResult {
		if message != "" {
			engine.recordManagedModuleUpdate("error", id, message)
		}
		outcome := *result
		outcome.Status = status
		outcome.Message = message
		return &outcome
	}
	if d.removedBundledModules()[id] {
		return nil, nil, "", decide(managedModuleStatusSkipped, "内置模块已移除，未安装更新")
	}
	current, err := readModuleManifest(filepath.Join(d.moduleRoot(), id))
	if err != nil {
		return nil, nil, "", decide(managedModuleStatusFailed,
			fmt.Sprintf("读取当前模块版本失败：%v", err))
	}
	previousVersion = current.manifest.Version
	result.CurrentVersion = previousVersion
	result.Version = previousVersion
	if !newerModuleVersion(module.manifest.Version, previousVersion) {
		// 并发检查已先装上同版/更新版：按已最新报，不重复装。
		return nil, nil, "", decide(managedModuleStatusLatest, "")
	}
	if err := moduleConflict(module.manifest); err != nil {
		return nil, nil, "", decide(managedModuleStatusFailed, err.Error())
	}
	previousManifest, err = readLimitedFile(
		filepath.Join(d.moduleRoot(), id, moduleManifest), moduleManifestBytes,
	)
	if err == nil {
		previousCode, err = readLimitedFile(
			filepath.Join(d.moduleRoot(), id, moduleEntry), moduleEntryBytes,
		)
	}
	if err != nil {
		return nil, nil, "", decide(managedModuleStatusFailed,
			fmt.Sprintf("无法备份当前版本 %s，已取消更新：%v", previousVersion, err))
	}
	if err := d.backupPreviousModuleLocked(id, previousManifest, previousCode); err != nil {
		return nil, nil, "", decide(managedModuleStatusFailed,
			fmt.Sprintf("无法保留上一版 %s，已取消更新：%v", previousVersion, err))
	}
	if err := d.writeModuleLocked(id, manifest, code); err != nil {
		return nil, nil, "", decide(managedModuleStatusFailed, err.Error())
	}
	d.replaceModuleLocked(module)
	return previousManifest, previousCode, previousVersion, nil
}

// backupPreviousModuleLocked 把上一版保留到 .<id>.previous
// （点目录不被模块扫描当站源加载），下次更新覆盖为再上一
// 版，始终只留一版。暂存+rename，崩溃不留半截备份。
func (d *Downloader) backupPreviousModuleLocked(id string, manifest, code []byte) error {
	root := d.moduleRoot()
	if err := os.MkdirAll(root, 0o700); err != nil {
		return err
	}
	temporary := filepath.Join(root, "."+id+".previous.installing")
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
	syncDirBestEffort(temporary)
	previous := filepath.Join(root, "."+id+".previous")
	if err := os.RemoveAll(previous); err != nil {
		return err
	}
	if err := os.Rename(temporary, previous); err != nil {
		return err
	}
	syncDirBestEffort(root)
	return nil
}

// rollbackManagedModule 更新后探活失败时把上一版写回并
// 热替换。在用版本已不是本次新版（并发更新/卸载）则不
// 动手，报明原因交上层按失败处理。
func (engine *nativeEngine) rollbackManagedModule(
	id, badVersion string,
	previousManifest, previousCode []byte,
) error {
	module, err := parseModule(previousManifest, previousCode)
	if err != nil {
		return err
	}
	d := engine.downloader
	loadedModules.Lock()
	defer loadedModules.Unlock()
	current, err := readModuleManifest(filepath.Join(d.moduleRoot(), id))
	if err != nil {
		return err
	}
	if current.manifest.Version != badVersion {
		return fmt.Errorf("当前已是 %s，不是待回滚的 %s", current.manifest.Version, badVersion)
	}
	if err := d.writeModuleLocked(id, previousManifest, previousCode); err != nil {
		return err
	}
	d.replaceModuleLocked(module)
	return nil
}

// probeManagedModule 落盘前探活：独立 provider 真跑一遍
// categories（顶层执行+导出+返回形状），跑完关掉实例。
func (engine *nativeEngine) probeManagedModule(ctx context.Context, module *jsModule) error {
	provider, ok := module.provider(engine.downloader).(*jsProvider)
	if !ok {
		return errors.New("模块无法实例化")
	}
	defer provider.shutdown()
	return probeModuleCategories(ctx, provider)
}

// probeInstalledModule 更新后探活：对热替换后的在用
// provider 再跑 categories。
func (engine *nativeEngine) probeInstalledModule(ctx context.Context, id string) error {
	provider, ok := engine.downloader.provider(id)
	if !ok {
		return errors.New("更新后模块未能加载")
	}
	return probeModuleCategories(ctx, provider)
}

func probeModuleCategories(ctx context.Context, provider Provider) error {
	probeCtx, cancel := context.WithTimeout(ctx, managedModuleProbeTimeout)
	defer cancel()
	categories, err := provider.Categories(probeCtx, false)
	if err != nil && !errors.Is(err, ErrCategoriesIncomplete) {
		return err
	}
	for _, category := range categories {
		if strings.TrimSpace(category.ID) != "" && strings.TrimSpace(category.Name) != "" {
			return nil
		}
	}
	return errors.New("探活未返回任何可用分类")
}

func (engine *nativeEngine) fetchManagedModuleRelease(
	ctx context.Context,
	servers []string,
	id string,
) (managedModuleRelease, int, bool, string, error) {
	count := len(servers)
	if count == 0 {
		return managedModuleRelease{}, 0, false, "", fmt.Errorf("检查 %s 云更新失败：无可用服务器", id)
	}
	type releaseResult struct {
		index       int
		release     managedModuleRelease
		selectedAPI int
		found       bool
		err         error
	}
	raceCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	results := make(chan releaseResult, count)
	launch := func(idx int) {
		address := fmt.Sprintf("%s/v1/modules/%s/latest.json", servers[idx], id)
		safeGo("module-cloud-race", func() {
			defer func() {
				if recovered := recover(); recovered != nil {
					results <- releaseResult{index: idx, err: fmt.Errorf("云更新检查异常：%v", recovered)}
					panic(recovered)
				}
			}()
			raw, err := engine.fetchManagedModuleResource(raceCtx, address, managedModuleMetaBytes)
			if err == nil {
				release, selectedAPI, found, parseErr := parseManagedModuleRelease(raw)
				if parseErr == nil {
					results <- releaseResult{index: idx, release: release, selectedAPI: selectedAPI, found: found}
					return
				}
				err = parseErr
			}
			results <- releaseResult{index: idx, err: err}
		})
	}
	failures := make([]string, count)
	launched, completed := 0, 0
	launch(0)
	launched = 1
	timer := time.NewTimer(250 * time.Millisecond)
	defer timer.Stop()
	for completed < count {
		if launched < count {
			select {
			case out := <-results:
				completed++
				if out.err == nil {
					return out.release, out.selectedAPI, out.found, servers[out.index], nil
				}
				failures[out.index] = out.err.Error()
				if completed == launched {
					launch(launched)
					launched++
					if !timer.Stop() {
						select {
						case <-timer.C:
						default:
						}
					}
					timer.Reset(250 * time.Millisecond)
				}
			case <-timer.C:
				launch(launched)
				launched++
				if launched < count {
					timer.Reset(250 * time.Millisecond)
				}
			case <-ctx.Done():
				return managedModuleRelease{}, 0, false, "", ctx.Err()
			}
		} else {
			select {
			case out := <-results:
				completed++
				if out.err == nil {
					return out.release, out.selectedAPI, out.found, servers[out.index], nil
				}
				failures[out.index] = out.err.Error()
			case <-ctx.Done():
				return managedModuleRelease{}, 0, false, "", ctx.Err()
			}
		}
	}
	nonEmpty := failures[:0]
	for _, f := range failures {
		if f != "" {
			nonEmpty = append(nonEmpty, f)
		}
	}
	return managedModuleRelease{}, 0, false, "", fmt.Errorf("检查 %s 云更新失败：%s", id, strings.Join(nonEmpty, "；"))
}

func (engine *nativeEngine) fetchManagedModulePackage(
	ctx context.Context,
	servers []string,
	mirror string,
	id string,
	release managedModuleRelease,
	publicKey ed25519.PublicKey,
) ([]byte, error) {
	// 清单来源优先（同源），其余（含镜像）只作传输兜底，
	// 每份都以清单 sha256/签名校验后才接受。
	ordered := []string{}
	if mirror != "" {
		ordered = append(ordered, mirror)
	}
	for _, server := range servers {
		if server != mirror {
			ordered = append(ordered, server)
		}
	}
	var failures []string
	for _, server := range ordered {
		address := fmt.Sprintf("%s/v1/modules/%s/%s", server, id, release.Path)
		raw, err := engine.fetchManagedModuleResource(ctx, address, modulePackageBytes)
		if err == nil {
			if err = verifyManagedModulePackage(raw, release, publicKey); err == nil {
				return raw, nil
			}
		}
		failures = append(failures, err.Error())
		if ctx.Err() != nil {
			break
		}
	}
	return nil, fmt.Errorf("下载 %s 云更新失败：%s", id, strings.Join(failures, "；"))
}

func (engine *nativeEngine) recordManagedModuleUpdate(level, id, message string) {
	if engine.downloader == nil {
		return
	}
	engine.downloader.recordDiagnostic(diagnosticEvent{
		Time:    time.Now(),
		Level:   level,
		Event:   "module_cloud_update",
		Source:  id,
		Message: message,
	})
}
