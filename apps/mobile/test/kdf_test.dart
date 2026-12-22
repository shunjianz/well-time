import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:weiweishiguang/core/crypto/kdf.dart';

/// 十六进制串转字节（固定向量用）。
Uint8List _fromHex(String hex) {
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

/// 字节转小写十六进制（与 recovery_code_test 里的 hexOf 同口径）。
String _hex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

void main() {
  // RFC 5869 的 IKM：0x0b 重复 22 字节，Test Case 1 与 3 共用。
  final ikm = Uint8List.fromList(List<int>.filled(22, 0x0b));

  group('HKDF-SHA256（RFC 5869 附录 A 固定向量）', () {
    test('Test Case 1：带 salt 与 info，L=42', () {
      final okm = hkdfSha256(
        ikm: ikm,
        salt: _fromHex('000102030405060708090a0b0c'),
        info: _fromHex('f0f1f2f3f4f5f6f7f8f9'),
        length: 42,
      );
      expect(okm.length, 42);
      expect(
        _hex(okm),
        '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf'
        '34007208d5b887185865',
      );
    });

    test('Test Case 3：无 salt、无 info，L=42', () {
      final okm = hkdfSha256(ikm: ikm, info: const <int>[], length: 42);
      expect(okm.length, 42);
      expect(
        _hex(okm),
        '8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d'
        '9d201395faa4b61a96c8',
      );
    });

    test('不传 salt 等价于传 32 字节全零 salt', () {
      final withoutSalt = hkdfSha256(ikm: ikm, info: const <int>[], length: 42);
      final zeroSalt =
          hkdfSha256(ikm: ikm, salt: Uint8List(kHashLen), info: const <int>[], length: 42);
      expect(_hex(withoutSalt), _hex(zeroSalt));
    });

    test('长输出以短输出为前缀（Expand 按 32 字节分段累加）', () {
      final short = hkdfSha256(ikm: ikm, info: const <int>[], length: 32);
      final long = hkdfSha256(ikm: ikm, info: const <int>[], length: 96);
      expect(_hex(long.sublist(0, 32)), _hex(short));
    });

    test('salt 与 info 都会改变输出（用途隔离）', () {
      final base = hkdfSha256(ikm: ikm, salt: _fromHex('000102'), info: utf8.encode('dedupe'), length: 32);
      final otherInfo = hkdfSha256(ikm: ikm, salt: _fromHex('000102'), info: utf8.encode('fk'), length: 32);
      final otherSalt = hkdfSha256(ikm: ikm, salt: _fromHex('000103'), info: utf8.encode('dedupe'), length: 32);
      expect(_hex(base), isNot(_hex(otherInfo)));
      expect(_hex(base), isNot(_hex(otherSalt)));
    });

    test('输出长度非法必须拒绝（counter 只有 1 字节）', () {
      expect(() => hkdfSha256(ikm: ikm, info: const <int>[], length: 0), throwsArgumentError);
      expect(
        () => hkdfSha256(ikm: ikm, info: const <int>[], length: 255 * 32 + 1),
        throwsArgumentError,
      );
    });
  });

  group('HKDF info 标签（§5.4 / §6.3.1）', () {
    test('文档固定的标签原样写死', () {
      expect(kInfoDedupe, 'dedupe');
      expect(kInfoFk, 'fk');
      expect(kInfoFkVariant, 'variant');
      expect(kInfoKekRecovery, 'recovery');
    });

    test('文档未固定的标签取 wt/<用途>/v1 形式', () {
      expect(kInfoUkPriv, 'wt/uk-priv/v1');
    });

    test('kdfInfo 是「UTF-8 标签 ‖ 原始字节后缀」', () {
      expect(_hex(kdfInfo(kInfoKekRecovery)), _hex(utf8.encode('recovery')));
      expect(_hex(kdfInfo(kInfoFk, Uint8List.fromList([0xaa, 0xbb]))), '${_hex(utf8.encode('fk'))}aabb');
      expect(_hex(kdfInfo(kInfoFkVariant, utf8.encode('thumb'))), _hex(utf8.encode('variantthumb')));
    });
  });
}
