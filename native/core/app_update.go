package core

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"time"
)

// 构建时由 -ldflags -X 注入（CI 的 vars.UPDATE_SERVER_URL /
// vars.PROJECT_URL，见 scripts/app_build.py）。vars 未配置时注入
// 为空，历史上 checkUpdate 直接报「没有配置更新服务器」、新版
// 校验报「没有配置项目地址」，整条在线更新链路断裂；而发版
// 流水线本就把清单生成到仓库 docs/ 并经 GitHub Pages 发布
// （scripts/build_pages.py），所以未配置时兜底到官方清单与
// 官方仓库，与 module_cloud_update.go 的默认模块源同一口径。
var nativeUpdateServer = ""

var nativeProjectURL = ""

const defaultNativeProjectURL = "https://github.com/jiaguoliang2022/guoapp"

// 未配置更新服务器时的清单兜底：Pages 优先，仓库 docs 原始
// 文件次之。只作 checkUpdate 的清单来源——
// 静态托管没有 /v1/ping，POST 过去必然失败（见 nativeUsageServers）。
// 镜像不作清单信任源，理由同 defaultModuleUpdateServers。
var defaultNativeUpdateManifestServers = []string{
	"https://jiaguoliang2022.github.io/guoapp",
	"https://raw.githubusercontent.com/jiaguoliang2022/guoapp/main/docs",
}

// 单个清单源的请求上限：兜底多源串行尝试时不让某个挂死的
// 源把手动检查更新拖到客户端 45 秒超时才轮到下一个。
var nativeUpdateFetchTimeout = 15 * time.Second

var releaseMirrorPrefixes = []string{
	"https://gh-proxy.org/",
	"https://gh-proxy.com/",
	"https://edgeone.gh-proxy.org/",
	"https://ghfast.top/",
}

const releaseMirrorProbeTimeout = 6 * time.Second

var nativeAppVersionPattern = regexp.MustCompile(`^\d+\.\d+\.\d+\+(\d+)$`)
var nativeInstallIDPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)

type nativeUpdateAsset struct {
	Size   int64  `json:"size,omitempty"`
	SHA256 string `json:"sha256,omitempty"`
}

type nativeUpdate struct {
	Available   bool                         `json:"available"`
	Version     string                       `json:"version,omitempty"`
	URL         string                       `json:"url,omitempty"`
	DownloadURL string                       `json:"downloadUrl,omitempty"`
	Size        int64                        `json:"size,omitempty"`
	SHA256      string                       `json:"sha256,omitempty"`
	Assets      map[string]nativeUpdateAsset `json:"assets,omitempty"`
	// 更新说明与发布时间：新清单才有，旧清单缺失时为空，
	// 弹窗不展示对应行；旧客户端忽略这两个未知字段。
	Notes       []string `json:"notes,omitempty"`
	PublishedAt string   `json:"publishedAt,omitempty"`
}

// nativeConfiguredUpdateServers 只解析构建注入的更新服务器，
// 未配置时为空。
func nativeConfiguredUpdateServers() []string {
	servers := []string{}
	for _, server := range strings.Split(nativeUpdateServer, ",") {
		if server = strings.TrimRight(strings.TrimSpace(server), "/"); server != "" {
			servers = append(servers, server)
		}
	}
	return servers
}

// nativeUpdateManifestServers 是 checkUpdate 的清单来源：配置了
// 就只用配置的（不混入官方兜底，避免掩盖配置错误或串到别家
// 清单），未配置才兜底官方 Pages / 仓库 docs。
func nativeUpdateManifestServers() []string {
	if servers := nativeConfiguredUpdateServers(); len(servers) > 0 {
		return servers
	}
	return append([]string{}, defaultNativeUpdateManifestServers...)
}

// nativeEffectiveProjectURL 未配置 PROJECT_URL 时兜底官方仓库，
// 保证发布页归属校验与下载链接生成不断裂。
func nativeEffectiveProjectURL() string {
	if project := strings.TrimRight(strings.TrimSpace(nativeProjectURL), "/"); project != "" {
		return project
	}
	return defaultNativeProjectURL
}

func nativeReleasePrefix() string {
	return nativeEffectiveProjectURL() + "/releases/"
}

var nativeAppSlug = "guoapp"

func nativeAppBuildSlug() string { return nativeAppSlug }

func nativeAppBuildNumber(version string) (int, bool) {
	match := nativeAppVersionPattern.FindStringSubmatch(version)
	if match == nil {
		return 0, false
	}
	number, err := strconv.Atoi(match[1])
	return number, err == nil
}

func (engine *nativeEngine) installID() (string, error) {
	engine.installIDMu.Lock()
	defer engine.installIDMu.Unlock()
	path := filepath.Join(engine.directory, "install-id")
	if data, err := os.ReadFile(path); err == nil && nativeInstallIDPattern.Match(data) {
		return string(data), nil
	}
	buffer := make([]byte, 16)
	if _, err := rand.Read(buffer); err != nil {
		return "", err
	}
	id := hex.EncodeToString(buffer)
	if err := writeNativeCacheFile(path, []byte(id)); err != nil {
		return "", err
	}
	return id, nil
}

func (engine *nativeEngine) checkUpdate(ctx context.Context, version string) (nativeUpdate, error) {
	current, valid := nativeAppBuildNumber(version)
	if !valid {
		return nativeUpdate{}, errors.New("应用版本号无效")
	}
	servers := nativeUpdateManifestServers()
	if len(servers) == 0 {
		return nativeUpdate{}, errors.New("这个安装包没有配置更新服务器，无法检查更新")
	}
	var latest nativeUpdate
	var err error
	for _, server := range servers {
		if latest, err = engine.fetchLatest(ctx, server); err == nil || ctx.Err() != nil {
			break
		}
	}
	if err != nil {
		return nativeUpdate{}, fmt.Errorf("更新服务器请求失败：%w", err)
	}
	number, valid := nativeAppBuildNumber(latest.Version)
	if !valid {
		return nativeUpdate{}, errors.New("更新服务器没有返回有效的版本号")
	}
	if number <= current {
		return nativeUpdate{}, nil
	}
	if !strings.HasPrefix(latest.URL, nativeReleasePrefix()) {
		return nativeUpdate{}, errors.New("更新服务器返回的发布页不属于本项目，已忽略")
	}
	downloadURL := nativeReleaseDownloadURL(
		latest.Version,
		latest.URL,
		runtime.GOOS,
		runtime.GOARCH,
		isPortableWindows(),
	)
	// 完整性校验信息按本机资产名从清单 assets 表里取；旧清单没有
	// assets 时退回顶层 size/sha256（手机 arm64 包），再没有就留空，
	// 客户端跳过校验，保持向后兼容。
	size, sha256 := int64(0), ""
	if len(latest.Assets) == 0 {
		size, sha256 = latest.Size, latest.SHA256
	}
	if asset := nativeReleaseAssetName(
		latest.Version, runtime.GOOS, runtime.GOARCH, isPortableWindows(),
	); asset != "" {
		if entry, ok := latest.Assets[asset]; ok {
			size, sha256 = entry.Size, entry.SHA256
		}
	}
	return nativeUpdate{
		Available:   true,
		Version:     latest.Version,
		URL:         latest.URL,
		DownloadURL: downloadURL,
		Size:        size,
		SHA256:      sha256,
		Notes:       nativeUpdateNotes(latest.Notes),
		PublishedAt: nativeUpdatePublishedAt(latest.PublishedAt),
	}, nil
}

// nativeUpdateNotes 清洗清单里的更新说明：去空、限条数与单条长度，
// 清单异常时不把整段文本塞进弹窗。
func nativeUpdateNotes(notes []string) []string {
	cleaned := make([]string, 0, len(notes))
	for _, note := range notes {
		note = strings.TrimSpace(note)
		if note == "" {
			continue
		}
		if runes := []rune(note); len(runes) > 200 {
			note = string(runes[:200])
		}
		cleaned = append(cleaned, note)
		if len(cleaned) >= 20 {
			break
		}
	}
	if len(cleaned) == 0 {
		return nil
	}
	return cleaned
}

// nativeUpdatePublishedAt 只放行可解析的 RFC3339 发布时间，
// 解析不了就当旧清单没有这个字段，弹窗不显示假时间。
func nativeUpdatePublishedAt(value string) string {
	value = strings.TrimSpace(value)
	if _, err := time.Parse(time.RFC3339, value); err != nil {
		return ""
	}
	return value
}

func isPortableWindows() bool {
	if runtime.GOOS != "windows" {
		return false
	}
	executable, err := os.Executable()
	if err != nil {
		return false
	}
	return isPortableWindowsDir(filepath.Dir(executable))
}

// isPortableWindowsDir：有 Inno 卸载程序 unins000.exe 必是安装版
// （哪怕旁边有 userdata 也不下 zip 覆盖）；无卸载程序且有
// userdata 目录才是便携版。306 前只看 userdata，安装目录旁有
// userdata 会误判便携、便携删了 userdata 会误判安装装错目录。
func isPortableWindowsDir(dir string) bool {
	if _, err := os.Stat(filepath.Join(dir, "unins000.exe")); err == nil {
		return false
	}
	info, err := os.Stat(filepath.Join(dir, "userdata"))
	return err == nil && info.IsDir()
}

func nativeReleaseAssetName(version, goos, goarch string, portable bool) string {
	slug := nativeAppBuildSlug()
	switch goos {
	case "android":
		switch goarch {
		case "arm64":
			return fmt.Sprintf("%s-%s-arm64-v8a.apk", slug, version)
		case "arm":
			return fmt.Sprintf("%s-%s-armeabi-v7a.apk", slug, version)
		case "amd64":
			return fmt.Sprintf("%s-%s-x86_64.apk", slug, version)
		}
	case "windows":
		if goarch == "amd64" {
			if portable {
				return fmt.Sprintf("%s-%s-windows-x64.zip", slug, version)
			}
			return fmt.Sprintf("%s-%s-windows-x64-setup.exe", slug, version)
		}
	case "darwin":
		return fmt.Sprintf("%s-%s-macos-universal.dmg", slug, version)
	case "ios":
		return fmt.Sprintf("%s-%s-ios-unsigned.ipa", slug, version)
	case "linux":
		if goarch == "amd64" {
			return fmt.Sprintf("%s-%s-linux-x86_64.AppImage", slug, version)
		}
	}
	return ""
}

func nativeReleaseTag(version, releaseURL string) string {
	prefix := nativeReleasePrefix() + "tag/"
	if strings.HasPrefix(releaseURL, prefix) {
		tag := strings.Trim(strings.TrimPrefix(releaseURL, prefix), "/")
		if tag != "" && !strings.Contains(tag, "/") {
			return tag
		}
	}
	return "app-v" + strings.ReplaceAll(version, "+", "-")
}

func nativeReleaseDownloadURL(version, releaseURL, goos, goarch string, portable bool) string {
	prefix := nativeReleasePrefix()
	asset := nativeReleaseAssetName(version, goos, goarch, portable)
	if asset == "" {
		return ""
	}
	tag := nativeReleaseTag(version, releaseURL)
	escapedAsset := strings.ReplaceAll(url.PathEscape(asset), "+", "%2B")
	return fmt.Sprintf("%sdownload/%s/%s", prefix, url.PathEscape(tag), escapedAsset)
}

func (engine *nativeEngine) resolveUpdateDownload(ctx context.Context, directURL string) (string, error) {
	prefix := nativeReleasePrefix()
	if !strings.HasPrefix(directURL, prefix+"download/") {
		return "", errors.New("下载链接不属于本项目，已忽略")
	}
	if len(releaseMirrorPrefixes) == 0 {
		return "", errors.New("未配置可用镜像源")
	}
	probeCtx, cancel := context.WithTimeout(ctx, releaseMirrorProbeTimeout)
	defer cancel()

	type probeResult struct {
		url string
		err error
	}
	results := make(chan probeResult, len(releaseMirrorPrefixes))
	for _, mirror := range releaseMirrorPrefixes {
		candidate := strings.TrimRight(mirror, "/") + "/" + directURL
		safeGo("update-mirror-probe", func() {
			// 接收方等齐全部结果且无 ctx 逃逸：panic 被 safeGo
			// 吞掉前先补发错误结果，否则检查更新永久挂死。
			defer func() {
				if recovered := recover(); recovered != nil {
					results <- probeResult{url: candidate, err: fmt.Errorf("镜像探测异常：%v", recovered)}
					panic(recovered)
				}
			}()
			err := engine.probeReleaseMirror(probeCtx, candidate)
			results <- probeResult{url: candidate, err: err}
		})
	}

	var lastErr error
	for range releaseMirrorPrefixes {
		result := <-results
		if result.err == nil {
			cancel()
			return result.url, nil
		}
		lastErr = result.err
	}
	if lastErr != nil {
		return "", fmt.Errorf("镜像测速失败：%w", lastErr)
	}
	return "", errors.New("所有镜像源均不可用")
}

func (engine *nativeEngine) probeReleaseMirror(ctx context.Context, target string) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
	if err != nil {
		return err
	}
	request.Header.Set("Range", "bytes=0-0")
	response, err := engine.downloader.client.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusPartialContent && response.StatusCode != http.StatusOK {
		return fmt.Errorf("HTTP %d", response.StatusCode)
	}
	contentType := strings.ToLower(strings.TrimSpace(response.Header.Get("Content-Type")))
	if strings.HasPrefix(contentType, "text/html") {
		return errors.New("返回了网页而非安装包")
	}
	return nil
}

func (engine *nativeEngine) fetchLatest(ctx context.Context, server string) (nativeUpdate, error) {
	ctx, cancel := context.WithTimeout(ctx, nativeUpdateFetchTimeout)
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, server+"/v1/latest", nil)
	if err != nil {
		return nativeUpdate{}, err
	}
	response, err := engine.downloader.client.Do(request)
	if err != nil {
		return nativeUpdate{}, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nativeUpdate{}, fmt.Errorf("检查更新失败：HTTP %d", response.StatusCode)
	}
	var latest nativeUpdate
	// 清单带 assets 校验表后约 2~4KB，旧的 4096 上限会截断；放大到 64KB。
	return latest, json.NewDecoder(io.LimitReader(response.Body, 65536)).Decode(&latest)
}
