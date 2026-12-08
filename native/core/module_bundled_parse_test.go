package core

import "testing"

// 随包内置的模块必须都能通过完整校验：清单字段、API 版本、能力声明，
// 以及 main.js 能被 goja 编译。CI 每次构建都会跑，避免同步上游模块时
// 把截断或改坏的 JS 打进安装包。
func TestBundledModulesParse(t *testing.T) {
	modules, failures := readBundledModules()
	if len(failures) > 0 {
		t.Fatalf("读取内置模块失败：%v", failures)
	}
	if len(modules) == 0 {
		t.Skip("没有内置模块")
	}
	for id, bundled := range modules {
		if _, err := parseModule(bundled.raw, bundled.code); err != nil {
			t.Errorf("内置模块 %s 无法加载：%v", id, err)
		}
	}
}
