package core

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"time"
)

func (d *Downloader) loadRankingCache() {
	cache := &d.rankings
	cache.pages, cache.pending = map[string]RankingPage{}, map[string]*rankingCall{}
	file, err := os.Open(filepath.Join(d.cfg.cacheDir, "rankings.json"))
	if err != nil {
		return
	}
	defer file.Close()
	body, err := io.ReadAll(io.LimitReader(file, (8<<20)+1))
	if err != nil || len(body) > 8<<20 {
		return
	}
	var pages map[string]RankingPage
	if json.Unmarshal(body, &pages) != nil {
		return
	}
	for key, page := range pages {
		board, valid := findRankingBoard(page.BoardID)
		age := time.Since(page.FetchedAt)
		if !valid || !nativeSourceAvailable(board.Source) || page.Page < 1 || page.Page > 500 ||
			key != page.BoardID+":"+strconv.Itoa(page.Page) || age < 0 || age >= 24*time.Hour || len(page.Items) > 100 {
			continue
		}
		// 剧集行校验站源归属；角色行（无 drama）校验名字非空；
		// 两者皆空的 null 行直接过滤隐藏，不整页作废。
		page.Items = validRankingItems(page.Items)
		valid = true
		for _, item := range page.Items {
			if item.Drama != nil && SourceFromDramaID(item.Drama.ID) != board.Source {
				valid = false
				break
			}
		}
		if valid && len(cache.pages) < 128 {
			cache.pages[key] = page
		}
	}
}

type rankingCacheSnapshot struct {
	version uint64
	pages   map[string]RankingPage
}

func (d *Downloader) snapshotRankingCacheLocked() rankingCacheSnapshot {
	if d.cfg.cacheDir == "" {
		return rankingCacheSnapshot{}
	}
	d.rankings.version++
	filtered := make(map[string]RankingPage, len(d.rankings.pages))
	for key, page := range d.rankings.pages {
		if d.rankings.incognito[key] {
			continue
		}
		if board, found := findRankingBoard(page.BoardID); found && d.isIncognito(board.Source) {
			continue
		}
		filtered[key] = page
	}
	return rankingCacheSnapshot{version: d.rankings.version, pages: filtered}
}

func (d *Downloader) writeRankingCacheSnapshot(snapshot rankingCacheSnapshot) {
	if d.cfg.cacheDir == "" || snapshot.pages == nil {
		return
	}
	d.rankings.writeMu.Lock()
	defer d.rankings.writeMu.Unlock()
	if snapshot.version <= d.rankings.writtenVersion {
		return
	}
	d.rankings.writtenVersion = snapshot.version
	body, err := json.Marshal(snapshot.pages)
	if err == nil && len(body) <= 8<<20 {
		_ = writeNativeCacheFile(filepath.Join(d.cfg.cacheDir, "rankings.json"), body)
	}
}

func (d *Downloader) writeRankingCacheLocked() {
	d.writeRankingCacheSnapshot(d.snapshotRankingCacheLocked())
}

// rankingResponseItem 原生榜单响应条目：metric 与 metricType 必须
// 一起透传，Dart 侧靠 metricType 做指标分色与预约行判定
// （isUpcoming），漏传会让分色全死、预约行误进详情。
type rankingResponseItem struct {
	Rank int `json:"rank"`
	// Drama/Character 二选一透传：角色行 drama 缺失（null），
	// Dart 侧按 character 渲染，不假造剧集。
	Drama      *LibraryDrama     `json:"drama,omitempty"`
	Character  *RankingCharacter `json:"character,omitempty"`
	Metric     string            `json:"metric,omitempty"`
	MetricType string            `json:"metricType,omitempty"`
}

func (engine *nativeEngine) nativeRanking(ctx context.Context, input nativeInput) (any, error) {
	board, found := findRankingBoard(input.Board)
	if !found || !nativeSourceAvailable(board.Source) {
		return nil, errNativeBuildSource
	}
	if input.Page < 1 || input.Page > 500 {
		return nil, errors.New("榜单页码无效")
	}
	page, err := engine.downloader.loadRankingPage(ctx, board, input.Page, input.Force)
	if err != nil {
		return nil, err
	}
	items := make([]rankingResponseItem, 0, len(page.Items))
	dramas := make([]LibraryDrama, 0, len(page.Items))
	normalized := make([]*LibraryDrama, len(page.Items))
	for i, row := range page.Items {
		if row.Drama != nil {
			drama := NativeNormalize(*row.Drama)
			normalized[i] = &drama
		}
	}
	engine.mu.Lock()
	for i := range normalized {
		if normalized[i] == nil {
			continue
		}
		if old, exists := engine.lookupDramaLocked(board.Source, normalized[i].ID); exists {
			merged := MergeNativeDrama(old, *normalized[i])
			normalized[i] = &merged
		}
	}
	engine.mu.Unlock()
	for i, row := range page.Items {
		items = append(items, rankingResponseItem{Rank: row.Rank, Drama: normalized[i], Character: row.Character, Metric: row.Metric, MetricType: row.MetricType})
		if normalized[i] != nil {
			dramas = append(dramas, *normalized[i])
		}
	}
	response := map[string]any{"boardId": page.BoardID, "page": page.Page, "items": items,
		"hasMore": page.HasMore, "totalPages": page.TotalPages,
		"boardName": page.BoardName, "groupName": page.GroupName,
		"updatedText": page.UpdatedText,
		"fetchedAt":   page.FetchedAt, "stale": page.Stale, "warning": page.Warning}
	if coverPaths := engine.covers.cachedPaths(dramas); len(coverPaths) > 0 {
		response["coverPaths"] = coverPaths
	}
	return response, nil
}
