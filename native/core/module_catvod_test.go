package core

import (
	"context"
	"net/url"
	"os"
	"path/filepath"
	"testing"
)

const catvodTestManifest = `{"id":"catvod-demo","name":"演示爬虫","version":"1.0.0",` +
	`"runtime":"catvod-js","api":1,"adult":false,"hosts":[],` +
	`"capabilities":["search"],"allowEmptyCatalog":true,` +
	`"catvod":{"siteKey":"demo","ext":{"media_url":"https://media.example.invalid/play.m3u8"},"searchable":1}}`

const catvodTestSpider = `
import {Spider, aesX, htmlQuery, page, sha256X} from "catvod";

export default class Demo extends Spider {
  async init(extend) {
    this.extend = JSON.parse(extend);
    this.local.set("seen", {count: 1});
  }
  homeContent(filter) {
    return {class: [{type_id: "movie", type_name: "电影"}],
      filters: filter ? {movie: []} : undefined};
  }
  async categoryContent(tid, pg, filter, extend) {
    await this.net.sleep(1);
    const data = await this.net.json("https://api.example.invalid/list");
    const rows = htmlQuery(data.html, {queries: {videos: {
      selector: "article.video",
      fields: {id: {attribute: "data-id"}, title: {selector: "h2"}},
    }}}).videos;
    const plain = aesX("GCM", false,
      "0388dace60b6a392f328c2b971b2fe78ab6e47d42cec13bdf53a67b21257bddf",
      false, "00000000000000000000000000000000",
      "000000000000000000000000", true);
    if (plain !== "AAAAAAAAAAAAAAAAAAAAAA==") throw new Error("aesX 异常");
    if (sha256X("abc") !==
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad") {
      throw new Error("sha256X 异常");
    }
    return page(rows.map((row) => ({
      vod_id: row.id, vod_name: row.title.trim(), vod_pic: "",
      vod_remarks: "更新至 2 集",
    })), pg, 20);
  }
  searchContent(key, quick, pg) {
    return page([{vod_id: "demo-01", vod_name: key + "之作"}], pg, 20);
  }
  detailContent(ids) {
    return {list: [{
      vod_id: ids[0], vod_name: "演示剧", vod_content: "<p>简介</p>",
      vod_play_from: "主要线$$$备用线",
      vod_play_url: "第1集$play/1$$$第1集$play/backup-1",
    }]};
  }
  playerContent(flag, id, vipFlags) {
    if (flag !== "主要线" || id !== "play/1") return {parse: 0, msg: "参数异常"};
    return {parse: 0, url: this.extend.media_url,
      header: {Referer: "https://example.invalid/", "User-Agent": "DemoUA"}};
  }
}
`

type catvodTestHost struct {
	moduleTestHost
}

func (host *catvodTestHost) Fetch(_ context.Context, request HTTPRequest) (HTTPResponse, error) {
	host.requests = append(host.requests, request)
	body := `{"html":"<article class=\"video\" data-id=\"demo-01\"><h2> 演示剧 </h2></article>"}`
	return HTTPResponse{Status: 200, Header: map[string][]string{},
		Body: []byte(body), URL: request.URL}, nil
}

func TestCatvodSpiderFiveEntries(t *testing.T) {
	directory := writeTestModule(t, catvodTestManifest, catvodTestSpider)
	module, err := readModule(directory)
	if err != nil {
		t.Fatal(err)
	}
	host := &catvodTestHost{}
	host.state = map[string][]byte{}
	p := module.provider(host)
	ctx := context.Background()

	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) != 1 || categories[0].ID != "movie" {
		t.Fatalf("categories = %v, %v", categories, err)
	}
	dramas, more, err := p.CatalogPage(ctx, 1, "movie")
	if err != nil || more || len(dramas) != 1 || dramas[0].Title != "演示剧" ||
		dramas[0].ID != "catvod-demo:demo-01" {
		t.Fatalf("catalog = %+v, more %v, %v", dramas, more, err)
	}
	if len(host.requests) != 1 || !host.requests[0].PublicNetworkOnly {
		t.Fatalf("catvod 请求应走公网校验：%+v", host.requests)
	}
	searcher, ok := providerAs[Searcher](p)
	if !ok {
		t.Fatal("search capability missing")
	}
	found, _, err := searcher.Search(ctx, 1, "演示")
	if err != nil || len(found) != 1 || found[0].Title != "演示之作" {
		t.Fatalf("search = %+v, %v", found, err)
	}
	drama, chapters, err := p.Detail(ctx, "demo-01")
	if err != nil || drama.Title != "演示剧" || len(chapters) != 1 ||
		chapters[0].Title != "第1集" {
		t.Fatalf("detail = %+v, %+v, %v", drama, chapters, err)
	}
	media, err := p.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	if err != nil || media.URL != "https://media.example.invalid/play.m3u8" ||
		media.Referer != "https://example.invalid/" ||
		media.Credentials == nil || media.Credentials.UserAgent != "DemoUA" {
		t.Fatalf("media = %+v, %v", media, err)
	}
}

func TestCatvodAddressPolicy(t *testing.T) {
	for _, raw := range []string{
		"https://example.com/a.js",
		"http://cdn.example.com:80/x",
	} {
		if _, err := catvodAddress(raw); err != nil {
			t.Fatalf("%s 应放行：%v", raw, err)
		}
	}
	for _, raw := range []string{
		"http://127.0.0.1/x",
		"http://192.168.1.1/x",
		"http://10.0.0.5:8080/x",
		"https://localhost/x",
		"https://nas.local/x",
		"https://example.com:8443/x",
		"https://user:pass@example.com/x",
		"file:///etc/passwd",
	} {
		if _, err := catvodAddress(raw); err == nil {
			t.Fatalf("%s 应拒绝", raw)
		}
	}
}

func TestCatvodConfigClassify(t *testing.T) {
	base, _ := url.Parse("https://example.com/config.json")
	sites := []catvodSite{
		{Key: "js", Name: "JS站", Type: 3, API: "./spider.js"},
		{Key: "jar", Name: "Jar站", Type: 3, API: "csp_Demo"},
		{Key: "py", Name: "Py站", Type: 3, API: "https://example.com/spider.py"},
		{Key: "cms", Name: "CMS站", Type: 1, API: "https://example.com/api.php"},
	}
	for index := range sites {
		classifyCatvodSite(&sites[index], base)
	}
	if !sites[0].Supported || sites[0].API != "https://example.com/spider.js" {
		t.Fatalf("js site = %+v", sites[0])
	}
	for _, site := range sites[1:] {
		if site.Supported || site.Reason == "" {
			t.Fatalf("应置灰：%+v", site)
		}
	}
	if id := catvodModuleID("My Site!"); id != "catvod-my-site" {
		t.Fatalf("module id = %s", id)
	}
}

// TestCatvodDemoSpider 用 FongMi 官方 Demo 验证五入口；仓库外文件不存在时跳过。
func TestCatvodDemoSpider(t *testing.T) {
	path := filepath.Join("..", "..", "..", "fongmi-spider",
		"examples", "javascript", "spider.js")
	code, err := os.ReadFile(path)
	if err != nil {
		t.Skip("未找到 FongMi Demo spider.js")
	}
	directory := writeTestModule(t, catvodTestManifest, string(code))
	module, err := readModule(directory)
	if err != nil {
		t.Fatal(err)
	}
	host := &catvodTestHost{}
	host.state = map[string][]byte{}
	p := module.provider(host)
	ctx := context.Background()
	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) == 0 {
		t.Fatalf("categories = %v, %v", categories, err)
	}
	dramas, _, err := p.CatalogPage(ctx, 1, "vod_portrait")
	if err != nil || len(dramas) == 0 {
		t.Fatalf("catalog = %+v, %v", dramas, err)
	}
	drama, chapters, err := p.Detail(ctx, dramas[0].SourceID)
	if err != nil || len(chapters) == 0 || drama.Title == "" {
		t.Fatalf("detail = %+v, %d chapters, %v", drama, len(chapters), err)
	}
	media, err := p.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	if err != nil || media.URL != "https://media.example.invalid/play.m3u8" {
		t.Fatalf("media = %+v, %v", media, err)
	}
}
