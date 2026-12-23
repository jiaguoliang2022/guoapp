import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import 'letter_keyboard.dart';

/// 长文本字段的可见粘贴钮（310）：FormTextField 只给 url
/// 字段自动加粘贴钮，音源脚本全文 / mihomo YAML / API
/// key 这类长文本此前 PC 上只有 Ctrl+V/右键、无可见入口
/// （与 309 长地址同类问题）。调用方以 decoration.suffixIcon
/// 传入；TV 形态不要传（遥控焦点不进字段内小钮，长地址
/// 走扫码、长文本走扫码推送/文件导入）。
class PasteSuffixButton extends StatelessWidget {
  const PasteSuffixButton({
    super.key,
    required this.controller,
    this.multiline = false,
    this.onChanged,
  });

  final TextEditingController controller;

  /// 多行长文本（脚本/YAML）只去首尾空白、内部原样保留；
  /// 单行长令牌（API key）清洗空白与包裹引号。
  final bool multiline;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: tr('粘贴'),
    icon: const Icon(Icons.content_paste_rounded, size: 20),
    onPressed: () async {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final raw = data?.text ?? '';
      final text = multiline ? raw.trim() : cleanPastedText(raw);
      if (text.isEmpty) return;
      controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      onChanged?.call(text);
    },
  );
}
