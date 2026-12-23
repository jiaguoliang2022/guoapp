package core

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"sync"
	"time"
)

const rankingCacheTTL = 5 * time.Minute

type RankingBoard struct {
	ID          string `json:"id"`
	Source      string `json:"source"`
	Name        string `json:"name"`
	Description string `json:"description"`
	// Group/GroupName 两级分组（内容组 -> 榜单），无分组的站源为空；
	// omitempty 兼容旧缓存与未声明分组的模块。
	Group       string `json:"group,omitempty"`
	GroupName   string `json:"groupName,omitempty"`
	Path        string `json:"-"`
	UpstreamKey string `json:"-"`
}

// RankingCharacter 角色榜行（如红果角色星光榜 ugc_user_data）：
// 角色不是剧集，不假造 Drama；Drama 与 Character 二选一，
// 两者皆空的行在入缓存/响应前过滤隐藏。
type RankingCharacter struct {
	ID      string `json:"id,omitempty"`
	Name    string `json:"name"`
	Avatar  string `json:"avatar,omitempty"`
	ActorID string `json:"actorId,omitempty"`
	// Dynamic 动态文案原文（如「2小时前发布：…」），缺失为空。
	Dynamic string   `json:"dynamic,omitempty"`
	Tags    []string `json:"tags,omitempty"`
}

type RankingItem struct {
	Rank int `json:"rank"`
	// Drama 剧集行；角色行此字段缺失（null），不假造。
	Drama     *Drama            `json:"drama,omitempty"`
	Character *RankingCharacter `json:"character,omitempty"`
	Metric    string            `json:"metric,omitempty"`
	// MetricType 指标口径（heat/score/expect/share/collect/like/
	// starlight 等），模块返回透传；旧缓存无此字段，omitempty 兼容。
	MetricType string `json:"metricType,omitempty"`
}

type RankingPage struct {
	BoardID    string        `json:"boardId"`
	Page       int           `json:"page"`
	Items      []RankingItem `json:"items"`
	HasMore    bool          `json:"hasMore"`
	TotalPages int           `json:"totalPages,omitempty"`
	// BoardName/GroupName 接口原文榜名/组名（模块 selector
	// show_name 等），为空时应用回退 manifest 声明，不自造。
	BoardName   string    `json:"boardName,omitempty"`
	GroupName   string    `json:"groupName,omitempty"`
	UpdatedText string    `json:"updatedText,omitempty"`
	FetchedAt   time.Time `json:"fetchedAt"`
	Stale       bool      `json:"stale,omitempty"`
	Warning     string    `json:"warning,omitempty"`
}

type rankingCall struct {
	done chan struct{}
	page RankingPage
	err  error
}

type rankingCache struct {
	mu             sync.Mutex
	writeMu        sync.Mutex
	version        uint64
	writtenVersion uint64
	pages          map[string]RankingPage
	pending        map[string]*rankingCall
	incognito      map[string]bool
}

func allRankingBoards() []RankingBoard {
	var boards []RankingBoard
	for _, descriptor := range registeredDescriptors() {
		boards = append(boards, descriptor.Rankings...)
	}
	return boards
}

func findRankingBoard(id string) (RankingBoard, bool) {
	for _, board := range allRankingBoards() {
		if board.ID == id {
			return board, true
		}
	}
	return RankingBoard{}, false
}

func cloneRankingPage(page RankingPage) RankingPage {
	page.Items = append([]RankingItem{}, page.Items...)
	return page
}

// validRankingItems 过滤空行：drama 与 character 皆空、或角色
// 无名字的行隐藏，不进缓存也不下发（null 行不假造剧集）。
func validRankingItems(items []RankingItem) []RankingItem {
	kept := make([]RankingItem, 0, len(items))
	for _, item := range items {
		if item.Rank < 1 {
			continue
		}
		if item.Drama == nil &&
			(item.Character == nil || strings.TrimSpace(item.Character.Name) == "") {
			continue
		}
		kept = append(kept, item)
	}
	return kept
}

func (d *Downloader) loadRankingPage(ctx context.Context, board RankingBoard, page int, refresh bool) (RankingPage, error) {
	key := board.ID + ":" + strconv.Itoa(page)
	cache := &d.rankings
	cache.mu.Lock()
	if cache.pages == nil {
		cache.pages = map[string]RankingPage{}
		cache.pending = map[string]*rankingCall{}
	}
	cached, exists := cache.pages[key]
	if exists && !refresh && time.Since(cached.FetchedAt) >= 0 && time.Since(cached.FetchedAt) < rankingCacheTTL {
		cache.mu.Unlock()
		return cloneRankingPage(cached), nil
	}
	if pending := cache.pending[key]; pending != nil {
		cache.mu.Unlock()
		select {
		case <-ctx.Done():
			return RankingPage{}, ctx.Err()
		case <-pending.done:
			if (errors.Is(pending.err, context.Canceled) || errors.Is(pending.err, context.DeadlineExceeded)) && ctx.Err() == nil {
				return d.loadRankingPage(ctx, board, page, refresh)
			}
			return cloneRankingPage(pending.page), pending.err
		}
	}
	pending := &rankingCall{done: make(chan struct{})}
	cache.pending[key] = pending
	cache.mu.Unlock()

	result, err := d.fetchRankingPage(ctx, board, page)
	if err == nil {
		result.Items = validRankingItems(result.Items)
		result.BoardName = trimRankingName(result.BoardName)
		result.GroupName = trimRankingName(result.GroupName)
		result.UpdatedText = trimRankingText(result.UpdatedText)
	}
	var snapshot rankingCacheSnapshot
	cache.mu.Lock()
	if err == nil {
		result.BoardID, result.Page, result.FetchedAt = board.ID, page, time.Now()
		if refresh && page == 1 {
			for cachedKey, old := range cache.pages {
				if old.BoardID == board.ID {
					delete(cache.pages, cachedKey)
				}
			}
		}
		if len(cache.pages) >= 128 {
			oldestKey, oldest := "", time.Now()
			for cachedKey, old := range cache.pages {
				if old.FetchedAt.Before(oldest) {
					oldestKey, oldest = cachedKey, old.FetchedAt
				}
			}
			delete(cache.pages, oldestKey)
		}
		cache.pages[key] = cloneRankingPage(result)
		if d.isIncognito(board.Source) {
			if cache.incognito == nil {
				cache.incognito = map[string]bool{}
			}
			cache.incognito[key] = true
		} else {
			delete(cache.incognito, key)
			snapshot = d.snapshotRankingCacheLocked()
		}
	} else if exists && ctx.Err() == nil && time.Since(cached.FetchedAt) >= 0 && time.Since(cached.FetchedAt) < 24*time.Hour {
		result = cloneRankingPage(cached)
		result.Stale = true
		result.Warning = "榜单刷新失败（" + PublicError(err).Error() + "），显示上次取得的榜单。"
		err = nil
	}
	pending.page, pending.err = cloneRankingPage(result), err
	delete(cache.pending, key)
	close(pending.done)
	cache.mu.Unlock()
	if snapshot.pages != nil {
		safeGo("ranking-cache-snapshot", func() { d.writeRankingCacheSnapshot(snapshot) })
	}
	return result, err
}

func (d *Downloader) fetchRankingPage(ctx context.Context, board RankingBoard, page int) (RankingPage, error) {
	if p, ok := d.provider(board.Source); ok {
		if ranker, ok := providerAs[Ranker](p); ok {
			return ranker.RankingPage(ctx, board, page)
		}
	}
	return RankingPage{}, fmt.Errorf("不支持的榜单站源 %s", board.Source)
}

// trimRankingName 接口原文榜名/组名清洗：去空白与控制字符、
// 限长，异常文案不撑爆胶囊；清洗后为空即回退 manifest。
func trimRankingName(value string) string {
	return trimRankingRunes(value, 40)
}

func trimRankingText(value string) string {
	return trimRankingRunes(value, 200)
}

func trimRankingRunes(value string, limit int) string {
	runes := []rune(strings.TrimSpace(value))
	kept := runes[:0]
	for _, r := range runes {
		if r < 0x20 || r == 0x7f {
			continue
		}
		kept = append(kept, r)
		if len(kept) >= limit {
			break
		}
	}
	return strings.TrimSpace(string(kept))
}
