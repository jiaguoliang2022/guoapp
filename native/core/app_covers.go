package core

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const nativeCoverMaxBytes = 20 << 20
const nativeCoverCacheBytes = 256 << 20
const nativeCoverCacheEntries = 2000
const nativeCoverMemoryBytes = 32 << 20
const nativeCoverMemoryEntries = 128
const nativeCoverTTL = 30 * 24 * time.Hour

type nativeCoverEntry struct {
	size      int64
	updatedAt time.Time
	usedAt    time.Time
	heic      bool
	heicKnown bool
}

type nativeCoverCall struct {
	done chan struct{}
	path string
	err  error
}

type nativeMemoryCover struct {
	data   []byte
	usedAt time.Time
}

type nativeMemoryCoverCall struct {
	done chan struct{}
	data []byte
	err  error
}

type nativeCoverCache struct {
	directory     string
	downloader    *Downloader
	mu            sync.RWMutex
	scanMu        sync.Mutex
	scanned       bool
	dirReady      bool
	entries       map[string]nativeCoverEntry
	pending       map[string]*nativeCoverCall
	memory        map[string]nativeMemoryCover
	memoryPending map[string]*nativeMemoryCoverCall
	memorySize    int64
	slots         chan struct{}
	repairSlots   chan struct{}
	repairs       map[string]*nativeCoverRepair
	size          int64
	limit         int64
	// entriesLimit/memoryLimit/memoryEntries 图片缓存分档预算
	// （Dart 按设备总内存下发，低内存盒子收紧）；默认历史档。
	entriesLimit  int
	memoryLimit   int64
	memoryEntries int
}

func (cache *nativeCoverCache) coverPath(key string, heic bool) string {
	if heic {
		return filepath.Join(cache.directory, key+".heic")
	}
	return filepath.Join(cache.directory, key+".img")
}

func newNativeCoverCache(directory string, downloader *Downloader) *nativeCoverCache {
	return &nativeCoverCache{
		directory: filepath.Join(directory, "covers-v1"), downloader: downloader,
		entries: map[string]nativeCoverEntry{}, pending: map[string]*nativeCoverCall{},
		memory: map[string]nativeMemoryCover{}, memoryPending: map[string]*nativeMemoryCoverCall{},
		slots: make(chan struct{}, 8), limit: nativeCoverCacheBytes,
		entriesLimit: nativeCoverCacheEntries,
		memoryLimit:  nativeCoverMemoryBytes, memoryEntries: nativeCoverMemoryEntries,
		repairSlots: make(chan struct{}, 2), repairs: map[string]*nativeCoverRepair{},
	}
}

func (cache *nativeCoverCache) scan() {
	cache.scanMu.Lock()
	defer cache.scanMu.Unlock()
	cache.mu.RLock()
	if cache.scanned {
		cache.mu.RUnlock()
		return
	}
	cache.mu.RUnlock()
	files, err := os.ReadDir(cache.directory)
	if err != nil {
		cache.mu.Lock()
		cache.scanned = true
		cache.mu.Unlock()
		return
	}
	hasV2 := false
	for _, file := range files {
		if file.Name() == ".v2" && !file.IsDir() {
			hasV2 = true
			break
		}
	}
	scanned := make(map[string]nativeCoverEntry, len(files))
	var legacyImgKeys []string
	for _, file := range files {
		name := file.Name()
		if name == ".v2" {
			continue
		}
		if strings.HasPrefix(name, ".decode-") && !file.IsDir() {
			if info, err := file.Info(); err == nil && time.Since(info.ModTime()) > time.Hour {
				_ = os.Remove(filepath.Join(cache.directory, name))
			}
			continue
		}
		if file.IsDir() {
			continue
		}
		heic := false
		key, valid := strings.CutSuffix(name, ".img")
		if !valid {
			key, valid = strings.CutSuffix(name, ".heic")
			heic = valid
		}
		if !valid || len(key) != 64 {
			continue
		}
		if _, err := hex.DecodeString(key); err != nil {
			continue
		}
		info, err := file.Info()
		if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > nativeCoverMaxBytes {
			continue
		}
		entry := nativeCoverEntry{
			size:      info.Size(),
			updatedAt: info.ModTime(),
			usedAt:    info.ModTime(),
			heic:      heic,
			heicKnown: heic || hasV2,
		}
		scanned[key] = entry
		if !entry.heicKnown {
			legacyImgKeys = append(legacyImgKeys, key)
		}
	}
	cache.mu.Lock()
	if !cache.scanned {
		cache.dirReady = true
		for key, entry := range scanned {
			if _, exists := cache.entries[key]; !exists {
				cache.entries[key] = entry
				cache.size += entry.size
			}
		}
		cache.scanned = true
	}
	evicted := cache.collectPruneLocked("")
	cache.mu.Unlock()
	cache.removeFiles(evicted)
	if !hasV2 {
		cache.migrateLegacyHEIC(legacyImgKeys)
	}
}

func (cache *nativeCoverCache) promoteLegacyHEIC(key, imgPath string) bool {
	heicPath := cache.coverPath(key, true)
	if os.Rename(imgPath, heicPath) == nil {
		return true
	}
	_, err := os.Stat(heicPath)
	return err == nil
}

func (cache *nativeCoverCache) migrateLegacyHEIC(keys []string) {
	for _, key := range keys {
		imgPath := cache.coverPath(key, false)
		heic, err := probeHEICFile(imgPath)
		if err != nil {
			continue
		}
		if heic && !cache.promoteLegacyHEIC(key, imgPath) {
			continue
		}
		cache.mu.Lock()
		if entry, exists := cache.entries[key]; exists && !entry.heicKnown {
			entry.heic = heic
			entry.heicKnown = true
			cache.entries[key] = entry
		}
		cache.mu.Unlock()
	}
	if file, err := os.OpenFile(filepath.Join(cache.directory, ".v2"), os.O_CREATE|os.O_WRONLY, 0600); err == nil {
		_ = file.Close()
	}
}

func probeHEICFile(filePath string) (bool, error) {
	file, err := os.Open(filePath)
	if err != nil {
		return false, err
	}
	var header [256]byte
	count, err := file.Read(header[:])
	_ = file.Close()
	if err != nil && !errors.Is(err, io.EOF) {
		return false, err
	}
	return isHEICImage(header[:count]), nil
}

func (cache *nativeCoverCache) isHEIC(key, filePath string) (bool, error) {
	cache.mu.RLock()
	if entry, found := cache.entries[key]; found && entry.heicKnown {
		heic := entry.heic
		cache.mu.RUnlock()
		return heic, nil
	}
	cache.mu.RUnlock()
	heic, err := probeHEICFile(filePath)
	if err != nil {
		return false, err
	}
	cache.mu.Lock()
	if entry, found := cache.entries[key]; found && (!heic || entry.heic) {
		entry.heic = heic
		entry.heicKnown = true
		cache.entries[key] = entry
	}
	cache.mu.Unlock()
	return heic, nil
}

// coverKeyDigest 是旧版封面缓存键（source+完整 URL+referer）：
// 签名 query 一变就未命中。新键见 coverKeyFor；旧键只作升级后
// 精确兜底，命中旧缓存不重下，过期/强制刷新时写新键自然迁移。
func coverKeyDigest(source, cover, referer string) string {
	hasher := sha256.New()
	_, _ = io.WriteString(hasher, source)
	var sep [1]byte
	_, _ = hasher.Write(sep[:])
	_, _ = io.WriteString(hasher, cover)
	_, _ = hasher.Write(sep[:])
	_, _ = io.WriteString(hasher, referer)
	var sum [sha256.Size]byte
	hasher.Sum(sum[:0])
	return hex.EncodeToString(sum[:])
}

// 封面缓存键（305 借鉴 Mnyyds/guoapp 小改，GPL-3.0 同源）：
// 键 = id 前缀(16 hex) + scheme://host/path 哈希(48 hex)，
// 去掉 query 签名，签名轮换仍命中；总长仍 64 hex，文件名与
// scan 口径不变。id 进键防同 path 不同剧误命中（不同剧同
// CDN 路径模板时靠 id 前缀区分）；查不到精确键时按 id 前缀
// 兜底同剧旧路径封面（CDN 换 host/path 不重下，TTL 内可能
// 暂显旧海报，强制刷新/过期后迁移新键）。无 id 时无法区分
// 同 path 不同图，退回旧键且不做前缀兜底。
const coverKeyIDPrefixLen = 16

func coverIDPrefix(source, id string) string {
	if id == "" {
		return ""
	}
	digest := sha256.Sum256([]byte("cover-id\x00" + source + "\x00" + id))
	return hex.EncodeToString(digest[:])[:coverKeyIDPrefixLen]
}

func coverKeyFor(source, id string, address *url.URL, cover, referer string) string {
	prefix := coverIDPrefix(source, id)
	if prefix == "" || address == nil {
		return coverKeyDigest(source, cover, referer)
	}
	path := address.EscapedPath()
	if path == "" {
		path = "/"
	}
	material := strings.ToLower(address.Scheme) + "://" +
		strings.ToLower(address.Host) + path
	digest := sha256.Sum256([]byte(material))
	return prefix + hex.EncodeToString(digest[:])[:64-coverKeyIDPrefixLen]
}

// bestCoverKeyLocked 在已持 cache.mu（读或写）时按
// 新键精确 → 旧键精确 → id 前缀兜底 的顺序挑可用条目：
// 只认 TTL 内条目，前缀兜底取同剧最新一张——新旧优先于
// HEIC 与否：此前已知非 HEIC 无条件压过更新的 HEIC，
// 站源换了新海报（HEIC）后列表仍直出旧海报且永不更新；
// HEIC 只在同龄时作 tie-break（列表直出 .img 不必再
// 探测）。全未命中返回新键，调用方据此走下载/落盘新键。
func (cache *nativeCoverCache) bestCoverKeyLocked(newKey, legacyKey, idPrefix string, now time.Time) string {
	fresh := func(entry nativeCoverEntry) bool {
		age := now.Sub(entry.updatedAt)
		return age >= 0 && age < nativeCoverTTL
	}
	if entry, found := cache.entries[newKey]; found && fresh(entry) {
		return newKey
	}
	if legacyKey != "" && legacyKey != newKey {
		if entry, found := cache.entries[legacyKey]; found && fresh(entry) {
			return legacyKey
		}
	}
	if idPrefix != "" {
		best := ""
		var bestEntry nativeCoverEntry
		for key, entry := range cache.entries {
			if !strings.HasPrefix(key, idPrefix) || !fresh(entry) {
				continue
			}
			if best == "" ||
				entry.updatedAt.After(bestEntry.updatedAt) ||
				entry.updatedAt.Equal(bestEntry.updatedAt) &&
					entry.heicKnown && !entry.heic &&
					!(bestEntry.heicKnown && !bestEntry.heic) {
				best, bestEntry = key, entry
			}
		}
		if best != "" {
			return best
		}
	}
	// 无 TTL 内条目：精确键有过期条目也返回它，loadAddress
	// 下载失败时还能拿过期封面兜底（cachedPaths 按 TTL 判
	// 未命中，不受影响）。
	if _, found := cache.entries[newKey]; found {
		return newKey
	}
	if legacyKey != "" && legacyKey != newKey {
		if _, found := cache.entries[legacyKey]; found {
			return legacyKey
		}
	}
	return newKey
}

func (cache *nativeCoverCache) coverKey(drama LibraryDrama) (string, string, string, bool) {
	if drama.Cover == "" {
		return "", "", "", false
	}
	cover := cache.downloader.repairCover(drama)
	address, err := url.Parse(cover)
	if err != nil || !ValidNativeCoverURL(address) {
		return "", "", "", false
	}
	source := canonicalProviderSource(drama.Source)
	if source == "" {
		source = SourceFromDramaID(drama.ID)
	}
	referer := nativeCoverReferer(cache.downloader, source, cover)
	return coverKeyFor(source, drama.ID, address, cover, referer), cover, referer, true
}

func (cache *nativeCoverCache) cachedPaths(dramas []LibraryDrama) map[string]string {
	if cache == nil || cache.downloader == nil || len(dramas) == 0 {
		return nil
	}
	now := time.Now()
	type coverCandidate struct {
		resultKey string
		cacheKey  string
		legacyKey string
		idPrefix  string
	}
	cache.mu.RLock()
	scanned := cache.scanned
	if scanned && len(cache.entries) == 0 {
		cache.mu.RUnlock()
		return nil
	}
	var repairOverrides map[string]string
	if len(cache.repairs) > 0 {
		for _, drama := range dramas {
			if drama.ID == "" {
				continue
			}
			if repair := cache.repairs[drama.ID]; repair != nil && repair.address != "" {
				if repairOverrides == nil {
					repairOverrides = make(map[string]string, 4)
				}
				repairOverrides[drama.ID] = repair.address
			}
		}
	}
	cache.mu.RUnlock()

	type sourceMeta struct {
		incognito bool
		refererFn CoverRefererProvider
		baseRef   string
	}
	var lastSource string
	var lastMeta sourceMeta
	var sourceCache map[string]sourceMeta
	lookupSource := func(source string) sourceMeta {
		if source == lastSource && lastSource != "" {
			return lastMeta
		}
		if sourceCache != nil {
			if meta, ok := sourceCache[source]; ok {
				lastSource, lastMeta = source, meta
				return meta
			}
		}
		meta := sourceMeta{incognito: cache.downloader.isIncognito(source)}
		if !meta.incognito {
			if p, ok := cache.downloader.provider(source); ok {
				if rp, ok := providerAs[CoverRefererProvider](p); ok {
					meta.refererFn = rp
				}
			}
			if meta.refererFn == nil {
				meta.baseRef = cache.downloader.providerBaseURL(source) + "/"
			}
		}
		if lastSource != "" {
			if sourceCache == nil {
				sourceCache = make(map[string]sourceMeta, 4)
				sourceCache[lastSource] = lastMeta
			}
			sourceCache[source] = meta
		}
		lastSource, lastMeta = source, meta
		return meta
	}

	candidates := make([]coverCandidate, 0, len(dramas))
	hasher := sha256.New()
	var sep [1]byte
	var sum [sha256.Size]byte
	for _, drama := range dramas {
		if drama.ID == "" || drama.Cover == "" {
			continue
		}
		source := canonicalProviderSource(drama.Source)
		if source == "" {
			source = SourceFromDramaID(drama.ID)
		}
		meta := lookupSource(source)
		if meta.incognito {
			continue
		}
		originalCover := drama.Cover
		if repairOverrides != nil {
			if repaired, ok := repairOverrides[drama.ID]; ok {
				drama.Cover = repaired
			}
		}
		cover := cache.downloader.repairCover(drama)
		address, err := url.Parse(cover)
		if err != nil || !ValidNativeCoverURL(address) {
			continue
		}
		referer := meta.baseRef
		if meta.refererFn != nil {
			referer = meta.refererFn.CoverReferer(cover)
		}
		hasher.Reset()
		_, _ = io.WriteString(hasher, source)
		_, _ = hasher.Write(sep[:])
		_, _ = io.WriteString(hasher, cover)
		_, _ = hasher.Write(sep[:])
		_, _ = io.WriteString(hasher, referer)
		hasher.Sum(sum[:0])
		candidates = append(candidates, coverCandidate{
			resultKey: drama.ID + "\x00" + originalCover,
			cacheKey:  coverKeyFor(source, drama.ID, address, cover, referer),
			legacyKey: hex.EncodeToString(sum[:]),
			idPrefix:  coverIDPrefix(source, drama.ID),
		})
	}
	if len(candidates) == 0 {
		return nil
	}

	var result map[string]string
	var needProbe []coverCandidate
	var needStat []coverCandidate
	dirPrefix := cache.directory + string(os.PathSeparator)

	cache.mu.RLock()
	scanned = cache.scanned
	for _, cand := range candidates {
		// 新键精确 → 旧键精确 → id 前缀兜底，解析成实际条目键
		// 后再走原有 TTL/HEIC 判定；未扫描完时条目表不全，
		// 解析不到先按新/旧键 stat 文件（见 needStat）。
		cand.cacheKey = cache.bestCoverKeyLocked(
			cand.cacheKey, cand.legacyKey, cand.idPrefix, now)
		entry, found := cache.entries[cand.cacheKey]
		if !found {
			if !scanned {
				needStat = append(needStat, cand)
			}
			continue
		}
		age := now.Sub(entry.updatedAt)
		if age < 0 || age >= nativeCoverTTL {
			continue
		}
		if !entry.heicKnown {
			needProbe = append(needProbe, cand)
			continue
		}
		if entry.heic {
			continue
		}
		if result == nil {
			result = make(map[string]string, min(len(candidates), 64))
		}
		result[cand.resultKey] = dirPrefix + cand.cacheKey + ".img"
	}
	cache.mu.RUnlock()

	if len(needProbe) > 0 || len(needStat) > 0 {
		type probedUpdate struct {
			key   string
			entry nativeCoverEntry
			drop  bool
		}
		updates := make([]probedUpdate, 0, len(needProbe)+len(needStat))
		for _, cand := range needProbe {
			filePath := dirPrefix + cand.cacheKey + ".img"
			heic, err := probeHEICFile(filePath)
			if err != nil {
				if _, heicErr := os.Stat(cache.coverPath(cand.cacheKey, true)); heicErr == nil {
					updates = append(updates, probedUpdate{
						key:   cand.cacheKey,
						entry: nativeCoverEntry{heic: true, heicKnown: true, usedAt: now},
					})
				} else {
					updates = append(updates, probedUpdate{key: cand.cacheKey, drop: true})
				}
				continue
			}
			if heic && !cache.promoteLegacyHEIC(cand.cacheKey, filePath) {
				continue
			}
			updates = append(updates, probedUpdate{
				key:   cand.cacheKey,
				entry: nativeCoverEntry{heic: heic, heicKnown: true, usedAt: now},
			})
			if !heic {
				if result == nil {
					result = make(map[string]string, 16)
				}
				result[cand.resultKey] = filePath
			}
		}
		for _, cand := range needStat {
			// 未扫描完：新键文件没有再 stat 旧键文件（升级后
			// 扫描完成前列表也不闪空）；id 前缀兜底要等扫描
			// 建好条目表，这里不扫目录。
			filePath := dirPrefix + cand.cacheKey + ".img"
			info, err := os.Stat(filePath)
			if (err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > nativeCoverMaxBytes) &&
				cand.legacyKey != "" && cand.legacyKey != cand.cacheKey {
				legacyPath := dirPrefix + cand.legacyKey + ".img"
				if legacyInfo, legacyErr := os.Stat(legacyPath); legacyErr == nil &&
					legacyInfo.Mode().IsRegular() && legacyInfo.Size() > 0 &&
					legacyInfo.Size() <= nativeCoverMaxBytes {
					cand.cacheKey, filePath, info, err =
						cand.legacyKey, legacyPath, legacyInfo, nil
				}
			}
			if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > nativeCoverMaxBytes {
				continue
			}
			age := now.Sub(info.ModTime())
			if age < 0 || age >= nativeCoverTTL {
				continue
			}
			heic, err := probeHEICFile(filePath)
			if err != nil {
				continue
			}
			if heic && !cache.promoteLegacyHEIC(cand.cacheKey, filePath) {
				continue
			}
			updates = append(updates, probedUpdate{
				key: cand.cacheKey,
				entry: nativeCoverEntry{
					size:      info.Size(),
					updatedAt: info.ModTime(),
					usedAt:    now,
					heic:      heic,
					heicKnown: true,
				},
			})
			if !heic {
				if result == nil {
					result = make(map[string]string, 16)
				}
				result[cand.resultKey] = filePath
			}
		}
		if len(updates) > 0 {
			cache.mu.Lock()
			for _, u := range updates {
				if u.drop {
					if current, still := cache.entries[u.key]; still && !current.heicKnown {
						delete(cache.entries, u.key)
						cache.size -= current.size
					}
					continue
				}
				if existing, exists := cache.entries[u.key]; exists {
					if !existing.heicKnown {
						existing.heic = u.entry.heic
						existing.heicKnown = true
						existing.usedAt = u.entry.usedAt
						cache.entries[u.key] = existing
					}
				} else if u.entry.size > 0 {
					cache.entries[u.key] = u.entry
					cache.size += u.entry.size
				}
			}
			cache.mu.Unlock()
		}
	}
	return result
}

func nativeCoverReferer(downloader *Downloader, source, address string) string {
	if p, ok := downloader.provider(source); ok {
		if referer, ok := providerAs[CoverRefererProvider](p); ok {
			return referer.CoverReferer(address)
		}
	}
	return downloader.providerBaseURL(source) + "/"
}

func ValidNativeCoverURL(address *url.URL) bool {
	return address != nil && (address.Scheme == "https" || address.Scheme == "http") && address.Hostname() != "" && address.User == nil
}

func (cache *nativeCoverCache) loadAddress(ctx context.Context, drama LibraryDrama, force bool) (string, string, error) {
	drama.coverHeaders = parseCoverSuffixHeaders(drama.Cover)
	drama.Cover = cache.downloader.repairCover(drama)
	address, err := url.Parse(drama.Cover)
	if err != nil || !ValidNativeCoverURL(address) {
		return "", "", errors.New("海报地址无效")
	}
	source := canonicalProviderSource(drama.Source)
	if source == "" {
		source = SourceFromDramaID(drama.ID)
	}
	referer := nativeCoverReferer(cache.downloader, source, drama.Cover)
	// key 是落盘新键；hitKey 是实际命中条目（新键精确/旧键
	// 精确/id 前缀兜底）。下载与 pending 一律用新键，命中
	// 旧键/兜底条目直接返回其文件，不重下、不改名。
	key := coverKeyFor(source, drama.ID, address, drama.Cover, referer)
	legacyKey := coverKeyDigest(source, drama.Cover, referer)
	cache.mu.RLock()
	hitKey := cache.bestCoverKeyLocked(
		key, legacyKey, coverIDPrefix(source, drama.ID), time.Now())
	entry, found := cache.entries[hitKey]
	scanned := cache.scanned
	cache.mu.RUnlock()
	fallback := ""
	if found {
		filePath := cache.coverPath(hitKey, entry.heic)
		if info, err := os.Stat(filePath); err == nil && info.Mode().IsRegular() && info.Size() == entry.size {
			now := time.Now()
			age := now.Sub(entry.updatedAt)
			cache.mu.Lock()
			if current, still := cache.entries[hitKey]; still {
				current.usedAt = now
				cache.entries[hitKey] = current
			}
			cache.mu.Unlock()
			if !force && age >= 0 && age < nativeCoverTTL {
				return filePath, hitKey, nil
			}
			if !force {
				fallback = filePath
			}
		} else {
			cache.mu.Lock()
			if current, still := cache.entries[hitKey]; still {
				delete(cache.entries, hitKey)
				cache.size -= current.size
			}
			cache.mu.Unlock()
		}
	} else if !scanned {
		statKeys := [2]string{key, legacyKey}
	statLoop:
		for _, statKey := range statKeys {
			if statKey == "" {
				continue
			}
			for _, candidateHEIC := range [2]bool{false, true} {
				filePath := cache.coverPath(statKey, candidateHEIC)
				info, err := os.Stat(filePath)
				if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > nativeCoverMaxBytes {
					continue
				}
				now := time.Now()
				age := now.Sub(info.ModTime())
				cache.mu.Lock()
				if _, exists := cache.entries[statKey]; !exists {
					cache.entries[statKey] = nativeCoverEntry{
						size:      info.Size(),
						updatedAt: info.ModTime(),
						usedAt:    now,
						heic:      candidateHEIC,
						heicKnown: candidateHEIC,
					}
					cache.size += info.Size()
				}
				cache.mu.Unlock()
				if !force && age >= 0 && age < nativeCoverTTL {
					return filePath, statKey, nil
				}
				if !force {
					fallback = filePath
				}
				break statLoop
			}
			if statKey == legacyKey {
				break
			}
		}
	}
	cache.mu.Lock()
	call := cache.pending[key]
	if call == nil {
		if len(cache.pending) >= 256 {
			cache.mu.Unlock()
			return "", "", errors.New("海报正在加载，请稍后重试")
		}
		call = &nativeCoverCall{done: make(chan struct{})}
		cache.pending[key] = call
		safeGo("cover-fetch", func() {
			// panic 不清理 pending 会毒化同封面 singleflight：
			// 后续请求全加入死 call 等满超时，pending 涨满
			// 256 后所有封面都报“正在加载”。
			defer func() {
				if recovered := recover(); recovered != nil {
					cache.mu.Lock()
					if cache.pending[key] == call {
						delete(cache.pending, key)
						call.err = fmt.Errorf("海报加载异常：%v", recovered)
						close(call.done)
					}
					cache.mu.Unlock()
					panic(recovered)
				}
			}()
			cache.fetch(key, source, drama, referer, fallback, call)
		})
	}
	cache.mu.Unlock()
	select {
	case <-ctx.Done():
		return "", "", ctx.Err()
	case <-call.done:
		return call.path, key, call.err
	}
}

func (cache *nativeCoverCache) writeCoverFile(filePath string, data []byte) error {
	cache.mu.Lock()
	ready := cache.dirReady
	cache.mu.Unlock()
	if !ready {
		if err := os.MkdirAll(cache.directory, 0700); err != nil {
			return err
		}
		cache.mu.Lock()
		cache.dirReady = true
		cache.mu.Unlock()
	}
	temporary, err := os.CreateTemp(cache.directory, ".cover-write-*")
	if err != nil {
		if mkErr := os.MkdirAll(cache.directory, 0700); mkErr != nil {
			return mkErr
		}
		temporary, err = os.CreateTemp(cache.directory, ".cover-write-*")
		if err != nil {
			return err
		}
	}
	tempName := temporary.Name()
	_, writeErr := temporary.Write(data)
	closeErr := temporary.Close()
	if writeErr != nil {
		_ = os.Remove(tempName)
		return writeErr
	}
	if closeErr != nil {
		_ = os.Remove(tempName)
		return closeErr
	}
	if err := os.Rename(tempName, filePath); err != nil {
		_ = os.Remove(tempName)
		return err
	}
	return nil
}

func (cache *nativeCoverCache) fetch(key, source string, drama LibraryDrama, referer, fallback string, call *nativeCoverCall) {
	ctx, cancel := context.WithTimeout(withProxySource(context.Background(), source), 25*time.Second)
	defer cancel()
	var data []byte
	var err error
	select {
	case cache.slots <- struct{}{}:
		// defer 释放：download panic 时槽位不还，8 次后封面全堵死。
		func() {
			defer func() { <-cache.slots }()
			data, err = cache.download(ctx, source, drama.Cover, referer, drama.coverHeaders)
		}()
	case <-ctx.Done():
		err = ctx.Err()
	}
	var filePath string
	heic := false
	if err == nil {
		heic = isHEICImage(data)
		filePath = cache.coverPath(key, heic)
		err = cache.writeCoverFile(filePath, data)
	}
	if err != nil && fallback != "" {
		if _, statErr := os.Stat(fallback); statErr == nil {
			call.path, err = fallback, nil
		}
	}
	var evicted []string
	var oldAltPath string
	// defer Unlock：持锁段 panic 时先解锁，启动处 pending
	// 清理包装才能加锁收尾，不自死锁。
	func() {
		cache.mu.Lock()
		defer cache.mu.Unlock()
		if err == nil && call.path == "" {
			if prev, exists := cache.entries[key]; exists {
				cache.size -= prev.size
				if prev.heic != heic {
					oldAltPath = cache.coverPath(key, prev.heic)
				}
			}
			now := time.Now()
			cache.entries[key] = nativeCoverEntry{
				size:      int64(len(data)),
				updatedAt: now,
				usedAt:    now,
				heic:      heic,
				heicKnown: true,
			}
			cache.size += int64(len(data))
			evicted = cache.collectPruneLocked(key)
			call.path = filePath
		}
		call.err = err
		delete(cache.pending, key)
		close(call.done)
	}()
	if oldAltPath != "" {
		_ = os.Remove(oldAltPath)
	}
	cache.removeFiles(evicted)
	if err != nil {
		cache.downloader.recordDiagnostic(diagnosticEvent{Event: "cover_failed", Source: source, DramaID: drama.ID, Message: err.Error()})
	}
}

func (cache *nativeCoverCache) download(ctx context.Context, source, address, referer string, suffixHeaders map[string]string) ([]byte, error) {
	// 311 Referer 三级重试：站源 Referer → 图片源站 → 无 Referer，
	// 防盗链站常只认其中一种；成功即停。
	tiers := []string{}
	// @后缀 Referer 是站源明确给的防盗链头，最优先。
	if suffix := suffixHeaders["Referer"]; strings.HasPrefix(suffix, "http://") || strings.HasPrefix(suffix, "https://") {
		tiers = append(tiers, suffix)
	}
	if (strings.HasPrefix(referer, "http://") || strings.HasPrefix(referer, "https://")) && referer != suffixHeaders["Referer"] {
		tiers = append(tiers, referer)
	}
	if parsed, err := url.Parse(address); err == nil && parsed.Host != "" {
		origin := parsed.Scheme + "://" + parsed.Host + "/"
		if origin != referer {
			tiers = append(tiers, origin)
		}
	}
	tiers = append(tiers, "")
	var lastErr error
	for _, tier := range tiers {
		data, err := cache.downloadWithReferer(ctx, source, address, tier, suffixHeaders)
		if err == nil {
			return data, nil
		}
		lastErr = err
		if ctx.Err() != nil {
			break
		}
	}
	return nil, lastErr
}

func (cache *nativeCoverCache) downloadWithReferer(ctx context.Context, source, address, referer string, suffixHeaders map[string]string) ([]byte, error) {
	request, err := http.NewRequestWithContext(context.WithValue(ctx, nativeCoverNetworkKey{}, true), http.MethodGet, address, nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("User-Agent", UserAgent)
	for _, key := range []string{"User-Agent", "Cookie", "Origin"} {
		if value := suffixHeaders[key]; value != "" {
			request.Header.Set(key, value)
		}
	}
	if referer != "" {
		request.Header.Set("Referer", referer)
	}
	request.Header.Set("Accept", "image/webp,image/jpeg,image/png,image/gif,*/*;q=0.5")
	request.Header.Set("Sec-Fetch-Mode", "no-cors")
	request.Header.Set("Sec-Fetch-Dest", "image")
	client := *cache.downloader.client
	client.CheckRedirect = func(request *http.Request, via []*http.Request) error {
		if len(via) >= 5 || !ValidNativeCoverURL(request.URL) {
			return errors.New("海报重定向地址无效")
		}
		if referer != "" {
			request.Header.Set("Referer", referer)
		}
		return nil
	}
	response, err := client.Do(request)
	if err != nil {
		if shouldResetOnTransportError(ctx, err) {
			cache.downloader.resetClientConnections(cache.downloader.client)
		}
		return nil, err
	}
	if response.StatusCode != http.StatusOK {
		response.Body.Close()
		return nil, fmt.Errorf("海报请求失败：HTTP %d", response.StatusCode)
	}
	if response.ContentLength > nativeCoverMaxBytes {
		response.Body.Close()
		return nil, errors.New("海报文件过大")
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, nativeCoverMaxBytes+1))
	response.Body.Close()
	if err != nil {
		return nil, err
	}
	if len(data) > nativeCoverMaxBytes {
		return nil, errors.New("海报文件过大")
	}
	if nativeIsCoverImage(data) {
		return data, nil
	}
	decrypts, decryptErr := cache.coverDecryptRules(ctx, source, address)
	data = nativeDecodeCoverWith(data, decrypts)
	if !nativeIsCoverImage(data) {
		if decryptErr != nil {
			return nil, decryptErr
		}
		return nil, errors.New("站源未返回有效海报")
	}
	return data, nil
}

func (cache *nativeCoverCache) coverDecryptRules(ctx context.Context, source, address string) ([]CoverDecrypt, error) {
	if cache.downloader == nil || source == "" {
		return nil, nil
	}
	provider, ok := cache.downloader.provider(source)
	if !ok {
		return nil, nil
	}
	decryptor, ok := providerAs[CoverDecryptProvider](provider)
	if !ok {
		return nil, nil
	}
	return decryptor.CoverDecrypt(ctx, address)
}

func nativeDecodeCover(data []byte) []byte {
	return nativeDecodeCoverWith(data, nil)
}

func nativeDecodeCoverWith(data []byte, decrypts []CoverDecrypt) []byte {
	if nativeIsCoverImage(data) {
		return data
	}
	for index := range decrypts {
		if image, ok := nativeDecodeDeclaredCover(data, &decrypts[index]); ok {
			return image
		}
	}
	if image, ok := nativeDecodeSingleByteXORCover(data); ok {
		return image
	}
	return data
}

func nativeDecodeDeclaredCover(data []byte, decrypt *CoverDecrypt) ([]byte, bool) {
	if decrypt == nil || len(data) == 0 {
		return nil, false
	}
	rule := decrypt
	if (rule.Type == "aes-cbc" || rule.Type == "aes-ecb") && rule.block == nil ||
		(rule.Type == "xor" || rule.Type == "text-xor") && len(rule.keyBytes) == 0 {
		local := *rule
		if err := prepareCoverDecrypt(&local); err != nil {
			return nil, false
		}
		rule = &local
	}
	switch rule.Type {
	case "aes-cbc":
		return nativeDecodeDeclaredAESCBC(data, rule)
	case "aes-ecb":
		return nativeDecodeDeclaredAESECB(data, rule)
	case "xor":
		return nativeDecodeDeclaredXOR(data, rule)
	case "text-xor":
		return nativeDecodeDeclaredTextXOR(data, rule)
	default:
		return nil, false
	}
}

func nativeDecodeDeclaredAESCBC(data []byte, decrypt *CoverDecrypt) ([]byte, bool) {
	if decrypt.block == nil || len(decrypt.ivBytes) != aes.BlockSize {
		return nil, false
	}
	encrypted := data
	if bytes.HasPrefix(encrypted, []byte("Salted__")) && len(encrypted) > 16 {
		encrypted = encrypted[16:]
	}
	if len(encrypted) == 0 {
		return nil, false
	}
	if decrypt.Padding == "none" && len(encrypted)%aes.BlockSize != 0 {
		return nil, false
	}
	aligned := (len(encrypted) + aes.BlockSize - 1) / aes.BlockSize * aes.BlockSize
	var probeBuf [256]byte
	probeAligned := min(aligned, len(probeBuf))
	probeSrc := min(len(encrypted), probeAligned)
	copy(probeBuf[:probeSrc], encrypted[:probeSrc])
	cipher.NewCBCDecrypter(decrypt.block, decrypt.ivBytes).CryptBlocks(probeBuf[:probeAligned], probeBuf[:probeAligned])
	probeSlice := probeBuf[:probeSrc]
	if len(encrypted) <= len(probeBuf) {
		if decrypt.Padding != "none" {
			if unpadded, err := Pkcs7Unpad(probeSlice, aes.BlockSize); err == nil {
				probeSlice = unpadded
			}
		}
		if nativeIsCoverImage(probeSlice) {
			return append([]byte(nil), probeSlice...), true
		}
		return nil, false
	}
	if !nativeIsCoverImage(probeSlice) {
		return nil, false
	}
	plain := make([]byte, aligned)
	copy(plain[:probeAligned], probeBuf[:probeAligned])
	copy(plain[probeAligned:], encrypted[probeAligned:])
	cipher.NewCBCDecrypter(decrypt.block, encrypted[probeAligned-aes.BlockSize:probeAligned]).CryptBlocks(plain[probeAligned:], plain[probeAligned:])
	plain = plain[:len(encrypted)]
	if decrypt.Padding != "none" {
		if unpadded, err := Pkcs7Unpad(plain, aes.BlockSize); err == nil {
			plain = unpadded
		}
	}
	if !nativeIsCoverImage(plain) {
		return nil, false
	}
	return plain, true
}

func nativeDecodeDeclaredAESECB(data []byte, decrypt *CoverDecrypt) ([]byte, bool) {
	if decrypt.block == nil || len(data) == 0 || len(data)%aes.BlockSize != 0 {
		return nil, false
	}
	var probeBuf [256]byte
	probeLen := min(len(probeBuf), len(data))
	for offset := 0; offset < probeLen; offset += aes.BlockSize {
		decrypt.block.Decrypt(probeBuf[offset:offset+aes.BlockSize], data[offset:offset+aes.BlockSize])
	}
	if len(data) == probeLen {
		probeSlice := probeBuf[:probeLen]
		if decrypt.Padding == "pkcs7" {
			if unpadded, err := Pkcs7Unpad(probeSlice, aes.BlockSize); err == nil {
				probeSlice = unpadded
			}
		}
		if nativeIsCoverImage(probeSlice) {
			return append([]byte(nil), probeSlice...), true
		}
		return nil, false
	}
	if !nativeIsCoverImage(probeBuf[:probeLen]) {
		return nil, false
	}
	plain := make([]byte, len(data))
	copy(plain[:probeLen], probeBuf[:probeLen])
	for offset := probeLen; offset < len(data); offset += aes.BlockSize {
		decrypt.block.Decrypt(plain[offset:offset+aes.BlockSize], data[offset:offset+aes.BlockSize])
	}
	if decrypt.Padding == "pkcs7" {
		if unpadded, err := Pkcs7Unpad(plain, aes.BlockSize); err == nil {
			plain = unpadded
		}
	}
	if !nativeIsCoverImage(plain) {
		return nil, false
	}
	return plain, true
}

func nativeDecodeDeclaredXOR(data []byte, decrypt *CoverDecrypt) ([]byte, bool) {
	key := decrypt.keyBytes
	if len(key) == 0 || len(data) == 0 {
		return nil, false
	}
	xorTotal := len(data)
	if decrypt.Limit > 0 {
		xorTotal = min(xorTotal, decrypt.Limit)
	}
	var probeBuf [256]byte
	probeLen := min(len(probeBuf), len(data))
	probeXOR := min(probeLen, xorTotal)
	for index := 0; index < probeXOR; index++ {
		probeBuf[index] = data[index] ^ key[index%len(key)]
	}
	if probeXOR < probeLen {
		copy(probeBuf[probeXOR:probeLen], data[probeXOR:probeLen])
	}
	if !nativeIsCoverImage(probeBuf[:probeLen]) {
		return nil, false
	}
	if len(data) == probeLen {
		return append([]byte(nil), probeBuf[:probeLen]...), true
	}
	plain := make([]byte, len(data))
	copy(plain[:probeLen], probeBuf[:probeLen])
	for index := probeLen; index < xorTotal; index++ {
		plain[index] = data[index] ^ key[index%len(key)]
	}
	tailStart := max(probeLen, xorTotal)
	if tailStart < len(data) {
		copy(plain[tailStart:], data[tailStart:])
	}
	return plain, true
}

func nativeDecodeDeclaredTextXOR(data []byte, decrypt *CoverDecrypt) ([]byte, bool) {
	if len(data) < 16 || len(decrypt.keyBytes) != 1 {
		return nil, false
	}
	mask := decrypt.keyBytes[0]
	for index, char := range []byte("data:") {
		if data[index]^mask != char {
			return nil, false
		}
	}
	limit := decrypt.Limit
	if limit <= 0 {
		limit = coverDecryptDefaultText
	}
	decoded := append([]byte(nil), data...)
	for index := 0; index < min(limit, len(decoded)); index++ {
		decoded[index] ^= mask
	}
	text := string(decoded)
	comma := strings.IndexByte(text, ',')
	if comma < 0 {
		return nil, false
	}
	header := strings.ToLower(text[:comma])
	if !strings.HasPrefix(header, "data:image/") || !strings.HasSuffix(header, ";base64") {
		return nil, false
	}
	payload := strings.Map(func(char rune) rune {
		switch char {
		case ' ', '\t', '\r', '\n':
			return -1
		}
		return char
	}, text[comma+1:])
	image, err := base64.StdEncoding.DecodeString(payload)
	if err != nil {
		image, err = base64.RawStdEncoding.DecodeString(payload)
	}
	if err != nil || !nativeIsCoverImage(image) {
		return nil, false
	}
	return image, true
}

func nativeDecodeSingleByteXORCover(data []byte) ([]byte, bool) {
	if len(data) <= 16 {
		return nil, false
	}
	key := data[0]
	payload := data[1:]
	var header [256]byte
	probeLen := min(len(header), len(payload))
	for index := 0; index < probeLen; index++ {
		header[index] = payload[index] ^ key
	}
	if !nativeIsCoverImage(header[:probeLen]) {
		return nil, false
	}
	plain := make([]byte, len(payload))
	copy(plain, header[:probeLen])
	for index := probeLen; index < len(payload); index++ {
		plain[index] = payload[index] ^ key
	}
	return plain, true
}

func nativeIsCoverImage(data []byte) bool {
	if isHEICImage(data) {
		return true
	}
	if bytes.HasPrefix(data, []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}) ||
		bytes.HasPrefix(data, []byte{0xff, 0xd8, 0xff}) || bytes.HasPrefix(data, []byte("GIF87a")) || bytes.HasPrefix(data, []byte("GIF89a")) {
		return true
	}
	if len(data) >= 12 && string(data[:4]) == "RIFF" && string(data[8:12]) == "WEBP" {
		return true
	}
	if len(data) >= 16 && string(data[4:8]) == "ftyp" {
		switch string(data[8:12]) {
		case "avif", "avis", "heic", "heix", "hevc", "hevx", "mif1":
			return true
		}
	}
	return false
}

func (cache *nativeCoverCache) collectPruneLocked(keep string) []string {
	entriesLimit := cache.entriesLimit
	if entriesLimit <= 0 {
		entriesLimit = nativeCoverCacheEntries
	}
	if cache.size <= cache.limit && len(cache.entries) <= entriesLimit {
		return nil
	}
	targetBytes := cache.limit * 9 / 10
	targetEntries := entriesLimit * 9 / 10
	keys := make([]string, 0, len(cache.entries))
	for key := range cache.entries {
		if key != keep {
			keys = append(keys, key)
		}
	}
	sort.Slice(keys, func(i, j int) bool { return cache.entries[keys[i]].usedAt.Before(cache.entries[keys[j]].usedAt) })
	var evicted []string
	for _, key := range keys {
		if cache.size <= targetBytes && len(cache.entries) <= targetEntries {
			break
		}
		entry := cache.entries[key]
		cache.size -= entry.size
		delete(cache.entries, key)
		evicted = append(evicted, cache.coverPath(key, entry.heic))
	}
	return evicted
}

func (cache *nativeCoverCache) removeFiles(paths []string) {
	for _, filePath := range paths {
		_ = os.Remove(filePath)
	}
}

func (cache *nativeCoverCache) clearMemory() {
	cache.mu.Lock()
	defer cache.mu.Unlock()
	cache.memory = map[string]nativeMemoryCover{}
	cache.memorySize = 0
}

func (cache *nativeCoverCache) loadAddressMemory(ctx context.Context, drama LibraryDrama, force bool) ([]byte, error) {
	drama.coverHeaders = parseCoverSuffixHeaders(drama.Cover)
	drama.Cover = cache.downloader.repairCover(drama)
	address, err := url.Parse(drama.Cover)
	if err != nil || !ValidNativeCoverURL(address) {
		return nil, errors.New("海报地址无效")
	}
	source := canonicalProviderSource(drama.Source)
	if source == "" {
		source = SourceFromDramaID(drama.ID)
	}
	referer := nativeCoverReferer(cache.downloader, source, drama.Cover)
	// 内存封面与磁盘同键口径：去 query 签名，精确未命中按
	// id 前缀兜底同剧旧路径（内存无旧键存量，不查旧键）。
	key := coverKeyFor(source, drama.ID, address, drama.Cover, referer)
	idPrefix := coverIDPrefix(source, drama.ID)
	cache.mu.Lock()
	if !force {
		if entry, found := cache.memory[key]; found {
			entry.usedAt = time.Now()
			cache.memory[key] = entry
			cache.mu.Unlock()
			return entry.data, nil
		}
		if idPrefix != "" {
			bestKey := ""
			var bestEntry nativeMemoryCover
			for candidateKey, entry := range cache.memory {
				if strings.HasPrefix(candidateKey, idPrefix) &&
					(bestKey == "" || entry.usedAt.After(bestEntry.usedAt)) {
					bestKey, bestEntry = candidateKey, entry
				}
			}
			if bestKey != "" {
				bestEntry.usedAt = time.Now()
				cache.memory[bestKey] = bestEntry
				cache.mu.Unlock()
				return bestEntry.data, nil
			}
		}
	}
	call := cache.memoryPending[key]
	if call == nil {
		if len(cache.memoryPending) >= 256 {
			cache.mu.Unlock()
			return nil, errors.New("海报正在加载，请稍后重试")
		}
		call = &nativeMemoryCoverCall{done: make(chan struct{})}
		cache.memoryPending[key] = call
		safeGo("cover-fetch-memory", func() {
			defer func() {
				if recovered := recover(); recovered != nil {
					cache.mu.Lock()
					if cache.memoryPending[key] == call {
						delete(cache.memoryPending, key)
						call.err = fmt.Errorf("海报加载异常：%v", recovered)
						close(call.done)
					}
					cache.mu.Unlock()
					panic(recovered)
				}
			}()
			cache.fetchMemory(key, source, drama, referer, call)
		})
	}
	cache.mu.Unlock()
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-call.done:
		return call.data, call.err
	}
}

func (cache *nativeCoverCache) fetchMemory(key, source string, drama LibraryDrama, referer string, call *nativeMemoryCoverCall) {
	ctx, cancel := context.WithTimeout(withProxySource(context.Background(), source), 25*time.Second)
	defer cancel()
	var data []byte
	var err error
	select {
	case cache.slots <- struct{}{}:
		// defer 释放：download panic 时槽位不还，8 次后封面全堵死。
		func() {
			defer func() { <-cache.slots }()
			data, err = cache.download(ctx, source, drama.Cover, referer, drama.coverHeaders)
		}()
	case <-ctx.Done():
		err = ctx.Err()
	}
	cache.mu.Lock()
	defer cache.mu.Unlock()
	if err == nil && int64(len(data)) <= cache.memoryLimitBytes() {
		cache.memorySize -= int64(len(cache.memory[key].data))
		cache.memory[key] = nativeMemoryCover{data: data, usedAt: time.Now()}
		cache.memorySize += int64(len(data))
		cache.pruneMemory(key)
	}
	call.data, call.err = data, err
	delete(cache.memoryPending, key)
	close(call.done)
}

func (cache *nativeCoverCache) memoryLimitBytes() int64 {
	if cache.memoryLimit > 0 {
		return cache.memoryLimit
	}
	return nativeCoverMemoryBytes
}

func (cache *nativeCoverCache) pruneMemory(keep string) {
	memoryLimit := cache.memoryLimitBytes()
	memoryEntries := cache.memoryEntries
	if memoryEntries <= 0 {
		memoryEntries = nativeCoverMemoryEntries
	}
	if cache.memorySize <= memoryLimit && len(cache.memory) <= memoryEntries {
		return
	}
	targetBytes := memoryLimit * 9 / 10
	targetEntries := memoryEntries * 9 / 10
	keys := make([]string, 0, len(cache.memory))
	for key := range cache.memory {
		if key != keep {
			keys = append(keys, key)
		}
	}
	sort.Slice(keys, func(i, j int) bool { return cache.memory[keys[i]].usedAt.Before(cache.memory[keys[j]].usedAt) })
	for _, key := range keys {
		if cache.memorySize <= targetBytes && len(cache.memory) <= targetEntries {
			break
		}
		cache.memorySize -= int64(len(cache.memory[key].data))
		delete(cache.memory, key)
	}
}

// applyBudget 应用图片缓存分档预算并立即按新预算淘汰超额
// 磁盘/内存封面（低内存盒子启动后不留旧档大缓存）。数值
// 钳制在合理区间，异常下发不把缓存清零或放任无界。
func (cache *nativeCoverCache) applyBudget(diskBytes int64, diskEntries int, memoryBytes int64, memoryEntries int) {
	clampBytes := func(value, fallback, min, max int64) int64 {
		if value <= 0 {
			return fallback
		}
		if value < min {
			return min
		}
		if value > max {
			return max
		}
		return value
	}
	clampEntries := func(value, fallback, min, max int) int {
		if value <= 0 {
			return fallback
		}
		if value < min {
			return min
		}
		if value > max {
			return max
		}
		return value
	}
	cache.mu.Lock()
	cache.limit = clampBytes(diskBytes, nativeCoverCacheBytes, 16<<20, 1<<30)
	cache.entriesLimit = clampEntries(diskEntries, nativeCoverCacheEntries, 100, 10000)
	cache.memoryLimit = clampBytes(memoryBytes, nativeCoverMemoryBytes, 2<<20, 256<<20)
	cache.memoryEntries = clampEntries(memoryEntries, nativeCoverMemoryEntries, 16, 2000)
	evicted := cache.collectPruneLocked("")
	cache.pruneMemory("")
	cache.mu.Unlock()
	cache.removeFiles(evicted)
}
