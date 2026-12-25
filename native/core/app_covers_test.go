package core

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestNativeDecodeCoverSingleByteXOR(t *testing.T) {
	png := append([]byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}, bytes.Repeat([]byte{0x42, 0x19, 0xef}, 120)...)
	key := byte(0x5a)
	encrypted := make([]byte, len(png)+1)
	encrypted[0] = key
	for index, value := range png {
		encrypted[index+1] = value ^ key
	}
	snapshot := append([]byte(nil), encrypted...)

	decoded := nativeDecodeCover(encrypted)
	if !bytes.Equal(decoded, png) {
		t.Fatalf("decoded png mismatch: got len %d, want len %d", len(decoded), len(png))
	}
	if !bytes.Equal(encrypted, snapshot) {
		t.Fatalf("nativeDecodeCover mutated input slice")
	}

	webp := append([]byte("RIFF\x24\x00\x00\x00WEBP"), bytes.Repeat([]byte{0x7c}, 20)...)
	webpEncrypted := make([]byte, len(webp)+1)
	webpEncrypted[0] = 0xc3
	for index, value := range webp {
		webpEncrypted[index+1] = value ^ 0xc3
	}
	if got := nativeDecodeCover(webpEncrypted); !bytes.Equal(got, webp) {
		t.Fatalf("decoded webp mismatch")
	}
}

func TestNativeDecodeCoverSingleByteXORRejectsInvalidOrTooShort(t *testing.T) {
	shortJPEG := []byte{0x33, 0xff ^ 0x33, 0xd8 ^ 0x33, 0xff ^ 0x33, 0x01, 0x02}
	if got := nativeDecodeCover(shortJPEG); !bytes.Equal(got, shortJPEG) {
		t.Fatalf("expected short payload to fall back unchanged")
	}

	garbage := bytes.Repeat([]byte{0x11, 0x22, 0x33, 0x44}, 16)
	if got := nativeDecodeCover(garbage); !bytes.Equal(got, garbage) {
		t.Fatalf("expected unrecognized payload to fall back unchanged")
	}
}

func TestNativeDecodeCoverDeclaredTakesPrecedenceOverSingleByteXOR(t *testing.T) {
	xorKey := []byte("2019ysapp7527")
	collision := make([]byte, 32)
	collision[0] = 0xaa
	collision[1] = 0xff ^ collision[0]
	collision[2] = 0xd8 ^ collision[0]
	collision[3] = 0xff ^ collision[0]
	want := make([]byte, len(collision))
	for index := 0; index < 4; index++ {
		want[index] = collision[index] ^ xorKey[index]
	}
	copy(want[4:12], "ftypavif")
	for index := 12; index < len(want); index++ {
		want[index] = byte(index)
	}
	for index := 4; index < len(collision); index++ {
		collision[index] = want[index] ^ xorKey[index%len(xorKey)]
	}

	rules := []CoverDecrypt{{
		Type:  "xor",
		Key:   hex.EncodeToString(xorKey),
		Limit: 100,
	}}
	if got := nativeDecodeCoverWith(collision, rules); !bytes.Equal(got, want) {
		t.Fatalf("expected declared XOR rule to win over single-byte XOR fallback")
	}
}

func TestNativeDecodeCoverDeclaredAESECB(t *testing.T) {
	sample := []byte{
		0x59, 0x3a, 0xb2, 0xa1, 0x96, 0xed, 0x0a, 0x21, 0x9a, 0x12, 0x79, 0x6b, 0x4a, 0xbf, 0x0b, 0x62,
		0xc6, 0xb9, 0x66, 0x93, 0x02, 0xf1, 0xd0, 0x72, 0x4a, 0x79, 0x28, 0x30, 0xf3, 0x09, 0xec, 0x06,
	}
	rules := []CoverDecrypt{{
		Type:    "aes-ecb",
		Key:     hex.EncodeToString([]byte("525202f9149e061d")),
		Padding: "none",
	}}
	snapshot := append([]byte(nil), sample...)
	decoded := nativeDecodeCoverWith(sample, rules)
	if !nativeIsCoverImage(decoded) || !bytes.HasPrefix(decoded, []byte{0xff, 0xd8, 0xff}) {
		t.Fatalf("ECB sample did not decode to JPEG: head=%x", decoded[:min(4, len(decoded))])
	}
	if !bytes.Equal(sample, snapshot) {
		t.Fatalf("nativeDecodeCoverWith mutated ECB input slice")
	}
	if got := nativeDecodeCover(sample); bytes.HasPrefix(got, []byte{0xff, 0xd8, 0xff}) {
		t.Fatalf("undeclared ECB cover should not decode")
	}

	png := append([]byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}, bytes.Repeat([]byte{0x31, 0x57, 0x9b, 0xdf}, 98)...)
	block, err := aes.NewCipher([]byte("525202f9149e061d"))
	if err != nil {
		t.Fatalf("new ecb cipher: %v", err)
	}
	encrypted := make([]byte, len(png))
	for offset := 0; offset < len(png); offset += aes.BlockSize {
		block.Encrypt(encrypted[offset:offset+aes.BlockSize], png[offset:offset+aes.BlockSize])
	}
	if got := nativeDecodeCoverWith(encrypted, rules); !bytes.Equal(got, png) {
		t.Fatalf("large ECB payload mismatch: got len %d, want len %d", len(got), len(png))
	}

	unaligned := append(append([]byte(nil), sample...), 0x00)
	if got := nativeDecodeCoverWith(unaligned, rules); !bytes.Equal(got, unaligned) {
		t.Fatalf("expected non-block-aligned payload to fall back unchanged")
	}
}

func TestNativeDecodeCoverDeclaredAESCBC(t *testing.T) {
	jpeg := append([]byte{0xff, 0xd8, 0xff, 0xe0}, bytes.Repeat([]byte{0x2a, 0x7f, 0x01}, 120)...)
	key := []byte("0123456789abcdef")
	iv := []byte("fedcba9876543210")
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatal(err)
	}
	padded := append([]byte(nil), jpeg...)
	pad := aes.BlockSize - len(padded)%aes.BlockSize
	for range pad {
		padded = append(padded, byte(pad))
	}
	encrypted := make([]byte, len(padded))
	cipher.NewCBCEncrypter(block, iv).CryptBlocks(encrypted, padded)

	rules := []CoverDecrypt{{
		Type:    "aes-cbc",
		Key:     hex.EncodeToString(key),
		IV:      hex.EncodeToString(iv),
		Padding: "pkcs7",
	}}
	if got := nativeDecodeCoverWith(encrypted, rules); !bytes.Equal(got, jpeg) {
		t.Fatalf("declared aes-cbc cover mismatch: got len %d, want len %d", len(got), len(jpeg))
	}
	salted := append([]byte("Salted__12345678"), encrypted...)
	if got := nativeDecodeCoverWith(salted, rules); !bytes.Equal(got, jpeg) {
		t.Fatalf("declared salted aes-cbc cover mismatch: got len %d, want len %d", len(got), len(jpeg))
	}
	if got := nativeDecodeCover(encrypted); bytes.Equal(got, jpeg) {
		t.Fatalf("undeclared cover should not decode with module key")
	}
	bad := []CoverDecrypt{{Type: "aes-cbc", Key: "00112233445566778899aabbccddeeff", IV: rules[0].IV, Padding: "pkcs7"}}
	if got := nativeDecodeCoverWith(encrypted, bad); bytes.Equal(got, jpeg) {
		t.Fatalf("wrong key should not decode cover")
	}
}

func TestNativeDecodeCoverDeclaredXORAndTextXORAndMultiRule(t *testing.T) {
	jpeg := append([]byte{0xff, 0xd8, 0xff, 0xe0}, bytes.Repeat([]byte{0x13, 0x57, 0x9b, 0xdf}, 90)...)
	xorKey := []byte("2019ysapp7527")
	xorEncrypted := append([]byte(nil), jpeg...)
	for index := 0; index < min(100, len(xorEncrypted)); index++ {
		xorEncrypted[index] ^= xorKey[index%len(xorKey)]
	}
	xorRule := CoverDecrypt{Type: "xor", Key: hex.EncodeToString(xorKey), Limit: 100}
	if got := nativeDecodeCoverWith(xorEncrypted, []CoverDecrypt{xorRule}); !bytes.Equal(got, jpeg) {
		t.Fatalf("declared xor cover mismatch: got len %d, want len %d", len(got), len(jpeg))
	}
	if got := nativeDecodeCover(xorEncrypted); bytes.Equal(got, jpeg) {
		t.Fatalf("undeclared xor cover should not decode")
	}

	png := append([]byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}, bytes.Repeat([]byte{0x22, 0x33}, 80)...)
	dataURL := []byte("data:image/png;base64," + base64.StdEncoding.EncodeToString(png))
	textEncrypted := append([]byte(nil), dataURL...)
	for index := 0; index < min(4096, len(textEncrypted)); index++ {
		textEncrypted[index] ^= 0x12
	}
	textRule := CoverDecrypt{Type: "text-xor", Key: "12", Limit: 4096}
	if got := nativeDecodeCoverWith(textEncrypted, []CoverDecrypt{textRule}); !bytes.Equal(got, png) {
		t.Fatalf("declared text-xor cover mismatch: got len %d, want len %d", len(got), len(png))
	}
	if got := nativeDecodeCover(textEncrypted); bytes.Equal(got, png) {
		t.Fatalf("undeclared text-xor cover should not decode")
	}

	multi := []CoverDecrypt{textRule, xorRule}
	if got := nativeDecodeCoverWith(xorEncrypted, multi); !bytes.Equal(got, jpeg) {
		t.Fatalf("multi-rule cover decrypt failed on second rule")
	}
}

func TestCoverDecryptCapabilityAndRuleValidation(t *testing.T) {
	if _, caps, err := parseModuleManifest([]byte(`{"id":"demo","name":"Demo","version":"2.0.0","runtime":"js","api":2,"adult":false,"hosts":["example.com"],"capabilities":["coverDecrypt"]}`)); err != nil || !caps[reflect.TypeFor[CoverDecryptProvider]()] {
		t.Fatalf("api 2 coverDecrypt capability rejected: err=%v caps=%v", err, caps)
	}
	if _, _, err := parseModuleManifest([]byte(`{"id":"demo","name":"Demo","version":"1.0.0","runtime":"js","api":1,"adult":false,"hosts":["example.com"],"capabilities":["coverDecrypt"]}`)); err == nil {
		t.Fatalf("api 1 coverDecrypt capability should be rejected")
	}

	var single CoverDecryptList
	if err := json.Unmarshal([]byte(`{"type":"aes-cbc","key":"30313233343536373839616263646566","iv":"66656463626139383736353433323130"}`), &single); err != nil {
		t.Fatalf("unmarshal single rule: %v", err)
	}
	if err := validateCoverDecryptRules(single); err != nil {
		t.Fatalf("valid single rule rejected: %v", err)
	}
	if len(single) != 1 || single[0].block == nil || len(single[0].ivBytes) != aes.BlockSize {
		t.Fatalf("single rule was not pre-initialized: %+v", single)
	}

	var list CoverDecryptList
	if err := json.Unmarshal([]byte(`[{"type":"xor","key":"32303139","limit":100},{"type":"aes-ecb","key":"35323532303266393134396530363164","padding":"none"},{"type":"text-xor","key":"12","limit":4096}]`), &list); err != nil {
		t.Fatalf("unmarshal list rule: %v", err)
	}
	if err := validateCoverDecryptRules(list); err != nil {
		t.Fatalf("valid list rule rejected: %v", err)
	}
	if len(list) != 3 || list[1].block == nil || len(list[0].keyBytes) != 4 || len(list[2].keyBytes) != 1 {
		t.Fatalf("list rule was not pre-initialized: %+v", list)
	}

	var empty CoverDecryptList
	if err := json.Unmarshal([]byte(`null`), &empty); err != nil || len(empty) != 0 {
		t.Fatalf("null rule should unmarshal to empty: err=%v len=%d", err, len(empty))
	}
	if err := json.Unmarshal([]byte(`[]`), &empty); err == nil {
		t.Fatalf("empty array should be rejected")
	}

	invalidCases := []string{
		`{"type":"unknown","key":"12"}`,
		`{"type":"aes-cbc","key":"xyz","iv":"66656463626139383736353433323130"}`,
		`{"type":"aes-cbc","key":"30313233343536373839616263646566","iv":"00"}`,
		`{"type":"aes-cbc","key":"30313233343536373839616263646566","iv":"66656463626139383736353433323130","padding":"zero"}`,
		`{"type":"aes-ecb","key":"30313233343536373839616263646566","iv":"66656463626139383736353433323130"}`,
		`{"type":"xor","key":"","limit":100}`,
		`{"type":"xor","key":"12","limit":-1}`,
		`{"type":"text-xor","key":"1234"}`,
		`[{"type":"xor","key":"12"},{"type":"xor","key":"13"},{"type":"xor","key":"14"},{"type":"xor","key":"15"},{"type":"xor","key":"16"}]`,
	}
	for _, raw := range invalidCases {
		var parsed CoverDecryptList
		if err := json.Unmarshal([]byte(raw), &parsed); err == nil {
			if err = validateCoverDecryptRules(parsed); err == nil {
				t.Fatalf("invalid rule accepted: %s", raw)
			}
		}
	}
}

func TestCoverCacheUsesJSModuleCoverDecryptAndIDFallback(t *testing.T) {
	png := append([]byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}, bytes.Repeat([]byte{0x44, 0x55}, 40)...)
	xorKey := []byte("cover-test-key")
	encrypted := append([]byte(nil), png...)
	for index := range encrypted {
		encrypted[index] ^= xorKey[index%len(xorKey)]
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write(encrypted)
	}))
	defer server.Close()

	const sourceID = "cover_decrypt_js_test"
	manifest := `{"id":"` + sourceID + `","name":"CoverTest","version":"2.0.0","runtime":"js","api":2,"adult":false,"hosts":["example.com"],"capabilities":["coverDecrypt"]}`
	code := `module.exports = {
		categories() { return []; },
		catalogPage() { return { items: [], hasMore: false }; },
		detail() { return { drama: {}, chapters: [] }; },
		resolveMedia() { return { url: "" }; },
		coverDecrypt(address) {
			if (address.indexOf("/none.jpg") >= 0) return null;
			return { type: "xor", key: "` + hex.EncodeToString(xorKey) + `" };
		}
	};`
	module, err := parseModule([]byte(manifest), []byte(code))
	if err != nil {
		t.Fatal(err)
	}
	Register(module.descriptor(), module.provider)
	t.Cleanup(func() { Unregister(sourceID) })

	downloader := &Downloader{client: server.Client()}
	cache := newNativeCoverCache(t.TempDir(), downloader)
	got, err := cache.loadMemory(context.Background(), LibraryDrama{
		ID:    sourceID + ":42",
		Cover: server.URL + "/poster.jpg",
	}, true)
	if err != nil {
		t.Fatalf("loadMemory with JS coverDecrypt failed: %v", err)
	}
	if !bytes.Equal(got, png) {
		t.Fatalf("decoded cover mismatch: got len %d, want len %d", len(got), len(png))
	}

	if _, err := cache.loadMemory(context.Background(), LibraryDrama{
		ID:    sourceID + ":43",
		Cover: server.URL + "/none.jpg",
	}, true); err == nil {
		t.Fatalf("expected encrypted cover to fail when coverDecrypt returns null")
	}
}

func TestCachedPathsPromotesLegacyHEICAndKeepsMigratedEntry(t *testing.T) {
	cacheDir := t.TempDir()
	downloader := &Downloader{}
	cache := newNativeCoverCache(cacheDir, downloader)
	if err := os.MkdirAll(cache.directory, 0700); err != nil {
		t.Fatal(err)
	}
	drama := LibraryDrama{
		ID:     "hongguo:1",
		Source: "hongguo",
		Cover:  "https://example.com/a.heic",
	}
	key, _, _, ok := cache.coverKey(drama)
	if !ok {
		t.Fatal("coverKey failed")
	}
	heicBytes := append([]byte{0, 0, 0, 24, 'f', 't', 'y', 'p', 'h', 'e', 'i', 'c'}, make([]byte, 20)...)
	imgPath := filepath.Join(cache.directory, key+".img")
	if err := os.WriteFile(imgPath, heicBytes, 0600); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	cache.scanned = true
	cache.entries[key] = nativeCoverEntry{
		size:      int64(len(heicBytes)),
		updatedAt: now,
		usedAt:    now,
		heic:      false,
		heicKnown: false,
	}
	cache.size = int64(len(heicBytes))

	if paths := cache.cachedPaths([]LibraryDrama{drama}); len(paths) != 0 {
		t.Fatalf("HEIC cover should not be returned as direct img path: %v", paths)
	}
	if _, err := os.Stat(filepath.Join(cache.directory, key+".heic")); err != nil {
		t.Fatalf("expected legacy HEIC .img to be renamed to .heic: %v", err)
	}
	if entry, exists := cache.entries[key]; !exists || !entry.heic || !entry.heicKnown {
		t.Fatalf("unexpected entry after promotion: exists=%v entry=%+v", exists, entry)
	}

	cache.entries[key] = nativeCoverEntry{
		size:      int64(len(heicBytes)),
		updatedAt: now,
		usedAt:    now,
		heic:      false,
		heicKnown: false,
	}
	if paths := cache.cachedPaths([]LibraryDrama{drama}); len(paths) != 0 {
		t.Fatalf("migrated HEIC cover should not be returned as img path: %v", paths)
	}
	if entry, exists := cache.entries[key]; !exists || !entry.heic || !entry.heicKnown {
		t.Fatalf("concurrently migrated HEIC entry should not be dropped: exists=%v entry=%+v", exists, entry)
	}
}

// 图片缓存分档：低档预算下发后立即淘汰超额磁盘/内存封面，
// 异常数值钳制不把缓存清零。
func TestCoverCacheApplyBudgetPrunes(t *testing.T) {
	cache := newNativeCoverCache(t.TempDir(), &Downloader{})
	if err := os.MkdirAll(cache.directory, 0700); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	// 3 张磁盘封面各 10MB（文件真实落盘，淘汰要删文件）。
	for i, key := range []string{
		strings.Repeat("a", 64), strings.Repeat("b", 64), strings.Repeat("c", 64),
	} {
		path := cache.coverPath(key, false)
		if err := os.WriteFile(path, make([]byte, 10<<20), 0600); err != nil {
			t.Fatal(err)
		}
		cache.entries[key] = nativeCoverEntry{
			size: 10 << 20, updatedAt: now, usedAt: now.Add(time.Duration(i) * time.Minute),
		}
		cache.size += 10 << 20
	}
	cache.memory["m1"] = nativeMemoryCover{data: make([]byte, 6<<20), usedAt: now}
	cache.memory["m2"] = nativeMemoryCover{data: make([]byte, 6<<20), usedAt: now.Add(time.Minute)}
	cache.memorySize = 12 << 20

	// 低档：磁盘 16MB（钳制下限）/内存 8MB。
	cache.applyBudget(16<<20, 600, 8<<20, 80)
	if cache.limit != 16<<20 || cache.memoryLimit != 8<<20 {
		t.Fatalf("预算未生效 limit=%d memoryLimit=%d", cache.limit, cache.memoryLimit)
	}
	if cache.size > cache.limit {
		t.Fatalf("磁盘封面未淘汰到预算内 size=%d limit=%d", cache.size, cache.limit)
	}
	if cache.memorySize > cache.memoryLimit {
		t.Fatalf("内存封面未淘汰到预算内 size=%d limit=%d", cache.memorySize, cache.memoryLimit)
	}
	// 异常下发钳制：0 回退默认、超大钳到上限，不清零。
	cache.applyBudget(0, 0, 0, 0)
	if cache.limit != nativeCoverCacheBytes || cache.memoryLimit != nativeCoverMemoryBytes {
		t.Fatalf("零预算应回退默认 limit=%d memoryLimit=%d", cache.limit, cache.memoryLimit)
	}
	cache.applyBudget(1<<40, 1<<30, 1<<40, 1<<30)
	if cache.limit != 1<<30 || cache.entriesLimit != 10000 {
		t.Fatalf("超大预算应钳制 limit=%d entries=%d", cache.limit, cache.entriesLimit)
	}
}

// 305 封面键：去 query 签名后签名轮换仍同键；同 path 不同剧
// 靠 id 前缀区分不误命中；路径变了按 id 前缀兜底旧封面；
// 旧键存量精确兜底。无 id 退回旧键。
func TestCoverKeyStripsQuerySignatureAndScopesByID(t *testing.T) {
	cache := newNativeCoverCache(t.TempDir(), &Downloader{})
	keyOf := func(drama LibraryDrama) string {
		key, _, _, ok := cache.coverKey(drama)
		if !ok {
			t.Fatalf("coverKey failed for %+v", drama)
		}
		if len(key) != 64 {
			t.Fatalf("key len = %d, want 64: %s", len(key), key)
		}
		return key
	}
	base := LibraryDrama{
		ID: "hongguo:1", Source: "hongguo",
		Cover: "https://cdn.example.com/poster/a.jpg?sign=old&expires=1",
	}
	signed := base
	signed.Cover = "https://cdn.example.com/poster/a.jpg?sign=new&expires=2#frag"
	if keyOf(base) != keyOf(signed) {
		t.Fatal("签名 query 变化不应改变封面键")
	}
	other := base
	other.ID = "hongguo:2"
	if keyOf(base) == keyOf(other) {
		t.Fatal("同 path 不同剧不应同键（防误命中）")
	}
	if coverIDPrefix("hongguo", base.ID) == coverIDPrefix("hongguo", other.ID) {
		t.Fatal("同 path 不同剧 id 前缀不应相同")
	}
	moved := base
	moved.Cover = "https://cdn2.example.com/other/b.jpg?sign=x"
	if keyOf(base) == keyOf(moved) {
		t.Fatal("path 变化应换键（靠前缀兜底而非同键）")
	}
	if !strings.HasPrefix(keyOf(moved), coverIDPrefix("hongguo", base.ID)) {
		t.Fatal("同剧换 path 后键应保留 id 前缀供兜底")
	}
	noID := LibraryDrama{Source: "hongguo", Cover: base.Cover}
	_, cover, referer, ok := cache.coverKey(noID)
	if !ok || keyOf(noID) != coverKeyDigest("hongguo", cover, referer) {
		t.Fatal("无 id 应退回旧键")
	}
	if coverIDPrefix("hongguo", "") != "" {
		t.Fatal("无 id 不应有前缀兜底")
	}
}

func TestCoverCacheIDPrefixAndLegacyFallback(t *testing.T) {
	cache := newNativeCoverCache(t.TempDir(), &Downloader{})
	if err := os.MkdirAll(cache.directory, 0700); err != nil {
		t.Fatal(err)
	}
	cache.scanned = true
	now := time.Now()
	seed := func(key string, updatedAt time.Time) string {
		data := []byte("fake-jpeg-" + key[:8])
		path := cache.coverPath(key, false)
		if err := os.WriteFile(path, data, 0600); err != nil {
			t.Fatal(err)
		}
		cache.entries[key] = nativeCoverEntry{
			size: int64(len(data)), updatedAt: updatedAt,
			usedAt: updatedAt, heicKnown: true,
		}
		cache.size += int64(len(data))
		return path
	}

	// 同剧旧路径封面在缓存里，新地址签名+path 都变了：
	// cachedPaths 与 loadAddress 都应按 id 前缀兜底命中，
	// loadAddress 不走网络（Downloader 无 client 也能返回）。
	oldDrama := LibraryDrama{
		ID: "hongguo:7", Source: "hongguo",
		Cover: "https://cdn.example.com/old.jpg?sign=1",
	}
	oldKey, _, _, ok := cache.coverKey(oldDrama)
	if !ok {
		t.Fatal("coverKey failed")
	}
	oldPath := seed(oldKey, now)
	newDrama := oldDrama
	newDrama.Cover = "https://cdn2.example.com/new.jpg?sign=2"
	paths := cache.cachedPaths([]LibraryDrama{newDrama})
	if paths[newDrama.ID+"\x00"+newDrama.Cover] != oldPath {
		t.Fatalf("cachedPaths 未按 id 前缀兜底: %v", paths)
	}
	gotPath, gotKey, err := cache.loadAddress(context.Background(), newDrama, false)
	if err != nil || gotPath != oldPath || gotKey != oldKey {
		t.Fatalf("loadAddress 未按 id 前缀兜底: path=%s key=%s err=%v", gotPath, gotKey, err)
	}
	// 别的剧同 path 不能蹭这张封面。
	stranger := LibraryDrama{
		ID: "hongguo:8", Source: "hongguo",
		Cover: "https://cdn.example.com/old.jpg?sign=9",
	}
	if paths := cache.cachedPaths([]LibraryDrama{stranger}); len(paths) != 0 {
		t.Fatalf("同 path 不同剧误命中: %v", paths)
	}

	// 旧键存量：升级前按 source+完整 URL+referer 落的盘，
	// 签名未变时精确兜底命中，不重下。
	legacyDrama := LibraryDrama{
		ID: "hongguo:9", Source: "hongguo",
		Cover: "https://cdn.example.com/legacy.jpg?sign=1",
	}
	_, cover, referer, ok := cache.coverKey(legacyDrama)
	if !ok {
		t.Fatal("coverKey failed")
	}
	legacyPath := seed(coverKeyDigest("hongguo", cover, referer), now)
	paths = cache.cachedPaths([]LibraryDrama{legacyDrama})
	if paths[legacyDrama.ID+"\x00"+legacyDrama.Cover] != legacyPath {
		t.Fatalf("cachedPaths 未命中旧键存量: %v", paths)
	}

	// 前缀兜底取同剧最新一张，过期条目不兜底。
	staleDrama := LibraryDrama{
		ID: "hongguo:10", Source: "hongguo",
		Cover: "https://cdn.example.com/stale.jpg",
	}
	staleKey, _, _, _ := cache.coverKey(staleDrama)
	seed(staleKey, now.Add(-nativeCoverTTL-time.Hour))
	movedStale := staleDrama
	movedStale.Cover = "https://cdn.example.com/stale2.jpg"
	if paths := cache.cachedPaths([]LibraryDrama{movedStale}); len(paths) != 0 {
		t.Fatalf("过期封面不应前缀兜底: %v", paths)
	}
}

// 前缀兜底新旧优先于 HEIC：更新的 HEIC 新海报不能被
// 更旧的非 HEIC 旧海报压住（305 自查 F3）；同龄时才
// 偏好已知非 HEIC（列表可直出 .img）。
func TestBestCoverKeyPrefixRecencyBeatsHEIC(t *testing.T) {
	cache := newNativeCoverCache(t.TempDir(), &Downloader{})
	now := time.Now()
	prefix := "abcd1234"
	seed := func(key string, updatedAt time.Time, heic bool) {
		cache.entries[key] = nativeCoverEntry{
			size: 10, updatedAt: updatedAt, usedAt: updatedAt,
			heic: heic, heicKnown: true,
		}
	}
	// 旧非 HEIC + 新 HEIC：取新的 HEIC，不出旧海报。
	seed(prefix+"old-jpeg", now.Add(-time.Hour), false)
	seed(prefix+"new-heic", now, true)
	if got := cache.bestCoverKeyLocked("miss", "", prefix, now); got != prefix+"new-heic" {
		t.Fatalf("更新的 HEIC 应胜过更旧的非 HEIC: %s", got)
	}
	// 旧 HEIC + 新非 HEIC：照样取新的。
	seed(prefix+"newer-jpeg", now.Add(time.Minute), false)
	if got := cache.bestCoverKeyLocked("miss", "", prefix, now.Add(2*time.Minute)); got != prefix+"newer-jpeg" {
		t.Fatalf("更新的非 HEIC 应胜过更旧的 HEIC: %s", got)
	}
	// 同龄 tie-break：已知非 HEIC 胜。
	cache.entries = map[string]nativeCoverEntry{}
	seed(prefix+"same-heic", now, true)
	seed(prefix+"same-jpeg", now, false)
	if got := cache.bestCoverKeyLocked("miss", "", prefix, now); got != prefix+"same-jpeg" {
		t.Fatalf("同龄应偏好已知非 HEIC: %s", got)
	}
}

// 海报 @后缀头解析保留：311 只剥后缀丢头值，防盗链图必挂。
func TestParseCoverSuffixHeaders(t *testing.T) {
	headers := parseCoverSuffixHeaders(
		"https://img.example.invalid/a.jpg@Referer=https://site.example.invalid/@User-Agent=DemoUA@Cookie=a=b")
	if headers["Referer"] != "https://site.example.invalid/" ||
		headers["User-Agent"] != "DemoUA" || headers["Cookie"] != "a=b" {
		t.Fatalf("headers = %+v", headers)
	}
	if got := parseCoverSuffixHeaders("https://img.example.invalid/a@2x.jpg"); got != nil {
		t.Fatalf("plain cover headers = %+v", got)
	}
}
