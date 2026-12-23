import 'package:flutter_test/flutter_test.dart';
import 'package:duanju_app/android_spiders.dart';
import 'package:duanju_app/models.dart';

void main() {
  test('311 arrange 顺序未变复用列表不触发全量重建', () {
    SourceSite.install(const [
      SourceSite('a', 'A', ''),
      SourceSite('b', 'B', ''),
    ]);
    SourceSite.arrange(['b', 'a']);
    final first = SourceSite.values;
    SourceSite.arrange(['b', 'a']);
    expect(identical(first, SourceSite.values), isTrue);
    SourceSite.arrange(['a', 'b']);
    expect(SourceSite.values.first.id, 'a');
  });

  test('311 海报归一化拆@后缀补协议相对与相对地址', () {
    expect(
      normalizeCoverUrl('https://img.example/p.jpg@Referer=https://x/'),
      'https://img.example/p.jpg',
    );
    expect(
      normalizeCoverUrl('//img.example/p.jpg'),
      'https://img.example/p.jpg',
    );
    expect(
      normalizeCoverUrl('/pic/p.jpg', base: 'https://site.example/api/'),
      'https://site.example/pic/p.jpg',
    );
    expect(
      normalizeCoverUrl('https://img.example/p.jpg'),
      'https://img.example/p.jpg',
    );
  });
}
