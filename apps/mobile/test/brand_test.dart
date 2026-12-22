import 'package:flutter_test/flutter_test.dart';
import 'package:weiweishiguang/core/brand.dart';

void main() {
  group('品牌常量（R24 / R28）', () {
    test('品牌名是正字，且不含内部代号', () {
      expect(Brand.name, '娓娓时光');
      expect(Brand.name.contains('well-time'), isFalse);
    });

    test('slogan 逐字固定：U+00B7 间隔号 + 两侧各一个半角空格', () {
      expect(Brand.slogan, '记录生活 · 传递爱');
      expect(Brand.slogan.codeUnits.where((c) => c == 0x00B7).length, 1);
      expect(Brand.slogan.startsWith('记录生活 '), isTrue);
      expect(Brand.slogan.endsWith(' 传递爱'), isTrue);
      for (final bad in ['-', '—', '•', '/', '、', '!', '！', '.', '。']) {
        expect(Brand.slogan.contains(bad), isFalse, reason: 'slogan 不得含 $bad');
      }
    });

    test('技术标识允许出现 well-time', () {
      expect(Brand.applicationId, 'com.weiweishiguang.app');
      expect(Brand.deepLinkScheme, 'weiweishiguang');
      expect(Brand.apiHost, 'api.well-time.com');
      expect(Brand.shareHost, 'share.well-time.com');
    });
  });
}
