package core

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"path"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const streamCopyBufferSize = 128 << 10

var streamCopyBufferPool = sync.Pool{
	New: func() any { return new([streamCopyBufferSize]byte) },
}

type streamWriterOnly struct{ io.Writer }
type streamReaderOnly struct{ io.Reader }

// countingResponseWriter 记录实际写出的状态与字节数，
// 用于判断预取分片是否已被播放器完整取走。
type countingResponseWriter struct {
	http.ResponseWriter
	status  int
	written int64
}

func (writer *countingResponseWriter) WriteHeader(status int) {
	writer.status = status
	writer.ResponseWriter.WriteHeader(status)
}

func (writer *countingResponseWriter) Write(data []byte) (int, error) {
	if writer.status == 0 {
		writer.status = http.StatusOK
	}
	written, err := writer.ResponseWriter.Write(data)
	writer.written += int64(written)
	return written, err
}

func getStreamCopyBuffer() *[streamCopyBufferSize]byte {
	return streamCopyBufferPool.Get().(*[streamCopyBufferSize]byte)
}

func putStreamCopyBuffer(buf *[streamCopyBufferSize]byte) {
	streamCopyBufferPool.Put(buf)
}

type nativeStreamAsset struct {
	kind          string
	address       string
	localFile     string
	data          []byte
	contentType   string
	total         int64
	etag          string
	modified      string
	rewritten     string
	rewrittenAds  bool
	rewrittenDone bool
	fetchedAt     time.Time
	// served 表示预取数据已被播放器完整取走过：内存预算淘汰时
	// 最先释放这类数据（回跳时按 address 重新向上游取即可），
	// 不能让已播完的分片在整个会话生命周期里一直占着内存。
	served bool
}

type nativeStreamSession struct {
	origin          string
	credentials     *MediaCredentials
	source          string
	mu              sync.Mutex
	assets          map[string]nativeStreamAsset
	referer         string
	key             []byte
	ctx             context.Context
	cancel          context.CancelFunc
	lastUsed        time.Time
	diagnosticID    string
	cencKey         []byte
	cencAuto        bool
	cencMu          sync.Mutex
	cenc            *cencLayout
	cencPrefix      []byte
	cencPrefixTotal int64
}

type nativeStreamServer struct {
	mu         sync.Mutex
	listenerMu sync.Mutex
	downloader *Downloader
	address    string
	sessions   map[string]*nativeStreamSession
	server     *http.Server
	lan        *http.Server
	lanPort    int
	lanListen  string

	// 播放器取流活动（按会话 token）：预取据此给正在播放的
	// 会话让路。serveMu 与 mu 分开，避免取流热路径与会话表
	// 增删互相阻塞；条目在会话释放时删除，不随集数累积。
	serveMu       sync.Mutex
	activeServes  map[string]int
	lastServeEnds map[string]time.Time
	// prefetchSlot 全局预取并发上限 1：多个会话（主播放/
	// 预开/预览）同时预取会叠加抢带宽，串行化后与当前播放
	// 的竞争只剩一路，再由让路+限速兜底。
	prefetchSlot chan struct{}
}

// nativeStreamDataBudget 全部流会话驻留的预取数据总量上限。
// 滚动窗口 5 集按距离分预算满窗约 39MB（见
// prefetchBudgetForDistance），加下一季首集与当前集驻留
// 仍在 64MB 内；同时保证会话泄漏或槽位累积时 Go 堆不会
// 随连播集数无界增长（旧版 16 会话×16MB=256MB）。
const nativeStreamDataBudget = 64 << 20

func (stream *nativeStreamServer) beginServe(token string) {
	stream.serveMu.Lock()
	if stream.activeServes == nil {
		stream.activeServes = map[string]int{}
	}
	stream.activeServes[token]++
	stream.serveMu.Unlock()
}

func (stream *nativeStreamServer) endServe(token string) {
	stream.serveMu.Lock()
	if stream.activeServes[token] > 1 {
		stream.activeServes[token]--
	} else {
		delete(stream.activeServes, token)
		if stream.lastServeEnds == nil {
			stream.lastServeEnds = map[string]time.Time{}
		}
		stream.lastServeEnds[token] = time.Now()
	}
	stream.serveMu.Unlock()
}

func (stream *nativeStreamServer) sessionServing(token string) bool {
	stream.serveMu.Lock()
	defer stream.serveMu.Unlock()
	return stream.activeServes[token] > 0
}

func (stream *nativeStreamServer) currentServeToken() string {
	stream.serveMu.Lock()
	defer stream.serveMu.Unlock()
	for token, active := range stream.activeServes {
		if active > 0 {
			return token
		}
	}
	var current string
	var latest time.Time
	for token, ended := range stream.lastServeEnds {
		if ended.After(latest) {
			latest = ended
			current = token
		}
	}
	return current
}

// prefetchShouldYield 其他会话正在被播放器取流（或刚取完
// 一个分片、马上会取下一个）时预取应让路：当前集缓冲健康
// 优先于下一集提前量。250ms 宽限覆盖分片之间的取流间隙。
func (stream *nativeStreamServer) prefetchShouldYield(token string) bool {
	stream.serveMu.Lock()
	defer stream.serveMu.Unlock()
	for other, active := range stream.activeServes {
		if other != token && active > 0 {
			return true
		}
	}
	cutoff := time.Now().Add(-250 * time.Millisecond)
	for other, ended := range stream.lastServeEnds {
		if other != token && ended.After(cutoff) {
			return true
		}
	}
	return false
}

func (stream *nativeStreamServer) otherSessionServing(token string) bool {
	stream.serveMu.Lock()
	defer stream.serveMu.Unlock()
	for other, active := range stream.activeServes {
		if other != token && active > 0 {
			return true
		}
	}
	return false
}

// waitPrefetchTurn 优先让当前播放取流；其他会话持续取流时
// 严格让路，只有分片间短暂间隙最多等 400ms 就取一小块，
// 避免下一集预取永远轮不到。ctx 到期（预取预算耗尽/取消）
// 返回 false，已取到的部分保留。
func (stream *nativeStreamServer) waitPrefetchTurn(ctx context.Context, token string) bool {
	for stream.otherSessionServing(token) {
		timer := time.NewTimer(60 * time.Millisecond)
		select {
		case <-ctx.Done():
			timer.Stop()
			return false
		case <-timer.C:
		}
	}
	if !stream.prefetchShouldYield(token) {
		return ctx.Err() == nil
	}
	timer := time.NewTimer(400 * time.Millisecond)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-timer.C:
		return ctx.Err() == nil
	}
}

func (stream *nativeStreamServer) acquirePrefetch(ctx context.Context) (func(), bool) {
	stream.mu.Lock()
	if stream.prefetchSlot == nil {
		stream.prefetchSlot = make(chan struct{}, 1)
	}
	slot := stream.prefetchSlot
	stream.mu.Unlock()
	select {
	case slot <- struct{}{}:
		return func() { <-slot }, true
	case <-ctx.Done():
		return nil, false
	}
}

// enforceDataBudget 把全部会话驻留的预取数据压回预算内。
// 淘汰顺序：已完整播过的分片最先，其次其他会话最旧的未播
// 分片，最后才动 keepToken 会话（刚预取的下一集）的分片；
// 播放列表/密钥/初始化段不淘汰（体积小且切集起播依赖）。
// 被淘汰分片只清 data，address 保留，回跳时重新向上游取。
func (stream *nativeStreamServer) enforceDataBudget(budget int64, keepToken, keepID string) {
	playToken := stream.currentServeToken()
	type candidate struct {
		token     string
		id        string
		size      int64
		served    bool
		keep      bool
		fetchedAt time.Time
	}
	for {
		stream.mu.Lock()
		sessions := make(map[string]*nativeStreamSession, len(stream.sessions))
		for token, session := range stream.sessions {
			sessions[token] = session
		}
		stream.mu.Unlock()

		var total int64
		var victim *candidate
		for token, session := range sessions {
			session.mu.Lock()
			for id, asset := range session.assets {
				size := int64(len(asset.data))
				if size == 0 {
					continue
				}
				total += size
				if asset.kind != "segment" && asset.kind != "media" {
					continue
				}
				if token == keepToken && id == keepID {
					continue
				}
				if token == playToken && !asset.served {
					continue
				}
				entry := candidate{
					token: token, id: id, size: size,
					served: asset.served, keep: token == keepToken,
					fetchedAt: asset.fetchedAt,
				}
				if victim == nil || evictBefore(entry.served, entry.keep, entry.fetchedAt, victim.served, victim.keep, victim.fetchedAt) {
					copied := entry
					victim = &copied
				}
			}
			session.mu.Unlock()
		}
		if total <= budget || victim == nil {
			return
		}
		session := sessions[victim.token]
		if session == nil {
			return
		}
		session.mu.Lock()
		cleared := false
		if asset, ok := session.assets[victim.id]; ok && int64(len(asset.data)) == victim.size {
			asset.data = nil
			asset.served = false
			session.assets[victim.id] = asset
			cleared = true
		}
		session.mu.Unlock()
		if !cleared {
			// 并发取流/预取改动了该资产：本轮放弃，下次
			// 存入或新会话时再压预算，避免空转死循环。
			return
		}
	}
}

func evictBefore(aServed, aKeep bool, aAt time.Time, bServed, bKeep bool, bAt time.Time) bool {
	if aServed != bServed {
		return aServed
	}
	if aKeep != bKeep {
		return !aKeep
	}
	return aAt.Before(bAt)
}

// probeHTTPListener 探活本地 HTTP 监听：只 dial 成功不算活——
// 监听刚被 Close/挂起回收时 backlog 还能接住连接，dial 成功
// 却无人应答（自愈测试实证 flaky）。发一个最小 HTTP 请求，
// 收到 HTTP 响应头才算活。
func probeHTTPListener(address string, timeout time.Duration) error {
	dialer := net.Dialer{Timeout: timeout}
	conn, err := dialer.Dial("tcp4", address)
	if err != nil {
		return err
	}
	defer func() { _ = conn.Close() }()
	_ = conn.SetDeadline(time.Now().Add(timeout))
	if _, err := io.WriteString(conn, "GET /__health__ HTTP/1.0\r\n\r\n"); err != nil {
		return err
	}
	buf := make([]byte, 5)
	if _, err := io.ReadFull(conn, buf); err != nil {
		return err
	}
	if string(buf) != "HTTP/" {
		return fmt.Errorf("探活响应异常: %q", buf)
	}
	return nil
}

func (stream *nativeStreamServer) lanOrigin(device string) (string, error) {
	if _, _, err := net.SplitHostPort(device); err != nil {
		device = net.JoinHostPort(device, "80")
	}
	probe, err := net.Dial("udp4", device)
	if err != nil {
		return "", fmt.Errorf("无法确定本机在局域网中的地址：%w", err)
	}
	host := probe.LocalAddr().(*net.UDPAddr).IP.String()
	_ = probe.Close()
	stream.mu.Lock()
	defer stream.mu.Unlock()
	if stream.lan != nil {
		// 局域网监听同样可能被挂起回收失效：探活失败关旧
		// 重启，不把死端口拼进投屏地址（回环 ensureLoopback
		// 同口径）。探本机局域网地址的 lanPort。
		dialErr := probeHTTPListener(net.JoinHostPort(host, strconv.Itoa(stream.lanPort)), 300*time.Millisecond)
		if dialErr != nil {
			_ = stream.lan.Close()
			stream.lan = nil
			stream.lanPort = 0
		}
	}
	if stream.lan == nil {
		listener, err := net.Listen("tcp4", stream.lanListen)
		if err != nil {
			return "", fmt.Errorf("无法开启局域网投屏服务：%w", err)
		}
		stream.lan = &http.Server{Handler: http.HandlerFunc(stream.nativeServe), ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 16384}
		stream.lanPort = listener.Addr().(*net.TCPAddr).Port
		server := stream.lan
		safeGo("stream-lan-serve", func() { _ = server.Serve(listener) })
	}
	return "http://" + net.JoinHostPort(host, strconv.Itoa(stream.lanPort)), nil
}

func (stream *nativeStreamServer) lanClose() {
	stream.mu.Lock()
	defer stream.mu.Unlock()
	if stream.lan != nil {
		_ = stream.lan.Close()
		stream.lan = nil
	}
}

func (session *nativeStreamSession) lanPlaylist(request *http.Request, body string) string {
	if origin := "http://" + request.Host; origin != session.origin {
		return strings.ReplaceAll(body, session.origin+"/", origin+"/")
	}
	return body
}

func (stream *nativeStreamServer) nativeRequest(request *http.Request) (*http.Response, error) {
	client := *stream.downloader.client
	client.Timeout = 0
	info, _ := request.Context().Value(nativeStreamDiagnosticKey{}).(nativeStreamDiagnostic)
	response, err := stream.downloader.doMediaRequestWithClient(request, &client)
	if err != nil {
		stream.nativeLogError(info, "upstream_error", request.URL.String(), err, "")
		return response, err
	}
	address := request.URL.String()
	if response.Request != nil && response.Request.URL != nil {
		address = response.Request.URL.String()
	}
	if response.StatusCode != http.StatusOK && response.StatusCode != http.StatusPartialContent {
		stream.nativeLog(info, "upstream_status", address, "", response.StatusCode, response.Header.Get("Content-Type"))
	}
	response.Body = &nativeDiagnosticBody{ReadCloser: response.Body, stream: stream, info: info, address: address}
	return response, nil
}

var nativePlaylistURI = regexp.MustCompile(`URI="([^"]+)"`)

func newNativeStreamServer(d *Downloader) (*nativeStreamServer, error) {
	stream := &nativeStreamServer{downloader: d, lanListen: ":0", sessions: map[string]*nativeStreamSession{}}
	if err := stream.startLoopback(); err != nil {
		return nil, err
	}
	return stream, nil
}

// startLoopback requires listenerMu once the stream has been published.
func (stream *nativeStreamServer) startLoopback() error {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		recordStreamListener(stream.downloader, "listen_failed", 0, err)
		return errors.New("无法初始化本机播放器")
	}
	server := &http.Server{Handler: http.HandlerFunc(stream.nativeServe), ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 16384}
	previous := stream.server
	stream.server = server
	stream.address = "http://" + listener.Addr().String()
	// 监听重启换端口后，已有会话的 origin 还指向死端口：
	// 播放列表里后续生成的分片地址会拼死端口。统一刷新
	// 到新地址（播放器手里的旧播放列表地址本身已死，靠
	// 恢复重解析；新生成的地址不能再带死端口）。
	stream.mu.Lock()
	for _, session := range stream.sessions {
		session.origin = stream.address
	}
	stream.mu.Unlock()
	port := listener.Addr().(*net.TCPAddr).Port
	recordStreamListener(stream.downloader, "listen_started", port, nil)
	safeGo("stream-serve", func() {
		recordStreamListener(stream.downloader, "listen_exited", port, server.Serve(listener))
	})
	if previous != nil {
		_ = previous.Close()
	}
	return nil
}

func (stream *nativeStreamServer) ensureLoopback(ctx context.Context) error {
	stream.listenerMu.Lock()
	defer stream.listenerMu.Unlock()
	// iOS can defunct a suspended app's listener without closing its descriptor.
	err := probeHTTPListener(strings.TrimPrefix(stream.address, "http://"), 500*time.Millisecond)
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if err == nil {
		return nil
	}
	_, portText, _ := net.SplitHostPort(strings.TrimPrefix(stream.address, "http://"))
	port, _ := strconv.Atoi(portText)
	recordStreamListener(stream.downloader, "listen_probe_failed", port, err)
	return stream.startLoopback()
}

func recordStreamListener(d *Downloader, event string, port int, err error) {
	level := "info"
	message := fmt.Sprintf("port=%d", port)
	switch {
	case errors.Is(err, http.ErrServerClosed):
		message += " reason=server_closed"
	case err != nil:
		level = "warning"
		message += " reason=" + nativeStreamError(err)
		var errno syscall.Errno
		if errors.As(err, &errno) {
			message += fmt.Sprintf(" errno=%d", errno)
		}
	}
	d.recordDiagnostic(diagnosticEvent{
		Event: "stream." + event, Level: level, Host: "127.0.0.1", Message: message,
	})
}

func (stream *nativeStreamServer) nativeOpen(source string, media ProviderMedia) (string, string) {
	tokenBytes := make([]byte, 24)
	if _, err := rand.Read(tokenBytes); err != nil {
		panic(err)
	}
	token := hex.EncodeToString(tokenBytes)
	ctx, cancel := context.WithCancel(providerMediaContext(context.Background(), media.Credentials))
	stream.listenerMu.Lock()
	origin := stream.address
	stream.listenerMu.Unlock()
	session := &nativeStreamSession{origin: origin, assets: map[string]nativeStreamAsset{}, referer: media.Referer, key: media.HLSKey, cencKey: append([]byte(nil), media.CENCKey...), ctx: ctx, cancel: cancel, lastUsed: time.Now(), credentials: media.Credentials, source: source, diagnosticID: nativeStreamID(token)}
	stream.mu.Lock()
	for id, old := range stream.sessions {
		// 正在被播放器取流的会话绝不淘汰：lastUsed 只在取流
		// 开始时更新，长分片/暂停恢复都可能超过 30 分钟，
		// 误杀当前集会直接断流报“播放已结束”。
		if time.Since(old.lastUsed) > 30*time.Minute && !stream.sessionServing(id) {
			stream.nativeCancel(old, "idle_expired")
			delete(stream.sessions, id)
			stream.forgetServeActivity(id)
		}
	}
	if len(stream.sessions) >= 16 {
		oldest := ""
		for id, old := range stream.sessions {
			if stream.sessionServing(id) {
				continue
			}
			if oldest == "" || old.lastUsed.Before(stream.sessions[oldest].lastUsed) {
				oldest = id
			}
		}
		if oldest != "" {
			stream.nativeCancel(stream.sessions[oldest], "capacity_eviction")
			delete(stream.sessions, oldest)
			stream.forgetServeActivity(oldest)
		}
	}
	stream.sessions[token] = session
	stream.mu.Unlock()
	// 新会话加入时顺手把驻留预取数据压回预算：旧集已播分片
	// 在这里被回收，不等 Dart 逐条 release 才释放内存。
	stream.enforceDataBudget(nativeStreamDataBudget, token, "")
	entry := nativeStreamAsset{kind: "media", address: media.URL, contentType: "video/mp4"}
	parsedURL, parseErr := url.Parse(media.URL)
	isHLS := media.Playlist != "" || (parseErr == nil && strings.HasSuffix(strings.ToLower(parsedURL.Path), ".m3u8"))
	if isHLS {
		entry.contentType = "application/vnd.apple.mpegurl"
	}
	if media.Playlist != "" {
		entry.fetchedAt = time.Now()
		entry.data = []byte(media.Playlist)
		entry.contentType = "application/vnd.apple.mpegurl"
	}
	if isHLS || strings.Contains(entry.contentType, "mpegurl") {
		entry.kind = "entry_playlist"
	}
	return stream.nativeAsset(token, session, entry), token
}

func (stream *nativeStreamServer) nativeCancel(session *nativeStreamSession, reason string) {
	if reason != "release" {
		stream.nativeLog(nativeStreamDiagnostic{session: session.diagnosticID, source: session.source}, "session_cancel", "", "reason="+reason, 0, "")
	}
	session.cancel()
}

func (stream *nativeStreamServer) forgetServeActivity(token string) {
	stream.serveMu.Lock()
	delete(stream.activeServes, token)
	delete(stream.lastServeEnds, token)
	stream.serveMu.Unlock()
}

func (stream *nativeStreamServer) sessionLastUsed(token string) (time.Time, bool) {
	stream.mu.Lock()
	defer stream.mu.Unlock()
	session := stream.sessions[token]
	if session == nil {
		return time.Time{}, false
	}
	return session.lastUsed, true
}

func (stream *nativeStreamServer) nativeRelease(token string) {
	stream.mu.Lock()
	if session := stream.sessions[token]; session != nil {
		stream.nativeCancel(session, "release")
		delete(stream.sessions, token)
	}
	stream.mu.Unlock()
	stream.forgetServeActivity(token)
}

func nativeAssetID(address, parsedPath, contentType string) string {
	digest := sha256.Sum256([]byte(address + "\x00" + contentType))
	extension := ".ts"
	if parsedPath == "" {
		if parsed, err := url.Parse(address); err == nil {
			parsedPath = parsed.Path
		}
	}
	switch candidate := strings.ToLower(path.Ext(parsedPath)); candidate {
	case ".m3u8", ".ts", ".m4s", ".mp4", ".aac", ".m4a", ".mp3", ".vtt", ".webvtt", ".key":
		extension = candidate
	}
	switch contentType {
	case "application/vnd.apple.mpegurl":
		extension = ".m3u8"
	case "application/octet-stream":
		extension = ".key"
	case "video/mp4":
		extension = ".mp4"
	}
	return hex.EncodeToString(digest[:12]) + extension
}

func (stream *nativeStreamServer) nativeAsset(token string, session *nativeStreamSession, asset nativeStreamAsset) string {
	id := nativeAssetID(asset.address, "", asset.contentType)
	session.mu.Lock()
	if previous, found := session.assets[id]; !found || len(previous.data) == 0 || len(asset.data) > 0 {
		session.assets[id] = asset
	}
	session.mu.Unlock()
	return session.origin + "/" + token + "/" + id
}

func (stream *nativeStreamServer) nativeRewrite(token string, session *nativeStreamSession, body, base string) (string, error) {
	if stream.downloader.filterHLSAdsEnabled() {
		body = FilterHLSAds(body, base)
	}
	parsedBase, baseErr := url.Parse(base)
	lines := strings.Split(strings.ReplaceAll(body, "\r\n", "\n"), "\n")
	output := make([]string, 0, len(lines))
	type stagedAsset struct {
		id    string
		asset nativeStreamAsset
	}
	staged := make([]stagedAsset, 0, len(lines)/2)
	prefix := session.origin + "/" + token + "/"
	nextPlaylist := false
	for _, line := range lines {
		text := strings.TrimSpace(line)
		rewrite := func(reference string, key bool, contentType string) string {
			if strings.HasPrefix(reference, "data:") {
				return reference
			}
			if baseErr != nil {
				return ""
			}
			relative, err := url.Parse(reference)
			if err != nil {
				return ""
			}
			resolved := parsedBase.ResolveReference(relative)
			address := resolved.String()
			if !IsProviderHTTPMediaURL(address) {
				return ""
			}
			kind := "segment"
			switch contentType {
			case "application/vnd.apple.mpegurl":
				kind = "child_playlist"
			case "application/octet-stream":
				kind = "key"
			case "video/mp4":
				kind = "map"
			}
			asset := nativeStreamAsset{kind: kind, address: address, contentType: contentType}
			if key && len(session.key) == 16 {
				asset.data = append([]byte{}, session.key...)
				asset.contentType = "application/octet-stream"
			}
			id := nativeAssetID(asset.address, resolved.Path, asset.contentType)
			staged = append(staged, stagedAsset{id: id, asset: asset})
			return prefix + id
		}
		if text != "" && !strings.HasPrefix(text, "#") {
			contentType := ""
			if nextPlaylist {
				contentType = "application/vnd.apple.mpegurl"
			}
			line = rewrite(text, false, contentType)
			nextPlaylist = false
			if line == "" {
				return "", errors.New("播放列表中的媒体地址无效")
			}
		} else if strings.Contains(text, "URI=") {
			invalid := false
			line = nativePlaylistURI.ReplaceAllStringFunc(line, func(match string) string {
				reference := nativePlaylistURI.FindStringSubmatch(match)[1]
				key := strings.HasPrefix(text, "#EXT-X-KEY:") || strings.HasPrefix(text, "#EXT-X-SESSION-KEY:")
				contentType := ""
				switch {
				case key:
					contentType = "application/octet-stream"
				case strings.HasPrefix(text, "#EXT-X-MAP:"):
					contentType = "video/mp4"
				case strings.HasPrefix(text, "#EXT-X-MEDIA:"), strings.HasPrefix(text, "#EXT-X-I-FRAME-STREAM-INF:"), strings.HasPrefix(text, "#EXT-X-RENDITION-REPORT:"):
					contentType = "application/vnd.apple.mpegurl"
				}
				updated := rewrite(reference, key, contentType)
				if updated == "" {
					invalid = true
				}
				return "URI=\"" + updated + "\""
			})
			if invalid {
				return "", errors.New("播放列表中的附属地址无效")
			}
		}
		if strings.HasPrefix(text, "#EXT-X-STREAM-INF:") {
			nextPlaylist = true
		}
		output = append(output, line)
	}
	if len(staged) > 0 {
		session.mu.Lock()
		for _, item := range staged {
			if previous, found := session.assets[item.id]; !found || len(previous.data) == 0 || len(item.asset.data) > 0 {
				session.assets[item.id] = item.asset
			}
		}
		session.mu.Unlock()
	}
	return strings.Join(output, "\n"), nil
}

func (stream *nativeStreamServer) nativeServe(writer http.ResponseWriter, request *http.Request) {
	// 代理 handler 里任何 panic 都不能带崩整个 App 进程：
	// 在线源播放数秒闪退且无崩溃栈，Go panic 是嫌疑之一。
	defer func() {
		if recovered := recover(); recovered != nil {
			// 落盘留证：只回 502 不记，闪退排查无从下手。
			saveNativeCrash(recovered, "stream-serve")
			http.Error(writer, "播放代理异常，请重试", http.StatusBadGateway)
		}
	}()
	if request.Method != http.MethodGet && request.Method != http.MethodHead {
		writer.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	parts := strings.Split(strings.Trim(request.URL.Path, "/"), "/")
	if len(parts) != 2 {
		http.NotFound(writer, request)
		return
	}
	stream.mu.Lock()
	session := stream.sessions[parts[0]]
	if session != nil {
		session.lastUsed = time.Now()
	}
	stream.mu.Unlock()
	if session == nil {
		http.Error(writer, "播放已结束", http.StatusGone)
		return
	}
	// 记录取流活动：其他会话的预取据此让路，淘汰逻辑据此
	// 保护正在播放的会话不被误杀。
	stream.beginServe(parts[0])
	defer stream.endServe(parts[0])
	session.mu.Lock()
	asset, found := session.assets[parts[1]]
	session.mu.Unlock()
	info := nativeStreamDiagnostic{session: session.diagnosticID, asset: asset.kind, source: session.source}
	if !found {
		stream.nativeLog(info, "asset_missing", "", "", 0, "")
		http.NotFound(writer, request)
		return
	}
	ctx, cancel := context.WithCancel(providerMediaContext(withProxySource(request.Context(), session.source), session.credentials))
	defer cancel()
	ctx = context.WithValue(ctx, nativeStreamDiagnosticKey{}, info)
	stop := context.AfterFunc(session.ctx, cancel)
	defer stop()
	writer.Header().Set("Cache-Control", "no-store")
	if len(session.cencKey) > 0 && asset.kind == "media" && (session.cencAuto || request.URL.Query().Get("decrypt") == "1") {
		stream.nativeServeDecrypted(ctx, writer, request, session, asset)
		return
	}
	if len(asset.data) > 0 && strings.Contains(asset.contentType, "mpegurl") &&
		!asset.fetchedAt.IsZero() && time.Since(asset.fetchedAt) > 90*time.Second {
		session.mu.Lock()
		if cur, ok := session.assets[parts[1]]; ok {
			cur.data, cur.rewritten, cur.rewrittenDone = nil, "", false
			session.assets[parts[1]] = cur
		}
		session.mu.Unlock()
		asset.data = nil
	}
	if len(asset.data) > 0 && asset.total > int64(len(asset.data)) {
		if stream.nativeServePrefix(ctx, writer, request, session, asset) {
			return
		}
		asset.data = nil
	}
	if len(asset.data) > 0 {
		if strings.Contains(asset.contentType, "mpegurl") {
			filterAds := stream.downloader.filterHLSAdsEnabled()
			var body string
			var err error
			if asset.rewrittenDone && asset.rewrittenAds == filterAds {
				body = asset.rewritten
			} else {
				body, err = stream.nativeRewrite(parts[0], session, string(asset.data), asset.address)
				if err != nil {
					stream.nativeLog(info, "playlist_rewrite", asset.address, "kind="+nativePlaylistKind(string(asset.data))+" error="+nativeStreamError(err), 0, "")
					http.Error(writer, err.Error(), http.StatusBadGateway)
					return
				}
				session.mu.Lock()
				if cur, ok := session.assets[parts[1]]; ok && len(cur.data) == len(asset.data) {
					cur.rewritten = body
					cur.rewrittenAds = filterAds
					cur.rewrittenDone = true
					session.assets[parts[1]] = cur
				}
				session.mu.Unlock()
			}
			writer.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
			if request.Method == http.MethodGet {
				_, _ = io.WriteString(writer, session.lanPlaylist(request, body))
			}
		} else {
			writer.Header().Set("Content-Type", asset.contentType)
			if asset.etag != "" {
				writer.Header().Set("ETag", asset.etag)
			}
			counting := &countingResponseWriter{ResponseWriter: writer}
			http.ServeContent(counting, request, parts[1], time.Time{}, bytes.NewReader(asset.data))
			// 预取分片被完整取走后立即释放驻留数据：旧版一直
			// 留到会话释放，连播时当前集+下两集各占最高 16MB
			// 且只增不减。回跳重取时按 address 向上游重新取
			// （Exo 磁盘缓存通常先命中，根本到不了这里）。
			// 密钥/初始化段体积小且反复要用，不释放。
			if request.Method == http.MethodGet && asset.kind == "segment" &&
				(counting.status == http.StatusOK || counting.status == http.StatusPartialContent) &&
				counting.written >= int64(len(asset.data)) {
				session.mu.Lock()
				if cur, ok := session.assets[parts[1]]; ok && len(cur.data) == len(asset.data) {
					cur.data = nil
					cur.served = true
					session.assets[parts[1]] = cur
				}
				session.mu.Unlock()
			} else if request.Method == http.MethodGet && asset.kind == "media" &&
				counting.written > 0 {
				session.mu.Lock()
				if cur, ok := session.assets[parts[1]]; ok && len(cur.data) == len(asset.data) {
					cur.served = true
					session.assets[parts[1]] = cur
				}
				session.mu.Unlock()
			}
		}
		return
	}
	upstream, err := http.NewRequestWithContext(ctx, request.Method, asset.address, nil)
	if err != nil {
		http.Error(writer, "媒体地址无效", http.StatusBadGateway)
		return
	}
	upstream.Header.Set("User-Agent", UserAgent)
	upstream.Header.Set("Referer", session.referer)
	for _, name := range []string{"Range", "If-Range"} {
		if value := request.Header.Get(name); value != "" {
			upstream.Header.Set(name, value)
		}
	}
	response, err := stream.nativeRequest(upstream)
	if err != nil {
		http.Error(writer, "读取媒体失败，请重试", http.StatusBadGateway)
		return
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK && response.StatusCode != http.StatusPartialContent {
		if response.StatusCode == http.StatusUnauthorized || response.StatusCode == http.StatusForbidden {
			session.mu.Lock()
			for id, cached := range session.assets {
				if strings.Contains(cached.contentType, "mpegurl") && len(cached.data) > 0 {
					cached.data, cached.rewritten, cached.rewrittenDone = nil, "", false
					session.assets[id] = cached
				}
			}
			session.mu.Unlock()
		}
		body, _ := io.ReadAll(io.LimitReader(response.Body, 64<<10))
		err := stream.downloader.catalogResponseError(upstream, response, body)
		http.Error(writer, err.Error(), response.StatusCode)
		return
	}
	contentType := strings.ToLower(response.Header.Get("Content-Type"))
	finalURL := upstream.URL
	if response.Request != nil && response.Request.URL != nil {
		finalURL = response.Request.URL
	}
	contentIsMP4 := strings.Contains(contentType, "video/mp4")
	if contentIsMP4 && request.Header.Get("Range") != "" {
		for _, name := range []string{"Content-Type", "Content-Length", "Content-Range", "Accept-Ranges", "ETag", "Last-Modified"} {
			if value := response.Header.Get(name); value != "" {
				writer.Header().Set(name, value)
			}
		}
		writer.WriteHeader(response.StatusCode)
		if request.Method == http.MethodGet {
			buf := getStreamCopyBuffer()
			defer putStreamCopyBuffer(buf)
			_, _ = io.CopyBuffer(streamWriterOnly{writer}, streamReaderOnly{response.Body}, buf[:])
		}
		return
	}
	playlist := strings.Contains(contentType, "mpegurl") ||
		(strings.HasSuffix(strings.ToLower(finalURL.Path), ".m3u8") && !contentIsMP4)
	reader := bufio.NewReader(response.Body)
	if request.Method == http.MethodGet {
		peek, _ := reader.Peek(512)
		bodyIsPlaylist := strings.HasPrefix(strings.TrimSpace(strings.TrimPrefix(string(peek), "\ufeff")), "#EXTM3U")
		if bodyIsPlaylist {
			playlist = true
		} else if contentIsMP4 {
			playlist = false
		}
	}
	if playlist && request.Method == http.MethodHead {
		writer.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		writer.WriteHeader(http.StatusOK)
		return
	}
	if playlist && request.Method == http.MethodGet {
		body, err := io.ReadAll(io.LimitReader(reader, 4<<20+1))
		if err != nil || len(body) > 4<<20 {
			stream.nativeLogError(info, "playlist_read_failed", finalURL.String(), err, contentType)
			http.Error(writer, "播放列表过大或读取失败", http.StatusBadGateway)
			return
		}
		text := strings.TrimSpace(strings.TrimPrefix(string(body), "\ufeff"))
		if !strings.HasPrefix(text, "#EXTM3U") {
			stream.nativeLog(info, "playlist_invalid", finalURL.String(), "", 0, contentType)
			http.Error(writer, "播放列表无效", http.StatusBadGateway)
			return
		}
		rewritten, err := stream.nativeRewrite(parts[0], session, text, finalURL.String())
		if err != nil {
			stream.nativeLog(info, "playlist_rewrite", finalURL.String(), "kind="+nativePlaylistKind(text)+" error="+nativeStreamError(err), 0, contentType)
			http.Error(writer, err.Error(), http.StatusBadGateway)
			return
		}
		writer.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
		_, _ = io.WriteString(writer, session.lanPlaylist(request, rewritten))
		return
	}
	for _, name := range []string{"Content-Type", "Content-Length", "Content-Range", "Accept-Ranges", "ETag", "Last-Modified"} {
		if value := response.Header.Get(name); value != "" {
			writer.Header().Set(name, value)
		}
	}
	writer.WriteHeader(response.StatusCode)
	if request.Method == http.MethodGet {
		buf := getStreamCopyBuffer()
		defer putStreamCopyBuffer(buf)
		_, _ = io.CopyBuffer(streamWriterOnly{writer}, streamReaderOnly{reader}, buf[:])
	}
}
