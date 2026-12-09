import 'dart:async';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../app_language.dart';

/// 小智官方手机号登录页：短信验证码由官方页面处理，App 不接触密码。
/// 域名白名单仅 xiaozhi.me 及子域；登录成功后轮询 localStorage.token 取回。
class XiaozhiLoginPage extends StatefulWidget {
  const XiaozhiLoginPage({super.key});

  @override
  State<XiaozhiLoginPage> createState() => _XiaozhiLoginPageState();
}

class _XiaozhiLoginPageState extends State<XiaozhiLoginPage> {
  late final WebViewController _controller;
  Timer? _poll;
  bool _done = false;

  static bool _allowed(Uri uri) {
    if (uri.scheme != 'https') return false;
    final host = uri.host.toLowerCase();
    return host == 'xiaozhi.me' || host.endsWith('.xiaozhi.me');
  }

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            final uri = Uri.tryParse(request.url);
            if (uri == null || !_allowed(uri)) {
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
          onPageFinished: (url) {
            final uri = Uri.tryParse(url);
            if (uri != null && _allowed(uri)) _startPolling();
          },
        ),
      )
      ..loadRequest(Uri.parse('https://xiaozhi.me/login'));
  }

  void _startPolling() {
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (_done || !mounted) return;
      try {
        final result = await _controller.runJavaScriptReturningResult(
          'localStorage.getItem("token") || ""',
        );
        var token = result.toString().trim();
        if (token.length >= 2 && token.startsWith('"') && token.endsWith('"')) {
          token = token.substring(1, token.length - 1);
        }
        if (token.isNotEmpty && token != 'null') {
          _done = true;
          _poll?.cancel();
          if (mounted) Navigator.of(context).pop(token);
        }
      } catch (_) {
        // 页面未就绪时轮询会失败，下一秒再试。
      }
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(tr('登录小智账号'))),
    body: WebViewWidget(controller: _controller),
  );
}
