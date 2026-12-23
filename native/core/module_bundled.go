package core

import (
	"embed"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"sort"
)

const bundledRemovedFile = ".bundled-removed.json"

//go:embed all:bundled
var embeddedModules embed.FS

var bundledModules = func() fs.FS {
	modules, err := fs.Sub(embeddedModules, "bundled")
	if err != nil {
		panic(err)
	}
	return modules
}()

type bundledModule struct {
	manifest ModuleManifest
	raw      []byte
	code     []byte
}

func readBundledModules() (map[string]bundledModule, []error) {
	entries, err := fs.ReadDir(bundledModules, ".")
	if err != nil {
		return nil, []error{err}
	}
	modules := map[string]bundledModule{}
	var failures []error
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		id := entry.Name()
		raw, err := fs.ReadFile(bundledModules, path.Join(id, moduleManifest))
		if err != nil {
			failures = append(failures, err)
			continue
		}
		code, err := fs.ReadFile(bundledModules, path.Join(id, moduleEntry))
		if err != nil {
			failures = append(failures, err)
			continue
		}
		var manifest ModuleManifest
		if err := json.Unmarshal(raw, &manifest); err != nil || manifest.ID != id || !moduleIDPattern.MatchString(id) ||
			!validModuleVersion(manifest.Version) || manifest.Adult == nil {
			failures = append(failures, errors.New("内置模块 "+id+" 的清单无效"))
			continue
		}
		modules[id] = bundledModule{manifest: manifest, raw: raw, code: code}
	}
	return modules, failures
}

func isBundledModule(id string) bool {
	info, err := fs.Stat(bundledModules, id)
	return err == nil && info.IsDir()
}

func (d *Downloader) installBundledModulesLocked() {
	modules, failures := readBundledModules()
	for _, err := range failures {
		d.recordModuleFailure("", err)
	}
	// 内置模块（红果）不能删除：旧版留下的移除标记一律忽略并清掉，
	// 已被删掉的内置模块在启动时自动装回。
	for id, module := range modules {
		_ = d.markBundledRemoved(id, false)
		if installed, err := readModuleManifest(filepath.Join(d.moduleRoot(), id)); err == nil &&
			!newerModuleVersion(module.manifest.Version, installed.manifest.Version) {
			continue
		}
		if err := d.writeModuleLocked(id, module.raw, module.code); err != nil {
			d.recordModuleFailure(id, err)
		}
	}
}

func (d *Downloader) removedBundledModules() map[string]bool {
	removed := map[string]bool{}
	raw, err := os.ReadFile(filepath.Join(d.moduleRoot(), bundledRemovedFile))
	if err != nil {
		return removed
	}
	var ids []string
	if json.Unmarshal(raw, &ids) == nil {
		for _, id := range ids {
			removed[id] = true
		}
	}
	return removed
}

func (d *Downloader) markBundledRemoved(id string, removed bool) error {
	set := d.removedBundledModules()
	if !isBundledModule(id) || set[id] == removed {
		return nil
	}
	if removed {
		set[id] = true
	} else {
		delete(set, id)
	}
	ids := make([]string, 0, len(set))
	for name := range set {
		ids = append(ids, name)
	}
	sort.Strings(ids)
	raw, err := json.Marshal(ids)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(d.moduleRoot(), 0o700); err != nil {
		return err
	}
	// 原子替换：直接 WriteFile 截断窗口崩溃会留坏 JSON，
	// 移除标记整体失效。
	return writeFileAtomic(filepath.Join(d.moduleRoot(), bundledRemovedFile), raw, 0o600)
}

// validModuleVersion 版本须可解析为数字段（v 前缀、少段、
// 后缀都认，见 parseModuleVersionParts）：完全不可解析的
// 内置清单在读入时拒绝，不让 newerModuleVersion 永远比不
// 出新旧、云更新与装回逻辑静默失效。
func validModuleVersion(version string) bool {
	return parseModuleVersionParts(version) != nil
}

func newerModuleVersion(candidate, current string) bool {
	next := parseModuleVersionParts(candidate)
	installed := parseModuleVersionParts(current)
	if next == nil || installed == nil {
		return false
	}
	for len(next) < len(installed) {
		next = append(next, 0)
	}
	for len(installed) < len(next) {
		installed = append(installed, 0)
	}
	return slices.Compare(next, installed) > 0
}

func bundledIndexEntries() []moduleIndexEntry {
	modules, _ := readBundledModules()
	entries := make([]moduleIndexEntry, 0, len(modules))
	for _, module := range modules {
		adult := module.manifest.Adult != nil && *module.manifest.Adult
		entries = append(entries, moduleIndexEntry{ID: module.manifest.ID, Name: module.manifest.Name, Version: module.manifest.Version,
			Description: module.manifest.Description, API: module.manifest.API, Adult: adult, RequiresLogin: module.manifest.RequiresLogin, Bundled: true})
	}
	sort.Slice(entries, func(a, b int) bool { return entries[a].ID < entries[b].ID })
	return entries
}

// restoreBundledModuleLocked 把随包内置的模块重新写回磁盘并注册。
// 用于内置模块被同名第三方模块替换后又被卸载的场景，保证默认站源可以回到原版。
func (d *Downloader) restoreBundledModuleLocked(id string) error {
	modules, failures := readBundledModules()
	for _, err := range failures {
		d.recordModuleFailure(id, err)
	}
	module, ok := modules[id]
	if !ok {
		return errors.New("安装包里没有内置模块 " + id)
	}
	if err := d.markBundledRemoved(id, false); err != nil {
		return err
	}
	if err := d.writeModuleLocked(id, module.raw, module.code); err != nil {
		return err
	}
	restored, err := readModule(filepath.Join(d.moduleRoot(), id))
	if err != nil {
		return err
	}
	d.replaceModuleLocked(restored)
	return nil
}
