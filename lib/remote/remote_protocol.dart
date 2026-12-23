import 'dart:convert';

import '../lan_util.dart' show isPrivateIpv4;

/// 扫码推送协议（305）：手机扫 TV/PC 屏幕上的一次性二维码，
/// 在同一局域网把影视配置地址、播放记录/收藏/设置、py/js
/// 脚本文件推到接收端。旧手机遥控（配对码/持久令牌/广播
/// 发现/推剧播放）已删除，旧配对令牌一律作废，需重新扫码。
///
/// 二维码内容是接收端局域网地址 `http://<私网IP>:<端口>/config?t=<令牌>`：
/// 系统相机扫开是填配置地址的网页（configPushPageHtml），
/// 糖果内扫码解析出同一地址后直达推送页，用同一令牌调
/// /config、/sync、/script。令牌一次性、5 分钟过期、成功
/// 即作废可刷新；与 303 各入口扫码输入会话令牌隔离，
/// 互不能冒用。仅私网/回环来源可达（服务端校验）。

/// 手机糖果内扫码解析出的推送目标。
class ScanPushTarget {
  const ScanPushTarget({
    required this.host,
    required this.port,
    required this.token,
  });

  final String host;
  final int port;
  final String token;

  String get address => '$host:$port';

  @override
  bool operator ==(Object other) =>
      other is ScanPushTarget &&
      other.host == host &&
      other.port == port &&
      other.token == token;

  @override
  int get hashCode => Object.hash(host, port, token);
}

/// 解析扫码/手动粘贴的推送地址：只认接收端二维码的形态
/// （http + 私网/回环 IP + /config 路径 + t 令牌），其它
/// 二维码（网址、文本、303 扫码输入码）一律拒绝，不把
/// 令牌或数据发给不明地址。
ScanPushTarget? parseScanPushUrl(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.scheme != 'http' || uri.path != '/config') {
    return null;
  }
  final host = uri.host;
  if (!isPrivateIpv4(host) && host != '127.0.0.1') return null;
  final token = uri.queryParameters['t'] ?? '';
  if (token.length < 16 || token.length > 128) return null;
  final port = uri.hasPort ? uri.port : 80;
  if (port <= 0 || port > 65535) return null;
  return ScanPushTarget(host: host, port: port, token: token);
}

/// 脚本推送单文件上限：与扫描 smartLoadScriptMaxBytes、
/// PC 拖放 dropScriptMaxBytes 同口径 16MiB（用例守三处相等）。
const scriptPushMaxBytes = 16 * 1024 * 1024;

/// 脚本文件名校验：只收纯文件名（带路径分隔符/穿越段/
/// 隐藏文件/控制字符一律拒绝，不静默取 basename），
/// 扩展名只认 .py/.js。返回是否 Python，非法返回 null。
bool? scriptPushIsPython(String name) {
  if (name.isEmpty || name.length > 128) return null;
  if (name.contains('/') || name.contains(r'\')) return null;
  if (name.startsWith('.') || name.trim() != name) return null;
  if (name.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f)) {
    return null;
  }
  final lower = name.toLowerCase();
  if (lower.endsWith('.py') && name.length > 3) return true;
  if (lower.endsWith('.js') && name.length > 3) return false;
  return null;
}

/// 同名脚本已存在：接收端不覆盖先回此信号，手机端明示
/// 确认后带 overwrite 重发（令牌在确认前不作废）。
class ScriptAlreadyExists implements Exception {
  const ScriptAlreadyExists(this.name);
  final String name;
  @override
  String toString() => name;
}

/// 扫码推送的影视接口地址校验：只收 http/https 且有主机名，
/// 长度封顶防把整段 JSON/垃圾塞进来（粘贴 JSON 走配置页）。
bool isValidConfigPushUrl(String raw) {
  final input = raw.trim();
  if (input.isEmpty || input.length > 4096) return false;
  final uri = Uri.tryParse(input);
  return uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}

/// 手机扫码打开的推送页（电视局域网服务直接返回，无外部资源）：
/// 填 json 接口地址点推送，令牌从二维码链接的 t 参数读取，
/// 不写死在页面里；推送结果在页内显示，成功不用再看电视。
const configPushPageHtml = r'''<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>推送影视配置到糖果</title>
<style>body{font-family:system-ui,sans-serif;margin:0;padding:24px;background:#14100d;color:#f5efe8}
h1{font-size:20px}input{width:100%;box-sizing:border-box;padding:14px;font-size:16px;border-radius:12px;border:1px solid #55483c;background:#221b15;color:#fff}
button{width:100%;margin-top:14px;padding:14px;font-size:17px;border:0;border-radius:12px;background:#ff7a1a;color:#fff}
button:disabled{opacity:.5}#msg{margin-top:16px;line-height:1.6;white-space:pre-wrap}.hint{color:#b8a894;font-size:13px;line-height:1.6}</style>
</head><body>
<h1>推送影视配置到糖果</h1>
<p class="hint">粘贴影视 json 接口地址，点推送后本机自动载入。仅载入信任的接口，换接口后旧接口站点消失。</p>
<input id="url" type="url" inputmode="url" placeholder="https://…/config.json" autocomplete="off">
<button id="go">推送到接收设备</button>
<div id="msg"></div>
<script>
const t=new URLSearchParams(location.search).get('t')||'';
const url=document.getElementById('url'),go=document.getElementById('go'),msg=document.getElementById('msg');
go.onclick=async()=>{const v=url.value.trim();if(!v){msg.textContent='先填接口地址';return;}
go.disabled=true;msg.textContent='正在推送，接收设备载入中…';
try{const r=await fetch('/config?t='+encodeURIComponent(t),{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({url:v})});
const d=await r.json().catch(()=>({}));msg.textContent=d.message||(r.ok?'推送成功':'推送失败，请重试');}
catch(e){msg.textContent='连不上：确认手机和接收设备同一 Wi-Fi，再扫一次屏幕上的二维码。';}
go.disabled=false;};
</script></body></html>''';

String _escapeHtml(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');

/// 通用扫码输入页（303）：配置/模块/订阅/WebDAV 等长地址
/// 共用，手机粘贴提交到 /input，令牌从二维码 t 参数读取；
/// 结果页内显示，失败可改了重试（令牌过期前有效）。
String scanInputPageHtml({
  required String title,
  required String hint,
  required String placeholder,
}) {
  final safeTitle = _escapeHtml(title);
  return '''<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>$safeTitle</title>
<style>body{font-family:system-ui,sans-serif;margin:0;padding:24px;background:#14100d;color:#f5efe8}
h1{font-size:20px}input{width:100%;box-sizing:border-box;padding:14px;font-size:16px;border-radius:12px;border:1px solid #55483c;background:#221b15;color:#fff}
button{width:100%;margin-top:14px;padding:14px;font-size:17px;border:0;border-radius:12px;background:#ff7a1a;color:#fff}
button:disabled{opacity:.5}#msg{margin-top:16px;line-height:1.6;white-space:pre-wrap}.hint{color:#b8a894;font-size:13px;line-height:1.6}</style>
</head><body>
<h1>$safeTitle</h1>
<p class="hint">${_escapeHtml(hint)}</p>
<input id="text" type="url" inputmode="url" placeholder="${_escapeHtml(placeholder)}" autocomplete="off">
<button id="go">发送到电视</button>
<div id="msg"></div>
<script>
const t=new URLSearchParams(location.search).get('t')||'';
const input=document.getElementById('text'),go=document.getElementById('go'),msg=document.getElementById('msg');
go.onclick=async()=>{const v=input.value.trim();if(!v){msg.textContent='先填地址';return;}
go.disabled=true;msg.textContent='正在发送，电视处理中…';
try{const r=await fetch('/input?t='+encodeURIComponent(t),{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({text:v})});
const d=await r.json().catch(()=>({}));msg.textContent=d.message||(r.ok?'发送成功':'发送失败，请重试');if(r.ok){go.textContent='已发送';return;}}
catch(e){msg.textContent='连不上：确认手机和电视同一 Wi-Fi，再扫一次电视上的二维码。';}
go.disabled=false;};
</script></body></html>''';
}

/// 手机扫码粘贴缺协议自动补：局域网地址补 http，其余
/// 补 https（与 TV 手输 normalizeTvUrlInput 同口径的最小版）。
String normalizeScanInputUrl(String raw) {
  final text = raw.trim();
  if (text.isEmpty || text.contains('://')) {
    return text;
  }
  final host = text.split('/').first.split(':').first;
  final lan =
      host == 'localhost' ||
      RegExp(r'^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)').hasMatch(host);
  return '${lan ? 'http' : 'https'}://$text';
}

/// 过期二维码扫开的提示页（不给手机看原始 JSON）。
const scanExpiredPageHtml = '''<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>二维码已过期</title>
<style>body{font-family:system-ui,sans-serif;margin:0;padding:24px;background:#14100d;color:#f5efe8;line-height:1.7}</style>
</head><body><h1>二维码已过期</h1>
<p>请在电视上点「刷新二维码」后重新扫码。确认手机和电视连同一 Wi-Fi。</p>
</body></html>''';

/// 手机同步备份到电视前保留电视自己的显示形态：手机备份带
/// displayMode=phone，直接导入会把电视切成手机版。只改这一项，
/// 其余设置/记录原样；解析失败原样返回让导入校验报错。
String preserveDisplayModeInBackup(String backup, String displayMode) {
  try {
    final decoded = jsonDecode(backup);
    if (decoded is! Map) return backup;
    final data = Map<String, dynamic>.from(decoded);
    data['displayMode'] = displayMode;
    return jsonEncode(data);
  } catch (_) {
    return backup;
  }
}
