import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:duanju_app/ui/modules/module_export.dart';
import 'package:flutter_test/flutter_test.dart';

/// 解析 store 模式 zip 的本地文件头，取出各文件内容（往返断言用）。
Map<String, String> unzipStore(Uint8List bytes) {
  final data = bytes.buffer.asByteData();
  final files = <String, String>{};
  var offset = 0;
  while (offset + 30 <= bytes.length &&
      data.getUint32(offset, Endian.little) == 0x04034b50) {
    final size = data.getUint32(offset + 18, Endian.little);
    final nameLength = data.getUint16(offset + 26, Endian.little);
    final extraLength = data.getUint16(offset + 28, Endian.little);
    final nameStart = offset + 30;
    final name = utf8.decode(bytes.sublist(nameStart, nameStart + nameLength));
    final contentStart = nameStart + nameLength + extraLength;
    files[name] = utf8.decode(bytes.sublist(contentStart, contentStart + size));
    offset = contentStart + size;
  }
  return files;
}

void main() {
  test('导出的模块包是标准 zip，Go 侧可以解出两个文件', () async {
    const manifest = '{"id":"demo","name":"演示红果","version":"1.0.0"}';
    const code = '// 中文注释：站源脚本\nconst name = "糖果短剧";\n';
    final bytes = buildStoreZip({
      'manifest.json': Uint8List.fromList(utf8.encode(manifest)),
      'main.js': Uint8List.fromList(utf8.encode(code)),
    });
    final file = File('/tmp/candy-module-export-test.zip');
    await file.writeAsBytes(bytes);
    expect(await file.length(), greaterThan(0));
    // 解包往返：中文内容必须原样回来（曾用 codeUnits 截断成乱码）。
    final files = unzipStore(bytes);
    expect(files['manifest.json'], manifest);
    expect(files['main.js'], code);
  });
}
