package core

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

// 309 路E：懒编译失败不缓存。文件暂缺/语法错后修好，
// 同一模块实例下次调用应重读重编成功，不必重启；
// 成功后缓存复用（改坏文件也不影响已编译程序）。
func TestCompiledProgramFailureNotCached309(t *testing.T) {
	directory := t.TempDir()
	module := &jsModule{
		manifest:  ModuleManifest{ID: "retry309", Runtime: moduleRuntimeJS},
		directory: directory,
	}
	if _, err := module.compiledProgram(); err == nil {
		t.Fatal("missing entry should fail")
	}
	entry := filepath.Join(directory, moduleEntry)
	if err := os.WriteFile(entry, []byte("exports.x = ;"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := module.compiledProgram(); err == nil {
		t.Fatal("syntax error should fail")
	}
	if err := os.WriteFile(entry, []byte("exports.x = 1;"), 0o600); err != nil {
		t.Fatal(err)
	}
	program, err := module.compiledProgram()
	if err != nil || program == nil {
		t.Fatalf("fixed entry should compile on retry: %v", err)
	}
	if err := os.WriteFile(entry, []byte("exports.x = ;"), 0o600); err != nil {
		t.Fatal(err)
	}
	again, err := module.compiledProgram()
	if err != nil || again != program {
		t.Fatalf("success should stay cached: %v", err)
	}
}

// 309 路E：模块落盘原子换位。更新保留本地持久化与
// 刷新戳 mtime，暂存/退位目录不残留；换位崩溃残留
// （旧版退位、新版未就位）恢复时搬回旧版，新版已
// 就位时清退位旧版。
func TestWriteModuleAtomicSwapAndRecovery309(t *testing.T) {
	d := &Downloader{cfg: Config{dataDir: t.TempDir()}}
	manifest := func(version string) []byte {
		return []byte(`{"id":"atomic309","name":"原子","version":"` + version +
			`","runtime":"js","api":1,"hosts":[],"capabilities":[]}`)
	}
	loadedModules.Lock()
	defer loadedModules.Unlock()
	if err := d.writeModuleLocked("atomic309", manifest("1.0.0"),
		[]byte("exports.v = 1;")); err != nil {
		t.Fatal(err)
	}
	target := filepath.Join(d.moduleRoot(), "atomic309")
	local := []byte(`{"catvod:token":"keep"}`)
	if err := os.WriteFile(filepath.Join(target, catvodLocalFile), local, 0o600); err != nil {
		t.Fatal(err)
	}
	stamp := filepath.Join(target, ".catvod-checked")
	old := time.Now().Add(-48 * time.Hour).Truncate(time.Second)
	if err := os.WriteFile(stamp, []byte("checked"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(stamp, old, old); err != nil {
		t.Fatal(err)
	}
	if err := d.writeModuleLocked("atomic309", manifest("2.0.0"),
		[]byte("exports.v = 2;")); err != nil {
		t.Fatal(err)
	}
	module, err := readModule(target)
	if err != nil || module.manifest.Version != "2.0.0" {
		t.Fatalf("updated module = %+v, %v", module, err)
	}
	kept, err := os.ReadFile(filepath.Join(target, catvodLocalFile))
	if err != nil || string(kept) != string(local) {
		t.Fatalf("local persistence lost: %q, %v", kept, err)
	}
	info, err := os.Stat(stamp)
	if err != nil || !info.ModTime().Equal(old) {
		t.Fatalf("stamp mtime not preserved: %v, %v", info, err)
	}
	for _, leftover := range []string{".atomic309.installing", ".atomic309.retired"} {
		if _, err := os.Stat(filepath.Join(d.moduleRoot(), leftover)); !os.IsNotExist(err) {
			t.Fatalf("leftover %s remains", leftover)
		}
	}

	// 崩溃模拟：旧版已退位、新版未就位 → 恢复搬回旧版。
	retired := filepath.Join(d.moduleRoot(), ".atomic309.retired")
	if err := os.Rename(target, retired); err != nil {
		t.Fatal(err)
	}
	d.recoverModuleSwapsLocked()
	module, err = readModule(target)
	if err != nil || module.manifest.Version != "2.0.0" {
		t.Fatalf("retired module not restored: %+v, %v", module, err)
	}
	// 新版已就位、退位旧版残留 → 清退位，不动现行版。
	if err := os.MkdirAll(retired, 0o700); err != nil {
		t.Fatal(err)
	}
	staging := filepath.Join(d.moduleRoot(), ".atomic309.installing")
	if err := os.MkdirAll(staging, 0o700); err != nil {
		t.Fatal(err)
	}
	d.recoverModuleSwapsLocked()
	for _, leftover := range []string{retired, staging} {
		if _, err := os.Stat(leftover); !os.IsNotExist(err) {
			t.Fatalf("leftover %s not cleaned", leftover)
		}
	}
	if _, err := readModule(target); err != nil {
		t.Fatalf("current module damaged by recovery: %v", err)
	}
}
