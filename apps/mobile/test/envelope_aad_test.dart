import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:weiweishiguang/core/crypto/envelope_aad.dart';

void main() {
  group('信封 AAD 与服务端逐字节一致（P1-1）', () {
    test('mk 信封', () {
      expect(utf8.decode(EnvelopeAad.mkEnvelope('9H4M2KXQ7T3ZP8VA', 'recovery')),
          'mk\u00009H4M2KXQ7T3ZP8VA\u0000recovery');
    });

    test('lk 封装', () {
      expect(utf8.decode(EnvelopeAad.libraryKey('9H4M2KXQ7T3ZP8VA', 'K7Q2M9XZ4T8V1PNB')),
          'lk\u00009H4M2KXQ7T3ZP8VA\u0000K7Q2M9XZ4T8V1PNB');
    });

    test('ak 信封', () {
      expect(utf8.decode(EnvelopeAad.albumKey('M2KXQ7T3ZP8VA9H4', 3, 'K7Q2M9XZ4T8V1PNB')),
          'ak\u0000M2KXQ7T3ZP8VA9H4\u00003\u0000K7Q2M9XZ4T8V1PNB');
    });

    test('item 引用信封', () {
      expect(utf8.decode(EnvelopeAad.albumItem('M2KXQ7T3ZP8VA9H4', '9H4M2KXQ7T3ZP8VA', 7)),
          'item\u0000M2KXQ7T3ZP8VA9H4\u00009H4M2KXQ7T3ZP8VA\u00007');
    });

    test('link 快照信封', () {
      expect(utf8.decode(EnvelopeAad.shareLinkItem('7T3ZP8VA9H4M2KXQ', '9H4M2KXQ7T3ZP8VA', 'preview')),
          'link\u00007T3ZP8VA9H4M2KXQ\u00009H4M2KXQ7T3ZP8VA\u0000preview');
    });

    test('变长字段不会产生拼接歧义', () {
      expect(EnvelopeAad.albumKey('a', 12, '3u'), isNot(EnvelopeAad.albumKey('a', 1, '23u')));
    });

    test('五种 AAD 互不相同', () {
      final values = <String>{
        base64Encode(EnvelopeAad.mkEnvelope('u', 'recovery')),
        base64Encode(EnvelopeAad.libraryKey('u', 'l')),
        base64Encode(EnvelopeAad.albumKey('a', 1, 'u')),
        base64Encode(EnvelopeAad.albumItem('a', 's', 1)),
        base64Encode(EnvelopeAad.shareLinkItem('k', 's', 'thumb')),
      };
      expect(values.length, 5);
    });
  });
}
