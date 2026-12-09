import 'package:duanju_app/xiaozhi/xiaozhi_agent.dart';
import 'package:duanju_app/xiaozhi/xiaozhi_local.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('compact 16字压缩', () {
    test('短句原样', () {
      expect(XiaozhiAgent.compact('下一集'), '下一集');
    });
    test('带题材推荐句发题材词', () {
      expect(XiaozhiAgent.compact('推荐一部玄幻的'), '玄幻');
    });
    test('长句提取关键词且不超过16字', () {
      final wire = XiaozhiAgent.compact('帮我推荐一部不要霸总的甜宠短剧吧，我想看甜一点的');
      expect(wire.length, lessThanOrEqualTo(16));
      expect(wire, isNotEmpty);
    });
  });

  group('episodeNumber 集数解析', () {
    test('阿拉伯数字', () {
      expect(XiaozhiLocal.episodeNumber('播放第5集'), 5);
    });
    test('中文数字', () {
      expect(XiaozhiLocal.episodeNumber('刚才那部第五集'), 5);
      expect(XiaozhiLocal.episodeNumber('第一百零五集'), 105);
      expect(XiaozhiLocal.episodeNumber('第十二集'), 12);
    });
    test('无集数返回空', () {
      expect(XiaozhiLocal.episodeNumber('换一部'), isNull);
    });
  });
}
