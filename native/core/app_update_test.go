package core

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestInstallIDConcurrentInitialization(t *testing.T) {
	dir := t.TempDir()
	engine := &nativeEngine{directory: dir}

	const workers = 16
	ids := make([]string, workers)
	errs := make([]error, workers)
	start := make(chan struct{})
	var wg sync.WaitGroup
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(index int) {
			defer wg.Done()
			<-start
			ids[index], errs[index] = engine.installID()
		}(i)
	}
	close(start)
	wg.Wait()

	for i, err := range errs {
		if err != nil {
			t.Fatalf("worker %d returned error: %v", i, err)
		}
		if !nativeInstallIDPattern.MatchString(ids[i]) {
			t.Fatalf("worker %d returned invalid id %q", i, ids[i])
		}
		if ids[i] != ids[0] {
			t.Fatalf("worker %d returned id %q, want %q", i, ids[i], ids[0])
		}
	}

	raw, err := os.ReadFile(filepath.Join(dir, "install-id"))
	if err != nil {
		t.Fatalf("read install-id: %v", err)
	}
	if string(raw) != ids[0] {
		t.Fatalf("disk install-id = %q, want %q", string(raw), ids[0])
	}
}

func TestNativeReleaseDownloadURL(t *testing.T) {
	originalProject := nativeProjectURL
	t.Cleanup(func() { nativeProjectURL = originalProject })
	nativeProjectURL = "https://github.com/Xanerix/guoapp"

	cases := []struct {
		goos, goarch string
		portable     bool
		want         string
	}{
		{"android", "arm64", false, "https://github.com/Xanerix/guoapp/releases/download/app-v2.0.7-120/guoapp-2.0.7%2B120-arm64-v8a.apk"},
		{"android", "arm", false, "https://github.com/Xanerix/guoapp/releases/download/app-v2.0.7-120/guoapp-2.0.7%2B120-armeabi-v7a.apk"},
		{"android", "amd64", false, "https://github.com/Xanerix/guoapp/releases/download/app-v2.0.7-120/guoapp-2.0.7%2B120-x86_64.apk"},
		{"windows", "amd64", false, "https://github.com/Xanerix/guoapp/releases/download/app-v2.0.7-120/guoapp-2.0.7%2B120-windows-x64-setup.exe"},
		{"windows", "amd64", true, "https://github.com/Xanerix/guoapp/releases/download/app-v2.0.7-120/guoapp-2.0.7%2B120-windows-x64.zip"},
		{"darwin", "arm64", false, "https://github.com/Xanerix/guoapp/releases/download/app-v2.0.7-120/guoapp-2.0.7%2B120-macos-universal.dmg"},
		{"ios", "arm64", false, "https://github.com/Xanerix/guoapp/releases/download/app-v2.0.7-120/guoapp-2.0.7%2B120-ios-unsigned.ipa"},
		{"linux", "amd64", false, "https://github.com/Xanerix/guoapp/releases/download/app-v2.0.7-120/guoapp-2.0.7%2B120-linux-x86_64.AppImage"},
		{"linux", "arm64", false, ""},
	}
	releaseURL := "https://github.com/Xanerix/guoapp/releases/tag/app-v2.0.7-120"
	for _, tc := range cases {
		got := nativeReleaseDownloadURL("2.0.7+120", releaseURL, tc.goos, tc.goarch, tc.portable)
		if got != tc.want {
			t.Fatalf("nativeReleaseDownloadURL(%s/%s, portable=%v) = %q, want %q", tc.goos, tc.goarch, tc.portable, got, tc.want)
		}
	}
}

func TestResolveUpdateDownloadSelectsHealthyMirror(t *testing.T) {
	originalProject := nativeProjectURL
	originalMirrors := releaseMirrorPrefixes
	t.Cleanup(func() {
		nativeProjectURL = originalProject
		releaseMirrorPrefixes = originalMirrors
	})
	nativeProjectURL = "https://github.com/Xanerix/guoapp"

	htmlMirror := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("<html>blocked</html>"))
	}))
	defer htmlMirror.Close()

	slowMirror := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-r.Context().Done():
			return
		case <-time.After(300 * time.Millisecond):
		}
		w.Header().Set("Content-Type", "application/octet-stream")
		w.WriteHeader(http.StatusPartialContent)
	}))
	defer slowMirror.Close()

	fastMirror := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Range") != "bytes=0-0" {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/vnd.android.package-archive")
		w.WriteHeader(http.StatusPartialContent)
		_, _ = w.Write([]byte("P"))
	}))
	defer fastMirror.Close()

	releaseMirrorPrefixes = []string{htmlMirror.URL + "/", slowMirror.URL + "/", fastMirror.URL + "/"}
	engine := &nativeEngine{downloader: &Downloader{client: fastMirror.Client()}}
	direct := "https://github.com/Xanerix/guoapp/releases/download/app-v2.0.7-120/guoapp-2.0.7%2B120-arm64-v8a.apk"

	resolved, err := engine.resolveUpdateDownload(context.Background(), direct)
	if err != nil {
		t.Fatalf("resolveUpdateDownload failed: %v", err)
	}
	want := fastMirror.URL + "/" + direct
	if resolved != want {
		t.Fatalf("resolved = %q, want %q", resolved, want)
	}
}

func TestResolveUpdateDownloadRejectsForeignURL(t *testing.T) {
	originalProject := nativeProjectURL
	t.Cleanup(func() { nativeProjectURL = originalProject })
	nativeProjectURL = "https://github.com/Xanerix/guoapp"

	engine := &nativeEngine{downloader: &Downloader{client: http.DefaultClient}}
	_, err := engine.resolveUpdateDownload(context.Background(), "https://evil.example/releases/download/a/b.apk")
	if err == nil || !strings.Contains(err.Error(), "不属于本项目") {
		t.Fatalf("expected foreign URL rejection, got: %v", err)
	}
}

func TestNativeUpdateNotesAndPublishedAt(t *testing.T) {
	// 新清单：说明清洗去空、发布时间原样透传。
	notes := nativeUpdateNotes([]string{" 修复播放 ", "", "新增热搜"})
	if len(notes) != 2 || notes[0] != "修复播放" || notes[1] != "新增热搜" {
		t.Fatalf("nativeUpdateNotes = %v", notes)
	}
	if got := nativeUpdatePublishedAt("2026-12-15T08:40:12Z"); got != "2026-12-15T08:40:12Z" {
		t.Fatalf("nativeUpdatePublishedAt = %q", got)
	}
	// 旧清单/异常值：退回空，弹窗不展示对应行。
	if nativeUpdateNotes(nil) != nil || nativeUpdateNotes([]string{"", " "}) != nil {
		t.Fatal("empty notes must stay nil")
	}
	if got := nativeUpdatePublishedAt("not-a-date"); got != "" {
		t.Fatalf("invalid publishedAt = %q, want empty", got)
	}
	long := make([]string, 30)
	for i := range long {
		long[i] = strings.Repeat("条", 300)
	}
	cleaned := nativeUpdateNotes(long)
	if len(cleaned) != 20 || len([]rune(cleaned[0])) != 200 {
		t.Fatalf("notes cap = %d lines / %d runes", len(cleaned), len([]rune(cleaned[0])))
	}
}

func TestNativeUpdateManifestCompatibility(t *testing.T) {
	// 旧清单（无 notes/publishedAt）可读，新字段为空。
	var old nativeUpdate
	if err := json.Unmarshal([]byte(`{"available":true,"version":"2.5.56+250","url":"https://example.com/r","size":62825113}`), &old); err != nil {
		t.Fatal(err)
	}
	if old.Notes != nil || old.PublishedAt != "" || old.Size != 62825113 {
		t.Fatalf("old manifest = %+v", old)
	}
	// 新清单多出的字段正常解析；旧客户端靠忽略未知字段兼容新清单。
	var latest nativeUpdate
	raw := `{"available":true,"version":"2.6.0+260","url":"https://example.com/r","notes":["修复播放"],"publishedAt":"2026-12-15T08:40:12Z","futureField":1}`
	if err := json.Unmarshal([]byte(raw), &latest); err != nil {
		t.Fatal(err)
	}
	if len(latest.Notes) != 1 || latest.PublishedAt == "" {
		t.Fatalf("new manifest = %+v", latest)
	}
	// 回给 Dart 时空字段省略，旧 Dart 不会读到假说明/假时间。
	encoded, err := json.Marshal(nativeUpdate{Available: true, Version: "2.5.56+250"})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(encoded), "notes") || strings.Contains(string(encoded), "publishedAt") {
		t.Fatalf("empty fields must be omitted: %s", encoded)
	}
}

// saveUpdateConfig 保存并在测试后恢复更新链路的包级配置，
// 避免兜底默认值被某个用例改掉后污染其他用例。
func saveUpdateConfig(t *testing.T) {
	t.Helper()
	originalServer, originalProject := nativeUpdateServer, nativeProjectURL
	originalDefaults, originalTimeout := defaultNativeUpdateManifestServers, nativeUpdateFetchTimeout
	t.Cleanup(func() {
		nativeUpdateServer, nativeProjectURL = originalServer, originalProject
		defaultNativeUpdateManifestServers, nativeUpdateFetchTimeout = originalDefaults, originalTimeout
	})
}

func TestNativeUpdateManifestServersFallbackAndPrecedence(t *testing.T) {
	saveUpdateConfig(t)

	// vars 未配置（注入为空/只有空白与逗号）：兜底官方清单源。
	for _, configured := range []string{"", "  ", " , ,"} {
		nativeUpdateServer = configured
		got := nativeUpdateManifestServers()
		if len(got) != len(defaultNativeUpdateManifestServers) {
			t.Fatalf("configured %q: manifest servers = %v, want defaults %v", configured, got, defaultNativeUpdateManifestServers)
		}
		for i := range got {
			if got[i] != defaultNativeUpdateManifestServers[i] {
				t.Fatalf("configured %q: manifest servers = %v, want defaults %v", configured, got, defaultNativeUpdateManifestServers)
			}
		}
	}
	// 兜底清单源必须是官方静态源（Pages / 仓库 docs），
	// 且路径下确有 build_pages 生成的 v1/latest。
	for _, server := range defaultNativeUpdateManifestServers {
		if !moduleUpdateServerTrusted(server) {
			t.Fatalf("default manifest server %q is not an official static source", server)
		}
	}

	// 配置了就只用配置的，不混入官方兜底。
	nativeUpdateServer = " https://updates.example.com/ , https://backup.example.com "
	got := nativeUpdateManifestServers()
	want := []string{"https://updates.example.com", "https://backup.example.com"}
	if len(got) != len(want) || got[0] != want[0] || got[1] != want[1] {
		t.Fatalf("configured manifest servers = %v, want %v", got, want)
	}
}

func TestNativeEffectiveProjectURLDefault(t *testing.T) {
	saveUpdateConfig(t)

	nativeProjectURL = ""
	if got := nativeEffectiveProjectURL(); got != defaultNativeProjectURL {
		t.Fatalf("unconfigured project = %q, want %q", got, defaultNativeProjectURL)
	}
	if got, want := nativeReleasePrefix(), defaultNativeProjectURL+"/releases/"; got != want {
		t.Fatalf("unconfigured release prefix = %q, want %q", got, want)
	}
	// 未配置时下载链接也按官方仓库生成，不再返回空。
	download := nativeReleaseDownloadURL(
		"2.5.60+254",
		defaultNativeProjectURL+"/releases/tag/app-v2.5.60-254",
		"android", "arm64", false,
	)
	wantDownload := defaultNativeProjectURL + "/releases/download/app-v2.5.60-254/guoapp-2.5.60%2B254-arm64-v8a.apk"
	if download != wantDownload {
		t.Fatalf("unconfigured download URL = %q, want %q", download, wantDownload)
	}

	// 配置优先，尾斜杠归一。
	nativeProjectURL = "https://github.com/Xanerix/guoapp/"
	if got := nativeEffectiveProjectURL(); got != "https://github.com/Xanerix/guoapp" {
		t.Fatalf("configured project = %q", got)
	}
}

// vars 全未配置时 checkUpdate 必须走通：清单兜底源（此处用
// 本地服务冒充）+ 项目地址兜底做发布页归属校验与下载链接。
func TestCheckUpdateUnconfiguredUsesDefaultManifest(t *testing.T) {
	saveUpdateConfig(t)
	nativeUpdateServer, nativeProjectURL = "", ""

	manifest := `{"available":true,"version":"2.5.60+254",` +
		`"url":"https://github.com/jiaguoliang2022/guoapp/releases/tag/app-v2.5.60-254",` +
		`"notes":["修复更新"],"publishedAt":"2026-12-15T08:40:12Z"}`
	broken := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer broken.Close()
	healthy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/latest" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(manifest))
	}))
	defer healthy.Close()
	// 第一个兜底源失败时轮到第二个。
	defaultNativeUpdateManifestServers = []string{broken.URL, healthy.URL}

	engine := &nativeEngine{downloader: &Downloader{client: healthy.Client()}}
	latest, err := engine.checkUpdate(context.Background(), "2.5.59+253")
	if err != nil {
		t.Fatalf("checkUpdate unconfigured failed: %v", err)
	}
	if !latest.Available || latest.Version != "2.5.60+254" {
		t.Fatalf("checkUpdate unconfigured = %+v", latest)
	}
	if !strings.HasPrefix(latest.DownloadURL, defaultNativeProjectURL+"/releases/download/app-v2.5.60-254/") {
		t.Fatalf("download URL = %q, want under default project releases", latest.DownloadURL)
	}

	// 已是最新时不误报有更新。
	latest, err = engine.checkUpdate(context.Background(), "2.5.60+254")
	if err != nil || latest.Available {
		t.Fatalf("checkUpdate current = %+v, err = %v", latest, err)
	}
}

// 兜底源挂死时单源超时后轮到下一个，不拖满客户端超时。
func TestCheckUpdateDefaultManifestSourceTimeout(t *testing.T) {
	saveUpdateConfig(t)
	nativeUpdateServer, nativeProjectURL = "", ""
	nativeUpdateFetchTimeout = 100 * time.Millisecond

	hanging := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		<-r.Context().Done()
	}))
	defer hanging.Close()
	healthy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"available":true,"version":"2.5.60+254",` +
			`"url":"https://github.com/jiaguoliang2022/guoapp/releases/tag/app-v2.5.60-254"}`))
	}))
	defer healthy.Close()
	defaultNativeUpdateManifestServers = []string{hanging.URL, healthy.URL}

	engine := &nativeEngine{downloader: &Downloader{client: healthy.Client()}}
	start := time.Now()
	latest, err := engine.checkUpdate(context.Background(), "2.5.59+253")
	if err != nil || !latest.Available {
		t.Fatalf("checkUpdate with hanging source = %+v, err = %v", latest, err)
	}
	if elapsed := time.Since(start); elapsed > 5*time.Second {
		t.Fatalf("checkUpdate took %v, hanging source was not cut off", elapsed)
	}
}

func TestIsPortableWindowsDir(t *testing.T) {
	dir := t.TempDir()
	if isPortableWindowsDir(dir) {
		t.Fatal("empty dir must not be portable")
	}
	if err := os.Mkdir(filepath.Join(dir, "userdata"), 0o755); err != nil {
		t.Fatal(err)
	}
	if !isPortableWindowsDir(dir) {
		t.Fatal("userdata without uninstaller must be portable")
	}
	if err := os.WriteFile(filepath.Join(dir, "unins000.exe"), []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	if isPortableWindowsDir(dir) {
		t.Fatal("unins000.exe present must be installed, not portable")
	}
}
