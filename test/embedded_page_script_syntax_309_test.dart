import 'dart:io';

import 'package:duanju_app/remote/remote_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

/// 内嵌手机页脚本语法守门（309 P0）：scanInputPageHtml 的
/// try 缺闭合 `}`，整段脚本语法错误、提交按钮从未绑定，
/// 手机点发送毫无反应且 TV 侧看不出。两张带脚本的内嵌页
/// （configPushPageHtml/scanInputPageHtml）提取 <script>
/// 用 node --check 真验语法；同类排查结论：全仓内嵌
/// HTML 只有这两页带脚本（grep <script/onclick 核过）。
void main() {
  final pages = <String, String>{
    'configPushPageHtml': configPushPageHtml,
    'scanInputPageHtml': scanInputPageHtml(
      title: '发送地址到糖果',
      hint: '粘贴地址，点发送后电视自动填入。',
      placeholder: 'https://…',
    ),
  };

  String scriptOf(String html) {
    final match = RegExp(
      r'<script>(.*?)</script>',
      dotAll: true,
    ).firstMatch(html);
    expect(match, isNotNull, reason: '内嵌页应带 script 段');
    return match!.group(1)!;
  }

  for (final entry in pages.entries) {
    test('${entry.key} 脚本结构完整且提交按钮有绑定', () {
      final script = scriptOf(entry.value);
      expect(script, contains('go.onclick=async()=>{'));
      // try 必须闭合后才 catch：缺 `}` 时脚本整段不执行。
      expect(script, matches(RegExp(r'\}\s*catch\(e\)\{')));
      expect(script, contains('go.disabled=false;}'));
    });

    test('${entry.key} 脚本过 node --check 语法校验', () async {
      final dir = await Directory.systemTemp.createTemp('page-script-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/page.js');
      await file.writeAsString(scriptOf(entry.value));
      ProcessResult result;
      try {
        result = await Process.run('node', ['--check', file.path]);
      } on ProcessException {
        markTestSkipped('本机无 node，结构断言已覆盖 try/catch 闭合');
        return;
      }
      expect(result.exitCode, 0, reason: 'node --check 失败：${result.stderr}');
    });
  }
}
