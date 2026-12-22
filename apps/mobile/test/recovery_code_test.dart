import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:weiweishiguang/core/crypto/crockford_base32.dart';
import 'package:weiweishiguang/core/crypto/recovery_code.dart';

void main() {
  late List<String> wordlist;

  setUpAll(() {
    final raw = File('assets/bip39_chinese_simplified.txt').readAsStringSync();
    wordlist = RecoveryCode.parseWordlist(raw);
  });

  group('词表与字母表', () {
    test('BIP39 中文词表为 2048 词且无重复', () {
      expect(wordlist.length, 2048);
      expect(wordlist.toSet().length, 2048);
      expect(wordlist.first, '的');
    });

    test('Crockford 字母表不含 I/L/O/U', () {
      expect(CrockfordBase32.alphabet.length, 32);
      for (final ch in ['I', 'L', 'O', 'U']) {
        expect(CrockfordBase32.alphabet.contains(ch), isFalse, reason: '$ch 不应在字母表中');
      }
    });
  });

  group('Base32 恢复码（52 字符）', () {
    test('全零熵编码为 52 个 0', () {
      final code = RecoveryCode.encodeBase32(Uint8List(32));
      expect(code.length, RecoveryCode.base32Length);
      expect(code, '0' * 52);
    });

    test('0x00..0x1F 熵的固定向量', () {
      final entropy = Uint8List.fromList(List<int>.generate(32, (i) => i));
      const want = '000G40R40M30E209185GR38E1W8124GK2GAHC5RR34D1P70X3RFG';
      expect(RecoveryCode.encodeBase32(entropy), want);
      expect(hexOf(RecoveryCode.decodeBase32(want)), hexOf(entropy));
    });

    test('全 0xFF 熵的固定向量', () {
      final entropy = Uint8List.fromList(List<int>.filled(32, 0xff));
      final code = RecoveryCode.encodeBase32(entropy);
      expect(code.substring(0, 51), 'Z' * 51);
      expect(code.length, 52);
      expect(hexOf(RecoveryCode.decodeBase32(code)), hexOf(entropy));
    });

    test('容忍小写、空格与连字符', () {
      final entropy = Uint8List.fromList(List<int>.generate(32, (i) => i * 7 % 256));
      final code = RecoveryCode.encodeBase32(entropy);
      final messy = code.toLowerCase().split('').join(' ');
      expect(hexOf(RecoveryCode.decodeBase32(messy)), hexOf(entropy));
      expect(RecoveryCode.decodeBase32(RecoveryCode.formatBase32ForDisplay(code)).length, 32);
    });

    test('长度不对或含非法字符必须报错', () {
      expect(() => RecoveryCode.decodeBase32('ABC'), throwsFormatException);
      expect(() => RecoveryCode.decodeBase32('U' * 52), throwsFormatException);
    });

    test('展示分组为 13 组 4 字符', () {
      final formatted = RecoveryCode.formatBase32ForDisplay('0' * 52);
      expect(formatted.split('-').length, 13);
      expect(formatted.replaceAll('-', '').length, 52);
    });
  });

  group('24 词中文恢复码', () {
    test('全零熵 → 23 个「的」+ 校验词「性」', () {
      final words = RecoveryCode.encodeWords(Uint8List(32), wordlist);
      expect(words.length, RecoveryCode.wordCount);
      expect(words.take(23).every((w) => w == '的'), isTrue);
      expect(words.last, '性');
    });

    test('0x00..0x1F 熵的固定向量', () {
      final entropy = Uint8List.fromList(List<int>.generate(32, (i) => i));
      final words = RecoveryCode.encodeWords(entropy, wordlist);
      expect(words.join(' '),
          '的 三 欧 三 考 于 据 保 量 损 破 九 人 雄 修 麦 最 仓 面 约 袋 天 绍 汁');
      expect(hexOf(RecoveryCode.decodeWords(words, wordlist)), hexOf(entropy));
    });

    test('词序打乱必须被校验位拒绝', () {
      final entropy = Uint8List.fromList(List<int>.generate(32, (i) => i));
      final words = RecoveryCode.encodeWords(entropy, wordlist);
      final swapped = [...words];
      final tmp = swapped[0];
      swapped[0] = swapped[1];
      swapped[1] = tmp;
      expect(() => RecoveryCode.decodeWords(swapped, wordlist), throwsFormatException);
    });

    test('词数不对或含表外词必须被拒绝', () {
      final entropy = Uint8List.fromList(List<int>.filled(32, 7));
      final words = RecoveryCode.encodeWords(entropy, wordlist);
      expect(() => RecoveryCode.decodeWords(words.take(23).toList(), wordlist), throwsFormatException);
      final bad = [...words]..[5] = '这不是词表里的词';
      expect(() => RecoveryCode.decodeWords(bad, wordlist), throwsFormatException);
    });

    test('词表与 Base32 两种形式可互转', () {
      final entropy = Uint8List.fromList(List<int>.generate(32, (i) => (i * 31) % 256));
      final fromWords = RecoveryCode.decodeWords(RecoveryCode.encodeWords(entropy, wordlist), wordlist);
      final fromBase32 = RecoveryCode.decodeBase32(RecoveryCode.encodeBase32(entropy));
      expect(hexOf(fromWords), hexOf(fromBase32));
    });

    test('任何随机熵都能往返', () {
      for (var i = 0; i < 50; i++) {
        final entropy = Uint8List.fromList(
            List<int>.generate(32, (j) => (i * 37 + j * 11 + (i * j) % 251) % 256));
        final words = RecoveryCode.encodeWords(entropy, wordlist);
        expect(hexOf(RecoveryCode.decodeWords(words, wordlist)), hexOf(entropy));
        expect(hexOf(RecoveryCode.decodeBase32(RecoveryCode.encodeBase32(entropy))), hexOf(entropy));
      }
    });
  });
}
