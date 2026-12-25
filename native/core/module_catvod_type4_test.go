package core

import (
	"archive/zip"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const catvodType4Manifest = `{"id":"catvod-cms","name":"演示接口站","version":"1.0.0",` +
	`"runtime":"catvod-js","api":1,"adult":false,"hosts":[],` +
	`"capabilities":["search"],"allowEmptyCatalog":true,` +
	`"catvod":{"siteKey":"cms","type":4,` +
	`"apiUrl":"https://cms.example.invalid/api.php/provide/vod/",` +
	`"searchable":1,"filterable":1,"ext":{"headers":{"X-Token":"demo"},` +
	`"filters":{"1":[{"key":"area","name":"地区","value":[` +
	`{"n":"全部","v":""},{"n":"大陆","v":"大陆"}]}]}}}}`

type catvodType4Host struct {
	moduleTestHost
}

func (host *catvodType4Host) Fetch(_ context.Context, request HTTPRequest) (HTTPResponse, error) {
	host.requests = append(host.requests, request)
	parsed, _ := url.Parse(request.URL)
	query := parsed.Query()
	var body string
	switch {
	case query.Get("ac") == "detail" && query.Get("ids") != "":
		body = `{"code":1,"page":1,"pagecount":1,"limit":20,"total":1,"list":[{` +
			`"vod_id":101,"vod_name":"演示剧","vod_pic":"/pic/101.jpg",` +
			`"vod_remarks":"更新至2集","vod_content":"<p>简介</p>","vod_year":"2026",` +
			`"vod_play_from":"线路一$$$线路二",` +
			`"vod_play_url":"第1集$https://media.example.invalid/1.m3u8#第2集$https://media.example.invalid/2.m3u8` +
			`$$$第1集$https://backup.example.invalid/1.mp4"}]}`
	case query.Get("wd") != "":
		body = `{"code":1,"page":1,"pagecount":1,"limit":20,"total":1,"list":[{` +
			`"vod_id":101,"vod_name":"` + query.Get("wd") + `之作","vod_pic":"https://img.example.invalid/101.jpg"}]}`
	case query.Get("t") != "":
		body = `{"code":1,"page":` + query.Get("pg") + `,"pagecount":3,"limit":20,"total":55,"list":[{` +
			`"vod_id":101,"vod_name":"演示剧","vod_pic":"/pic/101.jpg","vod_remarks":"更新至2集"}]}`
	default:
		body = `{"code":1,"page":1,"pagecount":3,"limit":20,"total":55,` +
			`"class":[{"type_id":1,"type_name":"电影","type_pid":0},` +
			`{"type_id":2,"type_name":"剧集","type_pid":0}],"list":[{` +
			`"vod_id":101,"vod_name":"演示剧","vod_pic":"/pic/101.jpg"}]}`
	}
	return HTTPResponse{Status: 200, Header: map[string][]string{},
		Body: []byte(body), URL: request.URL}, nil
}

func TestCatvodType4FiveEntries(t *testing.T) {
	directory := writeTestModule(t, catvodType4Manifest, catvodType4Adapter)
	module, err := readModule(directory)
	if err != nil {
		t.Fatal(err)
	}
	host := &catvodType4Host{}
	host.state = map[string][]byte{}
	p := module.provider(host)
	ctx := context.Background()

	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) != 2 || categories[0].ID != "1" ||
		categories[0].Name != "电影" || len(categories[0].Filters) != 1 ||
		categories[0].Filters[0].Key != "area" {
		t.Fatalf("categories = %+v, %v", categories, err)
	}
	dramas, more, err := p.CatalogPage(ctx, 2, "1")
	if err != nil || !more || len(dramas) != 1 || dramas[0].Title != "演示剧" ||
		dramas[0].ID != "catvod-cms:101" {
		t.Fatalf("catalog = %+v, more %v, %v", dramas, more, err)
	}
	searcher, ok := providerAs[Searcher](p)
	if !ok {
		t.Fatal("search capability missing")
	}
	found, _, err := searcher.Search(ctx, 1, "演示")
	if err != nil || len(found) != 1 || found[0].Title != "演示之作" {
		t.Fatalf("search = %+v, %v", found, err)
	}
	drama, chapters, err := p.Detail(ctx, "101")
	if err != nil || drama.Title != "演示剧" || len(chapters) != 2 ||
		chapters[1].Title != "第2集" {
		t.Fatalf("detail = %+v, %+v, %v", drama, chapters, err)
	}
	detailer, ok := providerAs[LineDetailer](p)
	if !ok {
		t.Fatal("line detailer capability missing")
	}
	_, lines, err := detailer.DetailLines(ctx, "101")
	if err != nil || len(lines) != 2 || lines[0].Name != "线路一" ||
		lines[1].Name != "线路二" || len(lines[1].Chapters) != 1 {
		t.Fatalf("lines = %+v, %v", lines, err)
	}
	media, err := p.ResolveMedia(ctx, Task{Chapter: lines[1].Chapters[0]})
	if err != nil || media.URL != "https://backup.example.invalid/1.mp4" ||
		media.Referer != "" {
		t.Fatalf("media = %+v, %v", media, err)
	}
	// 请求参数与自定义头：ac/t/pg/wd/ids 齐全，ext headers 透传。
	joined := ""
	for _, request := range host.requests {
		joined += request.URL + "\n"
		if request.Header["X-Token"] != "demo" {
			t.Fatalf("ext header missing: %+v", request.Header)
		}
		if !request.PublicNetworkOnly {
			t.Fatalf("type4 请求应走公网校验：%+v", request)
		}
	}
	for _, want := range []string{"ac=list", "t=1", "pg=2", "wd=", "ac=detail", "ids=101"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("requests missing %q:\n%s", want, joined)
		}
	}
}

func TestCatvodType4ClassifyAndPrepare(t *testing.T) {
	base, _ := url.Parse("https://example.com/config.json")
	sites := []catvodSite{
		{Key: "cms4", Name: "接口站", Type: 4, API: "https://cms.example.invalid/api.php/provide/vod/"},
		{Key: "rel4", Name: "相对接口站", Type: 4, API: "./api.php/provide/vod/"},
		{Key: "xml", Name: "XML站", Type: 0, API: "https://example.com/api.php"},
		{Key: "cms1", Name: "CMS1站", Type: 1, API: "https://example.com/api.php"},
		{Key: "other", Name: "其他站", Type: 2, API: "https://example.com/api"},
		{Key: "bad4", Name: "坏接口站", Type: 4, API: "ftp://example.com/api"},
	}
	for index := range sites {
		classifyCatvodSite(&sites[index], base)
	}
	if !sites[0].Supported || sites[0].searchableValue() != 1 {
		t.Fatalf("type4 site = %+v", sites[0])
	}
	if !sites[1].Supported || sites[1].API != "https://example.com/api.php/provide/vod/" {
		t.Fatalf("relative type4 site = %+v", sites[1])
	}
	// type1 与 type4 同路支持，缺省 searchable/filterable/quickSearch 均为 1。
	if !sites[3].Supported || sites[3].searchableValue() != 1 ||
		sites[3].filterableValue() != 1 || sites[3].quickSearchValue() != 1 {
		t.Fatalf("type1 site = %+v", sites[3])
	}
	if sites[0].quickSearchValue() != 1 {
		t.Fatalf("type4 quickSearch 缺省应为 1：%+v", sites[0])
	}
	for _, site := range []catvodSite{sites[2], sites[4], sites[5]} {
		if site.Supported || !strings.Contains(site.Reason, "暂不支持") &&
			!strings.Contains(site.Reason, "type4 接口地址") {
			t.Fatalf("应跳过并说明：%+v", site)
		}
	}
	// searchable/quickSearch 显式 0 时尊重配置，不强开。
	off := 0
	if (catvodSite{Type: 4, Searchable: &off}).searchableValue() != 0 {
		t.Fatal("searchable=0 应尊重")
	}
	if (catvodSite{Type: 1, QuickSearch: &off}).quickSearchValue() != 0 ||
		(catvodSite{Type: 3}).quickSearchValue() != 0 {
		t.Fatal("quickSearch 显式 0 / JS 缺省应为 0")
	}

	// prepare 不下载代码：接口域名不可达也应生成内置适配器模块包。
	engine := &nativeEngine{
		downloader:     &Downloader{cfg: Config{dataDir: t.TempDir()}},
		cacheDirectory: t.TempDir(),
	}
	raw, _ := json.Marshal(map[string]any{
		"key": "cms4", "name": "接口站", "type": 4,
		"api": "https://cms.example.invalid/api.php/provide/vod/",
	})
	info, err := engine.prepareCatvodSite(context.Background(), raw)
	if err != nil || info.Token == "" || info.ID != "catvod-cms4" {
		t.Fatalf("prepare type4 = %+v, %v", info, err)
	}
	packed := filepath.Join(engine.cacheDirectory, modulePackageFolder, info.Token+".zip")
	if _, err := os.Stat(packed); err != nil {
		t.Fatal(err)
	}
}

func TestCatvodType4RefreshFromSubscription(t *testing.T) {
	var server *httptest.Server
	server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, `{"sites":[{"key":"cms","name":"新接口站","type":4,`+
			`"api":"https://new.example.invalid/api.php/provide/vod/"}]}`)
	}))
	defer server.Close()
	engine := &nativeEngine{downloader: &Downloader{
		cfg: Config{dataDir: t.TempDir()}, client: server.Client(),
	}}
	directory := filepath.Join(engine.downloader.moduleRoot(), "catvod-cms")
	if err := os.MkdirAll(directory, 0o700); err != nil {
		t.Fatal(err)
	}
	manifest := strings.Replace(catvodType4Manifest, `"searchable":1,`,
		fmt.Sprintf(`"searchable":1,"configUrl":"%s/config.json","codeHash":"%s",`,
			server.URL, catvodCodeHash([]byte(catvodType4Adapter))), 1)
	for name, content := range map[string]string{
		moduleManifest: manifest, moduleEntry: catvodType4Adapter,
	} {
		if err := os.WriteFile(filepath.Join(directory, name), []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	result, err := engine.catvodRefresh(context.Background(), "catvod-cms", true, "")
	if err != nil || !result.Updated || result.Name != "新接口站" {
		t.Fatalf("refresh type4 = %+v, %v", result, err)
	}
	updated, err := readModule(directory)
	if err != nil || updated.manifest.Catvod.Type != 4 ||
		updated.manifest.Catvod.APIURL != "https://new.example.invalid/api.php/provide/vod/" {
		t.Fatalf("updated manifest = %+v, %v", updated.manifest.Catvod, err)
	}
}

// ---- type4 兼容补齐用例：可编程假接口站 ----

type catvodType4FuncHost struct {
	moduleTestHost
	handler func(request HTTPRequest) (int, string)
}

func (host *catvodType4FuncHost) Fetch(_ context.Context, request HTTPRequest) (HTTPResponse, error) {
	host.requests = append(host.requests, request)
	status, body := host.handler(request)
	return HTTPResponse{Status: status, Header: map[string][]string{},
		Body: []byte(body), URL: request.URL}, nil
}

func catvodType4Provider(t *testing.T, catvod map[string]any,
	handler func(request HTTPRequest) (int, string)) (Provider, *catvodType4FuncHost) {
	t.Helper()
	site := map[string]any{
		"siteKey": "t4", "type": 4,
		"apiUrl":     "https://t4.example.invalid/api.php/provide/vod/",
		"searchable": 1, "filterable": 1,
	}
	for key, value := range catvod {
		site[key] = value
	}
	manifest, err := json.Marshal(map[string]any{
		"id": "catvod-t4", "name": "接口站", "version": "1.0.0",
		"runtime": "catvod-js", "api": 1, "adult": false, "hosts": []string{},
		"capabilities": []string{"search"}, "allowEmptyCatalog": true,
		"catvod": site,
	})
	if err != nil {
		t.Fatal(err)
	}
	module, err := readModule(writeTestModule(t, string(manifest), catvodType4Adapter))
	if err != nil {
		t.Fatal(err)
	}
	host := &catvodType4FuncHost{handler: handler}
	host.state = map[string][]byte{}
	return module.provider(host), host
}

func type4Query(request HTTPRequest) url.Values {
	parsed, _ := url.Parse(request.URL)
	return parsed.Query()
}

const type4HomeBody = `{"code":1,"class":[{"type_id":1,"type_name":"电影"},` +
	`{"type_id":2,"type_name":"剧集"}],"list":[` +
	`{"vod_id":101,"vod_name":"演示剧","vod_pic":"/pic/101.jpg"}]}`

func TestCatvodType4ExtPassthroughAndHeaders(t *testing.T) {
	ctx := context.Background()
	// ext 字符串原样透传（含特殊字符，靠 URL 编码），默认 UA 为 OkHttp。
	p, host := catvodType4Provider(t, map[string]any{"ext": "tok en+/="},
		func(HTTPRequest) (int, string) { return 200, type4HomeBody })
	if _, err := p.Categories(ctx, false); err != nil {
		t.Fatal(err)
	}
	if got := type4Query(host.requests[0]).Get("ext"); got != "tok en+/=" {
		t.Fatalf("ext 透传 = %q", got)
	}
	if host.requests[0].Header["User-Agent"] != "okhttp/3.12.11" {
		t.Fatalf("默认 UA = %+v", host.requests[0].Header)
	}
	// ext 对象序列化透传，同时本地解析 ua/headers/filters（数组形态全分类共用，
	// 选项 name/value 别名归一并补“全部”）。
	ext := map[string]any{
		"ua": "MyUA/1.0", "headers": map[string]any{"X-A": "1"},
		"filters": []any{map[string]any{"key": "area", "name": "地区",
			"values": []any{map[string]any{"name": "大陆", "value": "cn"}, "香港"}}},
	}
	p, host = catvodType4Provider(t, map[string]any{"ext": ext},
		func(HTTPRequest) (int, string) { return 200, type4HomeBody })
	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) != 2 {
		t.Fatalf("categories = %+v, %v", categories, err)
	}
	for _, category := range categories {
		if len(category.Filters) != 1 || category.Filters[0].Key != "area" ||
			len(category.Filters[0].Values) != 3 ||
			category.Filters[0].Values[0].Value != "" ||
			category.Filters[0].Values[1].Value != "cn" ||
			category.Filters[0].Values[2].Name != "香港" {
			t.Fatalf("ext filters 归一 = %+v", category.Filters)
		}
	}
	if !strings.Contains(type4Query(host.requests[0]).Get("ext"), "MyUA") {
		t.Fatalf("ext 对象未序列化透传：%s", host.requests[0].URL)
	}
	if host.requests[0].Header["User-Agent"] != "MyUA/1.0" ||
		host.requests[0].Header["X-A"] != "1" {
		t.Fatalf("ext 头未透传：%+v", host.requests[0].Header)
	}
	// api 自带 ext/token 参数时不重复添加 ext，预置参数保留。
	p, host = catvodType4Provider(t, map[string]any{
		"apiUrl": "https://t4.example.invalid/vod/?ext=preset&token=1",
		"ext":    "mine",
	}, func(HTTPRequest) (int, string) { return 200, type4HomeBody })
	if _, err := p.Categories(ctx, false); err != nil {
		t.Fatal(err)
	}
	query := type4Query(host.requests[0])
	if len(query["ext"]) != 1 || query.Get("ext") != "preset" ||
		query.Get("token") != "1" || query.Get("ac") != "list" {
		t.Fatalf("api 预置参数 = %v", query)
	}
}

func TestCatvodType4ServerFiltersAndTypeExtend(t *testing.T) {
	ctx := context.Background()
	home := `{"code":1,"class":[{"type_id":1,"type_name":"电影"},` +
		`{"type_id":2,"type_name":"剧集",` +
		`"type_extend":"{\"area\":\"大陆,香港\",\"lang\":\"国语\"}"}],` +
		`"filters":{"电影":[{"key":"year","name":"年份","value":["2026","2025"]}]},` +
		`"list":[]}`
	p, host := catvodType4Provider(t, nil, func(request HTTPRequest) (int, string) {
		if type4Query(request).Get("ac") == "videolist" {
			return 200, `{"code":1,"page":1,"pagecount":1,"limit":20,"total":1,` +
				`"list":[{"vod_id":1,"vod_name":"筛选剧"}]}`
		}
		return 200, home
	})
	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) != 2 {
		t.Fatalf("categories = %+v, %v", categories, err)
	}
	// 响应 filters 按分类名键匹配；type_extend 转地区/语言筛选组。
	if len(categories[0].Filters) != 1 || categories[0].Filters[0].Key != "year" {
		t.Fatalf("server filters = %+v", categories[0].Filters)
	}
	if len(categories[1].Filters) != 2 || categories[1].Filters[0].Key != "area" ||
		len(categories[1].Filters[0].Values) != 3 {
		t.Fatalf("type_extend filters = %+v", categories[1].Filters)
	}
	// 筛选选择：ac=videolist + f=JSON + 展开普通参数。
	selection, _ := json.Marshal(map[string]string{"area": "大陆"})
	encoded := "2~f~" + base64.RawURLEncoding.EncodeToString(selection)
	dramas, _, err := p.CatalogPage(ctx, 1, encoded)
	if err != nil || len(dramas) != 1 {
		t.Fatalf("filtered catalog = %+v, %v", dramas, err)
	}
	query := type4Query(host.requests[len(host.requests)-1])
	var chosen map[string]string
	if query.Get("ac") != "videolist" || query.Get("t") != "2" ||
		query.Get("area") != "大陆" ||
		json.Unmarshal([]byte(query.Get("f")), &chosen) != nil ||
		chosen["area"] != "大陆" {
		t.Fatalf("筛选请求参数 = %v", query)
	}
}

func TestCatvodType4PaginationDerivation(t *testing.T) {
	ctx := context.Background()
	p, _ := catvodType4Provider(t, nil, func(request HTTPRequest) (int, string) {
		query := type4Query(request)
		switch {
		case query.Get("wd") != "":
			// 搜索翻页：pg 透传，pagecount 决定 hasMore。
			return 200, `{"code":1,"page":` + query.Get("pg") +
				`,"pagecount":2,"limit":20,"total":30,` +
				`"list":[{"vod_id":1,"vod_name":"搜剧"}]}`
		case query.Get("t") == "1":
			// pagecount 缺失：total/limit 推导（字符串数字也认）。
			return 200, `{"code":1,"total":"55","limit":"20",` +
				`"list":[{"vod_id":1,"vod_name":"甲"}]}`
		default:
			if query.Get("pg") == "1" {
				// pagecount/total 缺失且本页满 limit：探下一页。
				return 200, `{"code":1,"limit":2,"list":[` +
					`{"vod_id":1,"vod_name":"甲"},{"vod_id":2,"vod_name":"乙"}]}`
			}
			// 空页封顶：pagecount 再大也不继续翻。
			return 200, `{"code":1,"page":2,"pagecount":9,"limit":2,"list":[]}`
		}
	})
	if _, more, err := p.CatalogPage(ctx, 1, "1"); err != nil || !more {
		t.Fatalf("pagecount 推导 pg1 more = %v, %v", more, err)
	}
	if _, more, err := p.CatalogPage(ctx, 3, "1"); err != nil || more {
		t.Fatalf("pagecount 推导 pg3 more = %v, %v", more, err)
	}
	if _, more, err := p.CatalogPage(ctx, 1, "2"); err != nil || !more {
		t.Fatalf("满页探下一页 more = %v, %v", more, err)
	}
	if dramas, more, err := p.CatalogPage(ctx, 2, "2"); err != nil || more ||
		len(dramas) != 0 {
		t.Fatalf("空页封顶 = %+v, %v, %v", dramas, more, err)
	}
	searcher, ok := providerAs[Searcher](p)
	if !ok {
		t.Fatal("search capability missing")
	}
	if _, more, err := searcher.Search(ctx, 1, "搜"); err != nil || !more {
		t.Fatalf("search pg1 more = %v, %v", more, err)
	}
	if _, more, err := searcher.Search(ctx, 2, "搜"); err != nil || more {
		t.Fatalf("search pg2 more = %v, %v", more, err)
	}
}

func TestCatvodType4SearchVariantsAndEmptyDegrade(t *testing.T) {
	ctx := context.Background()
	var variants []string
	p, _ := catvodType4Provider(t, nil, func(request HTTPRequest) (int, string) {
		query := type4Query(request)
		variants = append(variants, query.Get("ac"))
		switch query.Get("ac") {
		case "videolist":
			return 200, `{"code":0,"msg":"不支持 videolist 搜索"}`
		case "":
			return 200, `{"code":0,"msg":"不支持 wd 形态"}`
		case "list":
			return 200, `{"code":1,"list":[]}`
		default:
			return 200, `{"code":1,"page":1,"pagecount":1,"limit":20,"total":1,` +
				`"list":[{"vod_id":9,"vod_name":"命中剧"}]}`
		}
	})
	searcher, _ := providerAs[Searcher](p)
	found, _, err := searcher.Search(ctx, 1, "命中")
	if err != nil || len(found) != 1 || found[0].Title != "命中剧" {
		t.Fatalf("search variants = %+v, %v", found, err)
	}
	if strings.Join(variants, ",") != "videolist,,list,detail" {
		t.Fatalf("搜索形态顺序（videolist 优先） = %v", variants)
	}
	// 全部形态空结果：降级返回空，不报错；空关键词不发请求。
	p, host := catvodType4Provider(t, nil, func(HTTPRequest) (int, string) {
		return 200, `{"code":1,"list":[]}`
	})
	searcher, _ = providerAs[Searcher](p)
	found, more, err := searcher.Search(ctx, 1, "无此剧")
	if err != nil || more || len(found) != 0 {
		t.Fatalf("空搜索降级 = %+v, %v, %v", found, more, err)
	}
	before := len(host.requests)
	found, _, err = searcher.Search(ctx, 1, "  ")
	if err != nil || len(found) != 0 || len(host.requests) != before {
		t.Fatalf("空关键词 = %+v, %v, requests %d", found, err, len(host.requests))
	}
}

func TestCatvodType4TolerantJSONAndMissingFields(t *testing.T) {
	ctx := context.Background()
	// 字符串化 JSON + class 缺失：从列表 type_id/type_name 归纳分类。
	inner := `{"code":200,"list":[{"vod_id":1,"vod_name":"甲",` +
		`"type_id":5,"type_name":"动漫"}]}`
	quoted, _ := json.Marshal(inner)
	p, _ := catvodType4Provider(t, nil, func(HTTPRequest) (int, string) {
		return 200, string(quoted)
	})
	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) != 1 || categories[0].ID != "5" ||
		categories[0].Name != "动漫" {
		t.Fatalf("class 缺失归纳 = %+v, %v", categories, err)
	}
	// class 与类型信息全缺失：合成“全部”分类，列表请求不带 t。
	p, host := catvodType4Provider(t, nil, func(request HTTPRequest) (int, string) {
		if type4Query(request).Get("ac") == "videolist" {
			return 200, `{"code":1,"list":[{"vod_id":1,"vod_name":"甲"}]}`
		}
		return 200, `{"code":1,"list":[{"vod_id":1,"vod_name":"甲"}]}`
	})
	categories, err = p.Categories(ctx, false)
	if err != nil || len(categories) != 1 || categories[0].ID != "0" {
		t.Fatalf("全部合成分 = %+v, %v", categories, err)
	}
	if _, _, err := p.CatalogPage(ctx, 1, "0"); err != nil {
		t.Fatal(err)
	}
	if query := type4Query(host.requests[len(host.requests)-1]); query.Has("t") {
		t.Fatalf("全部列表不应带 t：%v", query)
	}
	// JSONP 包裹 + 字符串化 list + 尾逗号；详情 data 包裹、单对象 list、
	// 数组形态 vod_play_url、无 vod_play_from 补线路名、相对集地址补全。
	p, _ = catvodType4Provider(t, nil, func(request HTTPRequest) (int, string) {
		query := type4Query(request)
		if query.Get("ac") == "detail" {
			return 200, `{"code":1,"data":{"list":{` +
				`"vod_id":7,"vod_name":"七剧","vod_play_url":[` +
				`{"name":"第1集","url":"/play/7-1.m3u8"},` +
				`{"name":"第2集","url":"https://media.example.invalid/7-2.m3u8"}]}}}`
		}
		return 200, `cb({"code":1,"list":"[{\"vod_id\":7,\"vod_name\":\"七剧\"}]",` +
			`"pagecount":1,})`
	})
	dramas, _, err := p.CatalogPage(ctx, 1, "1")
	if err != nil || len(dramas) != 1 || dramas[0].Title != "七剧" {
		t.Fatalf("JSONP/字符串化 list = %+v, %v", dramas, err)
	}
	detailer, ok := providerAs[LineDetailer](p)
	if !ok {
		t.Fatal("line detailer capability missing")
	}
	_, lines, err := detailer.DetailLines(ctx, "7")
	if err != nil || len(lines) != 1 || lines[0].Name != "线路1" ||
		len(lines[0].Chapters) != 2 {
		t.Fatalf("详情归一 = %+v, %v", lines, err)
	}
	media, err := p.ResolveMedia(ctx, Task{Chapter: lines[0].Chapters[0]})
	if err != nil || media.URL != "https://t4.example.invalid/play/7-1.m3u8" ||
		media.Parse {
		t.Fatalf("相对集地址 = %+v, %v", media, err)
	}
	// vod_play_from 组数不足：第二条线补名，不丢线。
	p, _ = catvodType4Provider(t, nil, func(HTTPRequest) (int, string) {
		return 200, `{"code":1,"list":[{"vod_id":1,"vod_name":"双线剧",` +
			`"vod_play_from":"主线","vod_play_url":` +
			`"第1集$https://media.example.invalid/1.m3u8$$$` +
			`第1集$https://backup.example.invalid/1.m3u8"}]}`
	})
	detailer, _ = providerAs[LineDetailer](p)
	_, lines, err = detailer.DetailLines(ctx, "1")
	if err != nil || len(lines) != 2 || lines[0].Name != "主线" ||
		lines[1].Name != "线路2" {
		t.Fatalf("线路补名 = %+v, %v", lines, err)
	}
}

func TestCatvodType4PlayerPlayAPIAndPlayURL(t *testing.T) {
	ctx := context.Background()
	detail := `{"code":1,"list":[{"vod_id":1,"vod_name":"令牌剧",` +
		`"vod_play_from":"云线","vod_play_url":"第1集$token-1#第2集$token-2"}]}`
	// 不透明集 id 走 ac=play，响应 parse/url/header（文本形态）归一。
	p, host := catvodType4Provider(t, map[string]any{"ext": "tok"},
		func(request HTTPRequest) (int, string) {
			query := type4Query(request)
			if query.Get("ac") == "play" {
				if query.Get("flag") != "云线" || query.Get("id") != "token-1" ||
					query.Get("ext") != "tok" {
					t.Errorf("play 请求参数 = %v", query)
				}
				return 200, `{"code":1,"data":{"parse":0,` +
					`"url":"https://media.example.invalid/1.m3u8",` +
					`"header":"Referer: https://ref.example.invalid/\r\n` +
					`Authorization: Bearer t4-token\r\n` +
					`X-Play-Token: xyz\r\nUser-Agent: PlayUA"}}`
			}
			return 200, detail
		})
	_, chapters, err := p.Detail(ctx, "1")
	if err != nil || len(chapters) != 2 {
		t.Fatalf("detail = %+v, %v", chapters, err)
	}
	media, err := p.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	if err != nil || media.URL != "https://media.example.invalid/1.m3u8" ||
		media.Parse || media.Referer != "https://ref.example.invalid/" ||
		media.Credentials == nil || media.Credentials.UserAgent != "PlayUA" {
		t.Fatalf("play 接口媒体 = %+v, %v", media, err)
	}
	if media.Credentials.Headers["Authorization"] != "Bearer t4-token" ||
		media.Credentials.Headers["X-Play-Token"] != "xyz" {
		t.Fatalf("type4 自定义播放头丢失：%+v", media.Credentials.Headers)
	}
	// jx=1 响应：标 Parse 交宿主嗅探。
	p, _ = catvodType4Provider(t, nil, func(request HTTPRequest) (int, string) {
		if type4Query(request).Get("ac") == "play" {
			return 200, `{"code":1,"jx":1,"url":"https://page.example.invalid/watch/1"}`
		}
		return 200, detail
	})
	_, chapters, _ = p.Detail(ctx, "1")
	media, err = p.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	if err != nil || !media.Parse ||
		media.URL != "https://page.example.invalid/watch/1" {
		t.Fatalf("jx 媒体 = %+v, %v", media, err)
	}
	// playUrl 占位符前缀：直接拼解析地址，不调播放接口。
	p, host = catvodType4Provider(t, map[string]any{
		"playUrl": "https://jx.example.invalid/?url={url}",
	}, func(HTTPRequest) (int, string) {
		return 200, `{"code":1,"list":[{"vod_id":1,"vod_name":"网页剧",` +
			`"vod_play_from":"云线","vod_play_url":` +
			`"第1集$https://page.example.invalid/watch/1?x=1"}]}`
	})
	_, chapters, _ = p.Detail(ctx, "1")
	media, err = p.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	want := "https://jx.example.invalid/?url=" +
		url.QueryEscape("https://page.example.invalid/watch/1?x=1")
	if err != nil || !media.Parse || media.URL != want {
		t.Fatalf("playUrl 媒体 = %+v, want %s, %v", media, want, err)
	}
	for _, request := range host.requests {
		if type4Query(request).Get("ac") == "play" {
			t.Fatalf("playUrl 形态不应调播放接口：%s", request.URL)
		}
	}
	// 播放接口全失败：降级原网页地址 Parse 嗅探，不报错。
	p, _ = catvodType4Provider(t, nil, func(request HTTPRequest) (int, string) {
		query := type4Query(request)
		if query.Get("ac") == "play" || query.Has("play") {
			return 500, `<html>error</html>`
		}
		return 200, `{"code":1,"list":[{"vod_id":1,"vod_name":"网页剧",` +
			`"vod_play_from":"云线","vod_play_url":` +
			`"第1集$https://page.example.invalid/watch/1"}]}`
	})
	_, chapters, _ = p.Detail(ctx, "1")
	media, err = p.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	if err != nil || !media.Parse ||
		media.URL != "https://page.example.invalid/watch/1" {
		t.Fatalf("播放降级 = %+v, %v", media, err)
	}
}

func TestCatvodType4ClearkeyDRMAndPlayHeader(t *testing.T) {
	ctx := context.Background()
	detail := `{"code":1,"list":[{"vod_id":1,"vod_name":"红果剧",` +
		`"vod_play_from":"红果","vod_play_url":"第1集$ep-1"}]}`
	// 唐三红果形态：?play=&flag= 返回 parse=0 + 无扩展名签名 mp4 +
	// header UA + drm clearkey；ac=play 回首页列表（不应先试）。
	// 密钥 k 为 base64url 的 16 字节 0x00..0x0f。
	p, host := catvodType4Provider(t, nil, func(request HTTPRequest) (int, string) {
		query := type4Query(request)
		if query.Has("play") {
			if query.Get("play") != "ep-1" || query.Get("flag") != "红果" {
				t.Errorf("play 请求参数 = %v", query)
			}
			return 200, `{"parse":0,"format":"video/mp4",` +
				`"url":"https://cdn.example.invalid/video/tos/cn/x/?mime_type=video_mp4",` +
				`"header":{"User-Agent":"com.phoenix.read/73732"},` +
				`"drm":{"type":"clearkey","forceKey":true,"key":` +
				`"{\"keys\":[{\"k\":\"AAECAwQFBgcICQoLDA0ODw\",\"kid\":\"AAECAwQFBgcICQoLDA0ODw\",\"kty\":\"oct\"}],\"type\":\"temporary\"}"}}`
		}
		if query.Get("ac") == "play" {
			return 200, `{"class":[{"type_id":"a","type_name":"甲"}],"list":[]}`
		}
		return 200, detail
	})
	_, chapters, err := p.Detail(ctx, "1")
	if err != nil || len(chapters) != 1 {
		t.Fatalf("detail = %+v, %v", chapters, err)
	}
	media, err := p.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	if err != nil {
		t.Fatal(err)
	}
	if media.Parse {
		t.Fatalf("显式 parse=0 不应改判嗅探：%+v", media)
	}
	if media.Credentials == nil ||
		media.Credentials.UserAgent != "com.phoenix.read/73732" ||
		media.Credentials.Headers["User-Agent"] != "com.phoenix.read/73732" {
		t.Fatalf("播放头 UA 丢失：%+v", media.Credentials)
	}
	wantKey := []byte{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
	if media.Referer != "" || media.Credentials.Referer != "" ||
		media.Credentials.Headers["Referer"] != "" {
		t.Fatalf("不应合成 Referer（红果 CDN 对 api Referer 403）：%+v", media)
	}
	if string(media.CENCKey) != string(wantKey) {
		t.Fatalf("clearkey 未转 cencKey：%x", media.CENCKey)
	}
	for _, request := range host.requests {
		if type4Query(request).Get("ac") == "play" {
			t.Fatalf("play= 形态已成功不应再试 ac=play：%s", request.URL)
		}
	}
}

func TestCatvodType4ErrorDegrade(t *testing.T) {
	ctx := context.Background()
	// 首页两种形态都挂：明确报错，不静默空分类。
	p, _ := catvodType4Provider(t, nil, func(HTTPRequest) (int, string) {
		return 500, `<html>landing</html>`
	})
	if _, err := p.Categories(ctx, false); err == nil {
		t.Fatal("首页全失败应报错")
	}
	// 分类 videolist 挂、ac=list 备选成功。
	p, _ = catvodType4Provider(t, nil, func(request HTTPRequest) (int, string) {
		if type4Query(request).Get("ac") == "videolist" {
			return 500, `<html>error</html>`
		}
		return 200, `{"code":1,"list":[{"vod_id":1,"vod_name":"备选剧"}]}`
	})
	dramas, _, err := p.CatalogPage(ctx, 1, "1")
	if err != nil || len(dramas) != 1 || dramas[0].Title != "备选剧" {
		t.Fatalf("分类备选形态 = %+v, %v", dramas, err)
	}
	// 详情全部形态无结果：统一提示，不崩。
	p, _ = catvodType4Provider(t, nil, func(HTTPRequest) (int, string) {
		return 200, `{"code":0,"msg":"无此片"}`
	})
	if _, _, err := p.Detail(ctx, "404"); err == nil ||
		!strings.Contains(err.Error(), "未返回详情") {
		t.Fatalf("详情降级错误 = %v", err)
	}
	// ext 地址拉取失败：不阻断浏览，且不反复重试；ext 仍以地址透传。
	extFetches := 0
	p, host := catvodType4Provider(t, map[string]any{
		"ext": "https://ext.example.invalid/filters.json",
	}, func(request HTTPRequest) (int, string) {
		if parsed, _ := url.Parse(request.URL); parsed != nil && parsed.Host == "ext.example.invalid" {
			extFetches++
			return 500, `nope`
		}
		return 200, type4HomeBody
	})
	if _, err := p.Categories(ctx, false); err != nil {
		t.Fatal(err)
	}
	if _, _, err := p.CatalogPage(ctx, 1, "1"); err != nil {
		t.Fatal(err)
	}
	if extFetches != 1 {
		t.Fatalf("ext 地址重试次数 = %d", extFetches)
	}
	last := host.requests[len(host.requests)-1]
	if type4Query(last).Get("ext") != "https://ext.example.invalid/filters.json" {
		t.Fatalf("ext 地址透传 = %s", last.URL)
	}
	// ext 地址返回顶层数组筛选配置：全分类共用。
	p, _ = catvodType4Provider(t, map[string]any{
		"ext": "https://ext.example.invalid/filters.json",
	}, func(request HTTPRequest) (int, string) {
		if parsed, _ := url.Parse(request.URL); parsed != nil && parsed.Host == "ext.example.invalid" {
			return 200, `[{"key":"area","name":"地区","value":[` +
				`{"n":"大陆","v":"cn"}]}]`
		}
		return 200, type4HomeBody
	})
	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) != 2 ||
		len(categories[0].Filters) != 1 ||
		categories[0].Filters[0].Key != "area" {
		t.Fatalf("ext 地址筛选 = %+v, %v", categories, err)
	}
}

func TestCatvodType4HomeCacheAndPlayURLDollar(t *testing.T) {
	ctx := context.Background()
	// 首页短缓存：连续两次 Categories 只发一次 ac=list 请求。
	p, host := catvodType4Provider(t, nil,
		func(HTTPRequest) (int, string) { return 200, type4HomeBody })
	for range 2 {
		categories, err := p.Categories(ctx, false)
		if err != nil || len(categories) != 2 {
			t.Fatalf("categories = %+v, %v", categories, err)
		}
	}
	if len(host.requests) != 1 {
		t.Fatalf("首页缓存应只发一次请求，实际 %d 次", len(host.requests))
	}
	// playUrl 占位符替换：地址里的 $& 不能被 replace 展开。
	p, _ = catvodType4Provider(t, map[string]any{
		"playUrl": "https://jx.example.invalid/?url={url}",
	}, func(HTTPRequest) (int, string) {
		return 200, `{"code":1,"list":[{"vod_id":1,"vod_name":"网页剧",` +
			`"vod_play_from":"云线","vod_play_url":` +
			`"第1集$https://page.example.invalid/watch/$&x"}]}`
	})
	_, chapters, err := p.Detail(ctx, "1")
	if err != nil || len(chapters) != 1 {
		t.Fatalf("detail = %+v, %v", chapters, err)
	}
	media, err := p.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	want := "https://jx.example.invalid/?url=" +
		"https%3A%2F%2Fpage.example.invalid%2Fwatch%2F%24%26x"
	if err != nil || media.URL != want {
		t.Fatalf("playUrl $& 媒体 = %+v, want %s, %v", media, want, err)
	}
}

// 回归：fetch goroutine 先投递完成回调再释放 semaphore，泵在两步
// 之间排空并查 semaphore 已空时，曾把已完成任务误判为「Promise
// 永不落定」（CI race 调度下 TestCatvodType4TolerantJSONAndMissingFields
// 与 TestCatvodType4ErrorDegrade 稳定中招）。即时返回的假接口站
// 连跑多轮新鲜实例，放大该竞态窗口，修复后应轮轮成功。
func TestCatvodType4InstantFetchNoFalseStall(t *testing.T) {
	ctx := context.Background()
	for round := range 30 {
		p, _ := catvodType4Provider(t, nil, func(HTTPRequest) (int, string) {
			return 200, type4HomeBody
		})
		categories, err := p.Categories(ctx, false)
		if err != nil || len(categories) != 2 {
			t.Fatalf("round %d categories = %+v, %v", round, categories, err)
		}
	}
}

// 模块清单透传 siteType：界面靠它把 type4 在线接口
// 与 JS 爬虫分开分类（两者运行时同为 catvod-js）。
func TestModuleInfoExposesSiteType(t *testing.T) {
	var manifest ModuleManifest
	if err := json.Unmarshal([]byte(catvodType4Manifest), &manifest); err != nil {
		t.Fatal(err)
	}
	info := moduleInfo(manifest)
	if info.SiteType != 4 {
		t.Fatalf("siteType = %d, want 4", info.SiteType)
	}
	raw, err := json.Marshal(info)
	if err != nil || !strings.Contains(string(raw), `"siteType":4`) {
		t.Fatalf("info json = %s, %v", raw, err)
	}
	if got := moduleInfo(ModuleManifest{ID: "hongguo"}).SiteType; got != 0 {
		t.Fatalf("普通模块 siteType = %d, want 0", got)
	}
}

// 310 路I：type 优先判定 + 顶层 flags/header 附着 + type1 同路。
func TestCatvodTypePriorityAndConfigFlagsHeader(t *testing.T) {
	var config catvodConfig
	raw := `{"flags":["qq","iqiyi"],"sites":[` +
		`{"key":"t1","name":"一型","type":1,"api":"https://a.example.invalid/vod.js",` +
		`"header":{"X-Site":"one","User-Agent":"SiteUA"}},` +
		`{"key":"t4","name":"四型","type":4,"api":"https://a.example.invalid/vod.py"},` +
		`{"key":"t0","name":"零型","type":0,"api":"https://a.example.invalid/vod.js"},` +
		`{"key":"t3py","name":"三型py","type":3,"api":"https://a.example.invalid/x.py"},` +
		`{"key":"t3csp","name":"三型java","type":3,"api":"csp_Demo"},` +
		`{"key":"notype","name":"缺省js","api":"https://a.example.invalid/x.js"},` +
		`{"key":"own","name":"自带flags","type":4,"api":"https://a.example.invalid/vod/",` +
		`"flags":["youku"],"quickSearch":0}]}`
	if err := json.Unmarshal([]byte(raw), &config); err != nil {
		t.Fatal(err)
	}
	base, _ := url.Parse("https://example.com/config.json")
	kinds := map[string]string{}
	for index := range config.Sites {
		site := &config.Sites[index]
		kinds[site.Key] = catvodSiteKind(*site)
		classifyCatvodSite(site, base)
	}
	// 显式 type 优先：type1 .js / type4 .py 仍是接口站；
	// type0 .js 是 XML 不冒充 JS；type 缺省才按后缀推断。
	wantKinds := map[string]string{
		"t1": "type4", "t4": "type4", "t0": "", "t3py": "python",
		"t3csp": "java", "notype": "js", "own": "type4",
	}
	for key, want := range wantKinds {
		if kinds[key] != want {
			t.Fatalf("kind[%s] = %q, want %q", key, kinds[key], want)
		}
	}
	byKey := map[string]catvodSite{}
	for _, site := range config.Sites {
		byKey[site.Key] = site
	}
	if !byKey["t1"].Supported || !byKey["t4"].Supported ||
		byKey["t0"].Supported || !byKey["notype"].Supported {
		t.Fatalf("分类支持情况 = %+v", byKey)
	}
	// 顶层 flags 附着到未自带站点，自带 flags 不被覆盖。
	if strings.Join(byKey["t1"].Flags, ",") != "qq,iqiyi" ||
		strings.Join(byKey["own"].Flags, ",") != "youku" {
		t.Fatalf("flags 附着 = t1 %v own %v", byKey["t1"].Flags, byKey["own"].Flags)
	}
	if !strings.Contains(string(byKey["t1"].Header), "X-Site") {
		t.Fatalf("site header 未保留：%s", byKey["t1"].Header)
	}
	if byKey["t1"].quickSearchValue() != 1 ||
		byKey["own"].quickSearchValue() != 0 {
		t.Fatal("quickSearch 缺省 1 / 显式 0 未生效")
	}

	// prepare type1：内置适配器 + header/flags/quickSearch 进 manifest。
	engine := &nativeEngine{
		downloader:     &Downloader{cfg: Config{dataDir: t.TempDir()}},
		cacheDirectory: t.TempDir(),
	}
	siteRaw, _ := json.Marshal(byKey["t1"])
	info, err := engine.prepareCatvodSite(context.Background(), siteRaw)
	if err != nil || info.Token == "" {
		t.Fatalf("prepare type1 = %+v, %v", info, err)
	}
	reader, err := zip.OpenReader(filepath.Join(
		engine.cacheDirectory, modulePackageFolder, info.Token+".zip"))
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	var manifest ModuleManifest
	for _, file := range reader.File {
		if file.Name != moduleManifest {
			continue
		}
		stream, err := file.Open()
		if err != nil {
			t.Fatal(err)
		}
		if err := json.NewDecoder(stream).Decode(&manifest); err != nil {
			t.Fatal(err)
		}
		stream.Close()
	}
	if manifest.Catvod == nil || manifest.Catvod.Type != 1 ||
		manifest.Catvod.QuickSearch != 1 ||
		strings.Join(manifest.Catvod.Flags, ",") != "qq,iqiyi" ||
		!strings.Contains(string(manifest.Catvod.Header), "SiteUA") {
		t.Fatalf("type1 manifest = %+v", manifest.Catvod)
	}
}

// 310 路I：筛选 ext=base64 与 f 双发，站点 ext / api 预置 ext 不占位。
func TestCatvodType4FilterExtBase64DoubleSend(t *testing.T) {
	ctx := context.Background()
	p, host := catvodType4Provider(t, map[string]any{
		"apiUrl": "https://t4.example.invalid/vod/?ext=preset&token=1",
		"ext":    "site-token",
	}, func(request HTTPRequest) (int, string) {
		if type4Query(request).Get("t") != "" {
			return 200, `{"code":1,"page":1,"pagecount":1,"limit":20,"total":1,` +
				`"list":[{"vod_id":1,"vod_name":"筛选剧"}]}`
		}
		return 200, type4HomeBody
	})
	selection, _ := json.Marshal(map[string]string{"area": "大陆"})
	encoded := "1~f~" + base64.RawURLEncoding.EncodeToString(selection)
	if _, _, err := p.CatalogPage(ctx, 1, encoded); err != nil {
		t.Fatal(err)
	}
	query := type4Query(host.requests[len(host.requests)-1])
	wantExt := base64.StdEncoding.EncodeToString(selection)
	if len(query["ext"]) != 1 || query.Get("ext") != wantExt ||
		query.Get("f") != string(selection) || query.Get("area") != "大陆" ||
		query.Get("token") != "1" {
		t.Fatalf("筛选双发参数 = %v, want ext %q", query, wantExt)
	}
	// 无筛选时站点 ext 仍透传（api 无预置 ext 的形态）。
	p, host = catvodType4Provider(t, map[string]any{"ext": "site-token"},
		func(HTTPRequest) (int, string) {
			return 200, `{"code":1,"list":[{"vod_id":1,"vod_name":"甲"}]}`
		})
	if _, _, err := p.CatalogPage(ctx, 1, "1"); err != nil {
		t.Fatal(err)
	}
	if got := type4Query(host.requests[len(host.requests)-1]).Get("ext"); got != "site-token" {
		t.Fatalf("无筛选 ext 透传 = %q", got)
	}
}

// 310 路I：categories 只排序不删分类。
func TestCatvodType4CategoriesSortNotDelete(t *testing.T) {
	home := `{"code":1,"class":[{"type_id":1,"type_name":"电影"},` +
		`{"type_id":2,"type_name":"剧集"},{"type_id":3,"type_name":"动漫"}],` +
		`"list":[]}`
	p, _ := catvodType4Provider(t, map[string]any{
		"categories": []string{"动漫", "不存在", "电影"},
	}, func(HTTPRequest) (int, string) { return 200, home })
	categories, err := p.Categories(context.Background(), false)
	if err != nil || len(categories) != 3 ||
		categories[0].Name != "动漫" || categories[1].Name != "电影" ||
		categories[2].Name != "剧集" {
		t.Fatalf("categories 排序不删 = %+v, %v", categories, err)
	}
}

// 310 路I：站点 header 透传接口与播放；播放 flags 以配置
// flags 判定 vip 线（普通线走播放接口，线路名保留）。
func TestCatvodType4HeaderAndConfigFlagsPlay(t *testing.T) {
	ctx := context.Background()
	detail := `{"code":1,"list":[{"vod_id":1,"vod_name":"双线剧",` +
		`"vod_play_from":"云线$$$普通线",` +
		`"vod_play_url":"第1集$vip-token$$$第1集$plain-token"}]}`
	p, host := catvodType4Provider(t, map[string]any{
		"playUrl": "https://jx.example.invalid/?url={url}",
		"flags":   []string{"云线"},
		"header":  map[string]any{"X-Site": "one", "User-Agent": "SiteUA"},
	}, func(request HTTPRequest) (int, string) {
		query := type4Query(request)
		if query.Has("play") || query.Get("ac") == "play" {
			return 200, `{"code":1,"parse":0,` +
				`"url":"https://media.example.invalid/plain.m3u8"}`
		}
		return 200, detail
	})
	detailer, ok := providerAs[LineDetailer](p)
	if !ok {
		t.Fatal("line detailer missing")
	}
	_, lines, err := detailer.DetailLines(ctx, "1")
	if err != nil || len(lines) != 2 || lines[0].Name != "云线" ||
		lines[1].Name != "普通线" {
		t.Fatalf("播放线路保留 = %+v, %v", lines, err)
	}
	// 站点 header 透传接口请求。
	if host.requests[0].Header["X-Site"] != "one" ||
		host.requests[0].Header["User-Agent"] != "SiteUA" {
		t.Fatalf("站点 header 未透传：%+v", host.requests[0].Header)
	}
	// vip 线（配置 flags 命中）：拼 playUrl 解析前缀。
	media, err := p.ResolveMedia(ctx, Task{Chapter: lines[0].Chapters[0]})
	if err != nil || !media.Parse ||
		media.URL != "https://jx.example.invalid/?url=vip-token" {
		t.Fatalf("vip 线媒体 = %+v, %v", media, err)
	}
	// 普通线（flags 未命中）：不拼解析前缀，走播放接口；
	// 站点 header 一并透传到播放头。
	media, err = p.ResolveMedia(ctx, Task{Chapter: lines[1].Chapters[0]})
	if err != nil || media.Parse ||
		media.URL != "https://media.example.invalid/plain.m3u8" {
		t.Fatalf("普通线媒体 = %+v, %v", media, err)
	}
	if media.Credentials == nil ||
		media.Credentials.Headers["X-Site"] != "one" {
		t.Fatalf("站点 header 未透传播放：%+v", media.Credentials)
	}
	// header 文本形态（"Key: Value" 多行）同样透传。
	p, host = catvodType4Provider(t, map[string]any{
		"header": "X-Line: abc\r\nUser-Agent: LineUA",
	}, func(HTTPRequest) (int, string) { return 200, type4HomeBody })
	if _, err := p.Categories(ctx, false); err != nil {
		t.Fatal(err)
	}
	if host.requests[0].Header["X-Line"] != "abc" ||
		host.requests[0].Header["User-Agent"] != "LineUA" {
		t.Fatalf("文本 header 未透传：%+v", host.requests[0].Header)
	}
}

// api_site 采集站配置格式：转 type1、paichu 排除分类进 ext、
// 同 api 去重、AV- 标限制级。此前不识别整份导入失败。
func TestCatvodApiSiteConfig(t *testing.T) {
	raw := `{"ss":1,"api_site":[
		{"name":"TV-演示资源","api":"https://demo.example.invalid/api.php/provide/vod","detail":"https://demo.example.invalid","bz":"1","paichu":"1,2,3"},
		{"name":"TV-演示资源","api":"https://demo.example.invalid/api.php/provide/vod/","detail":"","bz":"0","paichu":""},
		{"name":"AV-演示","api":"https://av.example.invalid/api.php/provide/vod","detail":"","bz":"0","paichu":""}
	]}`
	var config catvodConfig
	if err := json.Unmarshal([]byte(raw), &config); err != nil {
		t.Fatal(err)
	}
	if len(config.Sites) != 2 {
		t.Fatalf("sites = %d, want 2 after dedupe: %+v", len(config.Sites), config.Sites)
	}
	first := config.Sites[0]
	if first.Type != 1 || !first.typeSet || first.Adult {
		t.Fatalf("first site = %+v", first)
	}
	if !strings.Contains(string(first.Ext), `"excludeCategories":["1","2","3"]`) {
		t.Fatalf("paichu ext = %s", first.Ext)
	}
	if !config.Sites[1].Adult {
		t.Fatalf("AV site not marked adult: %+v", config.Sites[1])
	}
	if first.Key == config.Sites[1].Key || first.Key == "" {
		t.Fatalf("keys collide: %q %q", first.Key, config.Sites[1].Key)
	}
}
