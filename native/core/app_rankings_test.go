package core

import (
	"encoding/json"
	"strings"
	"testing"
)

// 指标分色断链回归：rankingResponseItem 必须把 metricType 透传到
// JSON，Dart 侧 RankingItem.metricType/isUpcoming 才有值。
func TestRankingResponseItemMetricType(t *testing.T) {
	item := rankingResponseItem{
		Rank:       1,
		Metric:     "12.3万人预约",
		MetricType: "expect",
	}
	body, err := json.Marshal(item)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(body), `"metricType":"expect"`) {
		t.Fatalf("metricType 未透传: %s", body)
	}
	if !strings.Contains(string(body), `"metric":"12.3万人预约"`) {
		t.Fatalf("metric 未透传: %s", body)
	}
	// 旧缓存无口径时 omitempty，不输出空字段。
	body, err = json.Marshal(rankingResponseItem{Rank: 2})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(body), "metricType") {
		t.Fatalf("空 metricType 不应输出: %s", body)
	}
}

// 标签过滤与 remark 透传：付费/日期文案不进展示标签，
// episode_right_text 原文进 LibraryDrama.remark。
func TestNativeNormalizeRemarkAndTags(t *testing.T) {
	got := NativeNormalize(Drama{
		ID:     "hongguo:1",
		Title:  "剧",
		Remark: "更新至40集",
		Tags:   []string{"都市", "vip", "付费短剧", "12月18日上线", "681.9万人预约", "甜宠"},
	})
	if got.Remark != "更新至40集" {
		t.Fatalf("remark 未透传: %q", got.Remark)
	}
	if len(got.Tags) != 2 || got.Tags[0] != "都市" || got.Tags[1] != "甜宠" {
		t.Fatalf("标签未过滤: %v", got.Tags)
	}
}

// 榜名/口径接口原文清洗：去空白控制字符、限长，空回退 manifest。
func TestTrimRankingNameAndText(t *testing.T) {
	if got := trimRankingName("  热播榜\n"); got != "热播榜" {
		t.Fatalf("榜名清洗 = %q", got)
	}
	if got := trimRankingName(" \x00\x01 "); got != "" {
		t.Fatalf("纯控制字符应清洗为空，实际 %q", got)
	}
	long := strings.Repeat("榜", 100)
	if got := []rune(trimRankingName(long)); len(got) != 40 {
		t.Fatalf("榜名应限长 40 字，实际 %d", len(got))
	}
	if got := []rune(trimRankingText(strings.Repeat("口", 300))); len(got) != 200 {
		t.Fatalf("口径应限长 200 字，实际 %d", len(got))
	}
	// RankingPage 原文名字段透传 JSON，空时 omitempty。
	body, err := json.Marshal(RankingPage{BoardName: "接口榜名", GroupName: "接口组名"})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(body), `"boardName":"接口榜名"`) ||
		!strings.Contains(string(body), `"groupName":"接口组名"`) {
		t.Fatalf("原文名未透传: %s", body)
	}
	body, _ = json.Marshal(RankingPage{})
	if strings.Contains(string(body), "boardName") {
		t.Fatalf("空榜名不应输出: %s", body)
	}
}

// 角色星光榜行：character 透传、drama 缺失不假造；
// drama/character 皆空与无名角色的 null 行过滤隐藏。
func TestRankingCharacterItemAndNullFilter(t *testing.T) {
	var page RankingPage
	body := []byte(`{"items":[
		{"rank":1,"character":{"id":"1","name":"独孤求败","avatar":"https://a/b.jpg","dynamic":"2小时前发布：滑雪","tags":["近期翻牌6次"]},"metric":"5050万星光","metricType":"starlight"},
		{"rank":2,"drama":null,"character":null},
		{"rank":3,"character":{"id":"2","name":"  "}},
		{"rank":4,"drama":{"id":"hongguo:9","title":"剧"}}
	]}`)
	if err := json.Unmarshal(body, &page); err != nil {
		t.Fatal(err)
	}
	items := validRankingItems(page.Items)
	if len(items) != 2 {
		t.Fatalf("null 行应过滤，剩 %d 行: %+v", len(items), items)
	}
	if items[0].Drama != nil || items[0].Character == nil ||
		items[0].Character.Name != "独孤求败" || items[0].MetricType != "starlight" {
		t.Fatalf("角色行解析错误: %+v", items[0])
	}
	out, err := json.Marshal(rankingResponseItem{
		Rank: items[0].Rank, Character: items[0].Character,
		Metric: items[0].Metric, MetricType: items[0].MetricType,
	})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(out), `"drama"`) {
		t.Fatalf("角色行不应假造 drama: %s", out)
	}
	if !strings.Contains(string(out), `"name":"独孤求败"`) ||
		!strings.Contains(string(out), `"metricType":"starlight"`) {
		t.Fatalf("角色行未透传: %s", out)
	}
}
