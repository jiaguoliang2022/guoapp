import 'dart:io';

/// 局域网地址判定与本机地址枚举（扫码推送/换机迁移用）。

bool isPrivateIpv4(String address) {
  final parts = address.split('.');
  if (parts.length != 4) return false;
  final octets = [for (final part in parts) int.tryParse(part)];
  if (octets.any((value) => value == null || value < 0 || value > 255)) {
    return false;
  }
  final a = octets[0]!;
  final b = octets[1]!;
  if (a == 10) return true;
  if (a == 172 && b >= 16 && b <= 31) return true;
  if (a == 192 && b == 168) return true;
  return false;
}

/// 令牌定长常量时间比较（长度不同直接不等）。
bool lanTokenMatches(String submitted, String expected) {
  if (submitted.length != expected.length) return false;
  var difference = 0;
  for (var i = 0; i < submitted.length; i++) {
    difference |= submitted.codeUnitAt(i) ^ expected.codeUnitAt(i);
  }
  return difference == 0;
}

/// 地址排序：家庭 Wi-Fi 常见的 192.168 优先，其次 10、172，
/// 公网兜底最后。二维码只展示第一个，排错会扫到 VPN 等
/// 手机不可达的网段。
List<String> sortLanAddresses(List<String> addresses) {
  int rank(String host) {
    if (host.startsWith('192.168.')) return 0;
    if (host.startsWith('10.')) return 1;
    if (isPrivateIpv4(host)) return 2;
    return 3;
  }

  return [...addresses]..sort((a, b) => rank(a).compareTo(rank(b)));
}

Future<List<String>> localLanAddresses() async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLoopback: false,
    includeLinkLocal: false,
  );
  final preferred = <String>[];
  final fallback = <String>[];
  for (final interface in interfaces) {
    for (final address in interface.addresses) {
      final host = address.address;
      if (host.startsWith('169.254.') || host.startsWith('127.')) continue;
      if (isPrivateIpv4(host)) {
        if (!preferred.contains(host)) preferred.add(host);
      } else {
        if (!fallback.contains(host)) fallback.add(host);
      }
    }
  }
  return sortLanAddresses([...preferred, ...fallback]);
}
