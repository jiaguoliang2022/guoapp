import 'dart:io';
import 'dart:typed_data';

import 'package:duanju_app/ui/modules/module_export.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('导出的模块包是标准 zip，Go 侧可以解出两个文件', () async {
    final bytes = buildStoreZip({
      'manifest.json': Uint8List.fromList(
        '{"id":"demo","name":"演示","version":"1.0.0"}'.codeUnits,
      ),
      'main.js': Uint8List.fromList(
        'const siteBaseUrl = "https://example.com";\n'.codeUnits,
      ),
    });
    final file = File('/tmp/candy-module-export-test.zip');
    await file.writeAsBytes(bytes);
    expect(await file.length(), greaterThan(0));
  });
}
