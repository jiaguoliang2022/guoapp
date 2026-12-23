package core

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"testing/fstest"
)

func TestManagedModuleCloudUpdateFailoverVerifyAndPreserveState(t *testing.T) {
	example := filepath.Join("..", "module_example", "jsexample")
	baseManifest, err := os.ReadFile(filepath.Join(example, moduleManifest))
	if err != nil {
		t.Fatal(err)
	}
	statefulManifest := strings.Replace(
		string(baseManifest),
		`"capabilities": ["search"]`,
		`"capabilities": ["search", "catalogState"]`,
		1,
	)
	if statefulManifest == string(baseManifest) {
		t.Fatal("example manifest capabilities format changed")
	}
	withVersion := func(version string) []byte {
		return []byte(strings.Replace(statefulManifest, `"version": "1.0.0"`, `"version": "`+version+`"`, 1))
	}
	code := []byte(`
var savedState = null;
function catalogState() { return savedState; }
function restoreCatalogState(raw) { savedState = raw; }
function categories() { return [{ id: "all", name: "全部" }]; }
function catalogPage() { return { items: [], hasMore: false }; }
function detail() { return { drama: { id: "jsexample:1", title: "x" }, chapters: [] }; }
function resolveMedia() { return { url: "https://example.invalid/a.m3u8" }; }
module.exports = { catalogState, restoreCatalogState, categories, catalogPage, detail, resolveMedia };
`)

	publicKey, privateKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signedZip := func(version string) ([]byte, managedModuleRelease) {
		pkg, err := zipModuleFiles(withVersion(version), code)
		if err != nil {
			t.Fatal(err)
		}
		sum := sha256.Sum256(pkg)
		sig := ed25519.Sign(privateKey, pkg)
		return pkg, managedModuleRelease{
			Version: version,
			SHA256:  hex.EncodeToString(sum[:]),
			Sig:     base64.StdEncoding.EncodeToString(sig),
			Path:    "jsexample-" + version + ".zip",
		}
	}
	pkg120, rel120 := signedZip("1.2.0")
	latestBody, err := json.Marshal(managedModuleManifest{
		Format: managedModuleFormat,
		APIs:   map[string]managedModuleRelease{"1": rel120},
	})
	if err != nil {
		t.Fatal(err)
	}

	var primaryHits atomic.Int32
	var fallbackHits atomic.Int32
	primary := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		primaryHits.Add(1)
		http.Error(writer, "unavailable", http.StatusBadGateway)
	}))
	t.Cleanup(primary.Close)
	fallback := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		fallbackHits.Add(1)
		if request.Header.Get("X-App-Client") != managedModuleClient {
			http.Error(writer, "missing client header", http.StatusForbidden)
			return
		}
		switch request.URL.Path {
		case "/v1/modules/jsexample/latest.json":
			_, _ = writer.Write(latestBody)
		case "/v1/modules/jsexample/" + rel120.Path:
			_, _ = writer.Write(pkg120)
		default:
			http.NotFound(writer, request)
		}
	}))
	t.Cleanup(fallback.Close)

	previousBundled := bundledModules
	bundledModules = fstest.MapFS{
		"jsexample/" + moduleManifest: {Data: withVersion("1.1.0")},
		"jsexample/" + moduleEntry:    {Data: code},
	}
	t.Cleanup(func() { bundledModules = previousBundled })

	previousServer, previousKey := nativeModuleUpdateServer, nativeModuleUpdatePublicKey
	nativeModuleUpdateServer = primary.URL + "," + fallback.URL
	nativeModuleUpdatePublicKey = base64.StdEncoding.EncodeToString(publicKey)
	t.Cleanup(func() {
		nativeModuleUpdateServer = previousServer
		nativeModuleUpdatePublicKey = previousKey
	})

	dataDir := t.TempDir()
	engine := &nativeEngine{
		downloader:     &Downloader{cfg: Config{dataDir: dataDir}, client: fallback.Client(), diagnostics: newDiagnosticLog(dataDir)},
		cacheDirectory: t.TempDir(),
	}
	d := engine.downloader
	t.Cleanup(func() {
		_, _ = engine.uninstallModule("jsexample")
	})

	d.loadModules()
	first, ok := d.provider("jsexample")
	if !ok {
		t.Fatal("bundled module did not load")
	}
	stateful, ok := providerAs[CatalogStateful](first)
	if !ok {
		t.Fatal("stateful capability missing")
	}
	stateful.RestoreCatalogState(json.RawMessage(`{"deviceId":"998877"}`))

	result, err := engine.updateBundledModules(context.Background())
	if err != nil || !result.Updated || result.ID != "jsexample" || result.Version != "1.2.0" {
		t.Fatalf("update = %+v, %v", result, err)
	}
	if primaryHits.Load() == 0 || fallbackHits.Load() < 2 {
		t.Fatalf("primary hits = %d, fallback hits = %d", primaryHits.Load(), fallbackHits.Load())
	}
	installed, err := readModule(filepath.Join(d.moduleRoot(), "jsexample"))
	if err != nil || installed.manifest.Version != "1.2.0" {
		t.Fatalf("installed version = %v, %v", installed, err)
	}
	second, ok := d.provider("jsexample")
	if !ok || second == first {
		t.Fatal("provider was not replaced")
	}
	nextStateful, ok := providerAs[CatalogStateful](second)
	if !ok || string(nextStateful.CatalogState()) != `{"deviceId":"998877"}` {
		t.Fatalf("preserved state = %s", nextStateful.CatalogState())
	}

	repeat, err := engine.updateBundledModules(context.Background())
	if err != nil || repeat.Updated {
		t.Fatalf("same version triggered update: %+v, %v", repeat, err)
	}

	_, otherPrivate, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	pkg130, err := zipModuleFiles(withVersion("1.3.0"), code)
	if err != nil {
		t.Fatal(err)
	}
	sum130 := sha256.Sum256(pkg130)
	badRel := managedModuleRelease{
		Version: "1.3.0",
		SHA256:  hex.EncodeToString(sum130[:]),
		Sig:     base64.StdEncoding.EncodeToString(ed25519.Sign(otherPrivate, pkg130)),
		Path:    "jsexample-1.3.0.zip",
	}
	badLatest, _ := json.Marshal(managedModuleManifest{
		Format: managedModuleFormat,
		APIs:   map[string]managedModuleRelease{"1": badRel},
	})
	tamperedServer := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		switch request.URL.Path {
		case "/v1/modules/jsexample/latest.json":
			_, _ = writer.Write(badLatest)
		case "/v1/modules/jsexample/" + badRel.Path:
			_, _ = writer.Write(pkg130)
		default:
			http.NotFound(writer, request)
		}
	}))
	t.Cleanup(tamperedServer.Close)
	nativeModuleUpdateServer = tamperedServer.URL

	rejected, err := engine.updateBundledModules(context.Background())
	if err != nil || rejected.Updated {
		t.Fatalf("tampered signature was accepted: %+v, %v", rejected, err)
	}
	installed, err = readModule(filepath.Join(d.moduleRoot(), "jsexample"))
	if err != nil || installed.manifest.Version != "1.2.0" {
		t.Fatalf("installed version changed after bad signature: %v", installed)
	}

	// 内置站源卸载后回落到随包版本，而不是彻底消失；云更新随后可以把它升到最新版。
	if _, err := engine.uninstallModule("jsexample"); err != nil {
		t.Fatal(err)
	}
	restored, err := readModule(filepath.Join(d.moduleRoot(), "jsexample"))
	if err != nil || restored.manifest.Version != "1.1.0" {
		t.Fatalf("uninstall did not restore bundled version: %v", err)
	}
	nativeModuleUpdateServer = fallback.URL
	refreshed, err := engine.updateBundledModules(context.Background())
	if err != nil || !refreshed.Updated {
		t.Fatalf("bundled module was not updated after uninstall: %+v, %v", refreshed, err)
	}
	latest, err := readModule(filepath.Join(d.moduleRoot(), "jsexample"))
	if err != nil || latest.manifest.Version != "1.2.0" {
		t.Fatalf("bundled module did not reach latest version: %v", err)
	}
}

func TestUnsignedOfficialModuleUpdate(t *testing.T) {
	pkg := []byte("hongguo-module-package")
	sum := sha256.Sum256(pkg)
	release := managedModuleRelease{
		Version: "1.0.13",
		SHA256:  hex.EncodeToString(sum[:]),
		Path:    "hongguo-1.0.13.zip",
	}
	raw, err := json.Marshal(managedModuleManifest{
		Format: managedModuleFormat,
		APIs:   map[string]managedModuleRelease{"1": release},
	})
	if err != nil {
		t.Fatal(err)
	}
	parsed, _, found, err := parseManagedModuleRelease(raw)
	if err != nil || !found || parsed.Sig != "" {
		t.Fatalf("unsigned release rejected: %+v found=%v err=%v", parsed, found, err)
	}
	if err := verifyManagedModulePackage(pkg, parsed, nil); err != nil {
		t.Fatalf("sha256-only verify failed: %v", err)
	}
	if err := verifyManagedModulePackage([]byte("tampered"), parsed, nil); err == nil {
		t.Fatal("tampered package accepted without signature")
	}
	if !moduleUpdateServersTrusted(defaultModuleUpdateServers) {
		t.Fatal("default servers must be trusted for unsigned updates")
	}
	if moduleUpdateServersTrusted([]string{"https://example.com"}) {
		t.Fatal("third-party server must not be trusted unsigned")
	}
	previousServer, previousUpdate := nativeModuleUpdateServer, nativeUpdateServer
	nativeModuleUpdateServer, nativeUpdateServer = "", ""
	defer func() { nativeModuleUpdateServer, nativeUpdateServer = previousServer, previousUpdate }()
	if servers := nativeModuleUpdateServers(); len(servers) == 0 {
		t.Fatal("default module update servers empty")
	}
}

func TestManagedModuleReleaseAPICappedAtShellVersion(t *testing.T) {
	sum := sha256.Sum256([]byte("pkg"))
	release := func(version string) managedModuleRelease {
		return managedModuleRelease{
			Version: version,
			SHA256:  hex.EncodeToString(sum[:]),
			Path:    "hongguo-" + version + ".zip",
		}
	}
	supported := strconv.Itoa(moduleAPIVersion)
	future := strconv.Itoa(moduleAPIVersion + 1)

	// 清单同时有受支持槽位与未来槽位：只选受支持的最高槽位，
	// 超限包是给新版壳子的，装进来会坏。
	raw, err := json.Marshal(managedModuleManifest{
		Format: managedModuleFormat,
		APIs: map[string]managedModuleRelease{
			supported: release("1.0.14"),
			future:    release("2.0.0"),
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	parsed, api, found, err := parseManagedModuleRelease(raw)
	if err != nil || !found || api != moduleAPIVersion || parsed.Version != "1.0.14" {
		t.Fatalf("future API slot selected: %+v api=%d found=%v err=%v", parsed, api, found, err)
	}

	// 只有超限槽位：无可用更新，保留旧版。
	raw, err = json.Marshal(managedModuleManifest{
		Format: managedModuleFormat,
		APIs:   map[string]managedModuleRelease{future: release("2.0.0")},
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, found, err := parseManagedModuleRelease(raw); err != nil || found {
		t.Fatalf("future-only manifest accepted: found=%v err=%v", found, err)
	}
}

func TestModuleUpdateServerTrustedExact(t *testing.T) {
	trusted := []string{
		"https://raw.githubusercontent.com/jiaguoliang2022/guoapp/main/docs",
		"https://jiaguoliang2022.github.io/guoapp",
		"https://jiaguoliang2022.github.io/guoapp/",
	}
	for _, server := range trusted {
		if !moduleUpdateServerTrusted(server) {
			t.Fatalf("official server rejected: %s", server)
		}
	}
	bypasses := []string{
		"https://evil.com/jiaguoliang2022.github.io/guoapp",
		"https://jiaguoliang2022.github.io.evil.com/guoapp",
		"https://raw.githubusercontent.com.evil.com/jiaguoliang2022/guoapp/main/docs",
		"https://gh-proxy.org/https://raw.githubusercontent.com/jiaguoliang2022/guoapp/main/docs",
		"http://raw.githubusercontent.com/jiaguoliang2022/guoapp/main/docs",
		"https://user@raw.githubusercontent.com/jiaguoliang2022/guoapp/main/docs",
		"https://raw.githubusercontent.com:8443/jiaguoliang2022/guoapp/main/docs",
		"https://raw.githubusercontent.com/jiaguoliang2022/other/main/docs",
		"https://jiaguoliang2022.github.io/guoapp?x=1",
	}
	for _, server := range bypasses {
		if moduleUpdateServerTrusted(server) {
			t.Fatalf("bypass server trusted: %s", server)
		}
	}
	manifest := trustedManifestServers(defaultModuleUpdateServers)
	if len(manifest) != 2 || !strings.Contains(manifest[0], "raw.githubusercontent.com") {
		t.Fatalf("manifest servers not raw-first direct only: %v", manifest)
	}
}

// 310 红果热更新加固：手动检查结论区分已最新/失败原因、
// 新版探活（落盘前+更新后）失败自动保留/回滚上一版、
// 上一版备份保留、上次检查落盘可回显。
func TestManagedModuleUpdateStatusProbeAndRollback(t *testing.T) {
	example := filepath.Join("..", "module_example", "jsexample")
	baseManifest, err := os.ReadFile(filepath.Join(example, moduleManifest))
	if err != nil {
		t.Fatal(err)
	}
	statefulManifest := strings.Replace(
		string(baseManifest),
		`"capabilities": ["search"]`,
		`"capabilities": ["search", "catalogState"]`,
		1,
	)
	withVersion := func(version string) []byte {
		return []byte(strings.Replace(statefulManifest, `"version": "1.0.0"`, `"version": "`+version+`"`, 1))
	}
	goodCode := []byte(`
var savedState = null;
function catalogState() { return savedState || { poison: 1 }; }
function restoreCatalogState(raw) { savedState = raw; }
function categories() { return [{ id: "all", name: "全部" }]; }
function catalogPage() { return { items: [], hasMore: false }; }
function detail() { return { drama: { id: "jsexample:1", title: "x" }, chapters: [] }; }
function resolveMedia() { return { url: "https://example.invalid/a.m3u8" }; }
module.exports = { catalogState, restoreCatalogState, categories, catalogPage, detail, resolveMedia };
`)
	// 能编译但顶层抛错：旧逻辑只验解析会装上，探活必须拦下。
	brokenCode := []byte(`throw new Error("顶层爆炸");` + string(goodCode))
	// 落盘前探活无恢复状态能过，热替换恢复旧状态后 categories
	// 抛错：验证更新后探活失败自动回滚。
	poisonCode := []byte(strings.Replace(string(goodCode),
		`function categories() { return [{ id: "all", name: "全部" }]; }`,
		`function categories() { if (savedState && savedState.poison) { throw new Error("恢复状态后不可用"); } return [{ id: "all", name: "全部" }]; }`,
		1,
	))
	if string(poisonCode) == string(goodCode) {
		t.Fatal("poison code replacement did not apply")
	}

	publicKey, privateKey, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	type channel struct {
		latest []byte
		pkg    []byte
		path   string
		fail   bool
	}
	var current atomic.Value
	publish := func(version string, code []byte) {
		pkg, err := zipModuleFiles(withVersion(version), code)
		if err != nil {
			t.Fatal(err)
		}
		sum := sha256.Sum256(pkg)
		release := managedModuleRelease{
			Version: version,
			SHA256:  hex.EncodeToString(sum[:]),
			Sig:     base64.StdEncoding.EncodeToString(ed25519.Sign(privateKey, pkg)),
			Path:    "jsexample-" + version + ".zip",
		}
		latest, err := json.Marshal(managedModuleManifest{
			Format: managedModuleFormat,
			APIs:   map[string]managedModuleRelease{"1": release},
		})
		if err != nil {
			t.Fatal(err)
		}
		current.Store(channel{latest: latest, pkg: pkg, path: release.Path})
	}
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		state := current.Load().(channel)
		if state.fail {
			http.Error(writer, "unavailable", http.StatusBadGateway)
			return
		}
		switch request.URL.Path {
		case "/v1/modules/jsexample/latest.json":
			_, _ = writer.Write(state.latest)
		case "/v1/modules/jsexample/" + state.path:
			_, _ = writer.Write(state.pkg)
		default:
			http.NotFound(writer, request)
		}
	}))
	t.Cleanup(server.Close)

	previousBundled := bundledModules
	bundledModules = fstest.MapFS{
		"jsexample/" + moduleManifest: {Data: withVersion("1.1.0")},
		"jsexample/" + moduleEntry:    {Data: goodCode},
	}
	t.Cleanup(func() { bundledModules = previousBundled })
	previousServer, previousKey := nativeModuleUpdateServer, nativeModuleUpdatePublicKey
	nativeModuleUpdateServer = server.URL
	nativeModuleUpdatePublicKey = base64.StdEncoding.EncodeToString(publicKey)
	t.Cleanup(func() {
		nativeModuleUpdateServer = previousServer
		nativeModuleUpdatePublicKey = previousKey
	})

	dataDir := t.TempDir()
	engine := &nativeEngine{
		downloader:     &Downloader{cfg: Config{dataDir: dataDir}, client: server.Client(), diagnostics: newDiagnosticLog(dataDir)},
		cacheDirectory: t.TempDir(),
	}
	d := engine.downloader
	t.Cleanup(func() { _, _ = engine.uninstallModule("jsexample") })
	d.loadModules()
	if _, ok := d.provider("jsexample"); !ok {
		t.Fatal("bundled module did not load")
	}
	installedVersion := func() string {
		installed, err := readModuleManifest(filepath.Join(d.moduleRoot(), "jsexample"))
		if err != nil {
			t.Fatal(err)
		}
		return installed.manifest.Version
	}
	check := func() managedModuleUpdateResult {
		result, err := engine.updateBundledModules(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		if result.CheckedAt == "" {
			t.Fatalf("checkedAt missing: %+v", result)
		}
		return result
	}

	// 已最新：与失败明确区分，带当前/通道版本。
	publish("1.1.0", goodCode)
	if result := check(); result.Status != managedModuleStatusLatest || result.Updated ||
		result.CurrentVersion != "1.1.0" || result.LatestVersion != "1.1.0" {
		t.Fatalf("latest result = %+v", result)
	}
	if status := engine.bundledModuleUpdateStatus(); status.Status != managedModuleStatusLatest ||
		status.CurrentVersion != "1.1.0" || status.CheckedAt == "" {
		t.Fatalf("persisted status = %+v", status)
	}

	// 检查失败：报原因，保留当前版本，不再冒充已最新。
	current.Store(channel{fail: true})
	if result := check(); result.Status != managedModuleStatusFailed || result.Updated ||
		result.CurrentVersion != "1.1.0" || !strings.Contains(result.Message, "失败") {
		t.Fatalf("failed result = %+v", result)
	}
	if installedVersion() != "1.1.0" {
		t.Fatalf("installed changed after failed check: %s", installedVersion())
	}

	// 新版探活失败（落盘前）：不落盘，上一版原样保留。
	publish("1.2.0", brokenCode)
	if result := check(); result.Status != managedModuleStatusRolledBack || result.Updated ||
		result.CurrentVersion != "1.1.0" || result.LatestVersion != "1.2.0" ||
		!strings.Contains(result.Message, "探活失败") {
		t.Fatalf("probe result = %+v", result)
	}
	if installedVersion() != "1.1.0" {
		t.Fatalf("broken version was installed: %s", installedVersion())
	}

	// 更新后探活失败：自动回滚上一版，备份目录保留上一版。
	publish("1.3.0", poisonCode)
	if result := check(); result.Status != managedModuleStatusRolledBack || result.Updated ||
		result.CurrentVersion != "1.1.0" ||
		!strings.Contains(result.Message, "自动回滚到上一版 1.1.0") {
		t.Fatalf("post-probe rollback result = %+v", result)
	}
	if installedVersion() != "1.1.0" {
		t.Fatalf("rollback did not restore previous version: %s", installedVersion())
	}
	previous, err := readModuleManifest(filepath.Join(d.moduleRoot(), ".jsexample.previous"))
	if err != nil || previous.manifest.Version != "1.1.0" {
		t.Fatalf("previous backup = %v, %v", previous, err)
	}

	// 好新版正常更新，上一版备份仍保留 1.1.0。
	publish("1.4.0", goodCode)
	if result := check(); result.Status != managedModuleStatusUpdated || !result.Updated ||
		result.CurrentVersion != "1.4.0" || result.LatestVersion != "1.4.0" {
		t.Fatalf("updated result = %+v", result)
	}
	if installedVersion() != "1.4.0" {
		t.Fatalf("installed = %s", installedVersion())
	}
	previous, err = readModuleManifest(filepath.Join(d.moduleRoot(), ".jsexample.previous"))
	if err != nil || previous.manifest.Version != "1.1.0" {
		t.Fatalf("previous backup after update = %v, %v", previous, err)
	}
	if status := engine.bundledModuleUpdateStatus(); status.Status != managedModuleStatusUpdated ||
		status.CurrentVersion != "1.4.0" || status.CheckedAt == "" {
		t.Fatalf("persisted status after update = %+v", status)
	}
}
