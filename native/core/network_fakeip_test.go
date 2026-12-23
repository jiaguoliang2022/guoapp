package core

import (
	"context"
	"net"
	"net/netip"
	"testing"
)

// 软路由 fake-ip 下域名解析到 198.18.0.0/15 应放行拨号；字面量
// 198.18.x、解析到私网/环回仍拦截；DoH 校验口径不变。
func TestDialPublicSafeFakeIPResolvedAllowedLiteralBlocked(t *testing.T) {
	originalLookup := lookupNetIPForDial
	t.Cleanup(func() { lookupNetIPForDial = originalLookup })

	var dialed []string
	base := func(_ context.Context, _, address string) (net.Conn, error) {
		dialed = append(dialed, address)
		client, server := net.Pipe()
		_ = server.Close()
		return client, nil
	}
	dial := dialPublicSafeContext(base)
	ctx := withPublicNetworkOnly(context.Background())

	resolveTo := func(addresses ...string) {
		lookupNetIPForDial = func(context.Context, string) ([]netip.Addr, error) {
			resolved := make([]netip.Addr, 0, len(addresses))
			for _, value := range addresses {
				resolved = append(resolved, netip.MustParseAddr(value))
			}
			return resolved, nil
		}
	}

	// 域名解析到 fake-ip 段两端（198.18.0.0/15 覆盖 .18 与 .19）放行，
	// 且拨号目标就是解析出的合成地址（软路由据此按域名接管）。
	for _, fakeIP := range []string{"198.18.0.5", "198.19.255.254"} {
		dialed = nil
		resolveTo(fakeIP)
		conn, err := dial(ctx, "tcp", "example.com:443")
		if err != nil {
			t.Fatalf("域名解析到 fake-ip %s 应放行: %v", fakeIP, err)
		}
		_ = conn.Close()
		if len(dialed) != 1 || dialed[0] != fakeIP+":443" {
			t.Fatalf("fake-ip %s 拨号目标 = %v", fakeIP, dialed)
		}
	}

	// 域名解析到普通公网照常放行（回归）。
	dialed = nil
	resolveTo("93.184.216.34")
	conn, err := dial(ctx, "tcp", "example.com:443")
	if err != nil {
		t.Fatalf("域名解析到公网应放行: %v", err)
	}
	_ = conn.Close()
	if len(dialed) != 1 || dialed[0] != "93.184.216.34:443" {
		t.Fatalf("公网拨号目标 = %v", dialed)
	}

	// 字面量 fake-ip 段 IP 仍拦截（脚本直写地址不享受域名放行）。
	for _, literal := range []string{"198.18.0.5:443", "198.19.1.1:80"} {
		dialed = nil
		if conn, err := dial(ctx, "tcp", literal); err == nil {
			_ = conn.Close()
			t.Fatalf("字面量 %s 应拦截", literal)
		}
		if len(dialed) != 0 {
			t.Fatalf("字面量 %s 不应拨号，实际 %v", literal, dialed)
		}
	}

	// 域名解析到私网/环回/链路本地仍拦截（重绑定防护不放宽），
	// fake-ip 与私网混合解析同样整体拒绝。
	for _, resolved := range [][]string{
		{"192.168.1.1"},
		{"10.0.0.1"},
		{"172.16.0.1"},
		{"127.0.0.1"},
		{"169.254.1.1"},
		{"::1"},
		{"198.18.0.5", "192.168.1.1"},
	} {
		dialed = nil
		resolveTo(resolved...)
		if conn, err := dial(ctx, "tcp", "example.com:443"); err == nil {
			_ = conn.Close()
			t.Fatalf("域名解析到 %v 应拦截", resolved)
		}
		if len(dialed) != 0 {
			t.Fatalf("域名解析到 %v 不应拨号，实际 %v", resolved, dialed)
		}
	}

	// DoH/字面量校验口径不变：fake-ip 段在 validatePublicAddr 与
	// validateCDNAddresses 下仍是保留地址。
	if err := validatePublicAddr(netip.MustParseAddr("198.18.0.5")); err == nil {
		t.Fatal("validatePublicAddr 应拦截 198.18.0.5")
	}
	if err := validateCDNAddresses([]string{"198.18.0.5"}); err == nil {
		t.Fatal("validateCDNAddresses（DoH）应拦截 198.18.0.5")
	}
}
