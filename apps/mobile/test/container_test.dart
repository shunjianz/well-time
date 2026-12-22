import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:weiweishiguang/core/crypto/container.dart';

String _hex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List _header() => Uint8List.fromList(List<int>.generate(kSecretStreamHeaderLen, (i) => i));

void main() {
  final header = _header();
  final chunks = <Uint8List>[
    Uint8List.fromList(List<int>.generate(8, (i) => 0x10 + i)),
    Uint8List.fromList(List<int>.generate(3, (i) => 0x40 + i)),
  ];
  const chunkSize = 64 * 1024;

  group('容器布局 [magic|version|header|chunk_size|chunks]（P0-2）', () {
    test('前导段逐字节符合契约', () {
      final container = buildContainer(header24: header, chunkSize: chunkSize, ciphertextChunks: chunks);

      expect(ascii.decode(container.sublist(0, 4)), 'WTCT');
      expect(container[4], 1);
      expect(_hex(container.sublist(5, 5 + kSecretStreamHeaderLen)), _hex(header));
      // chunk_size 是大端 4 字节：64 KB = 0x00010000
      expect(_hex(container.sublist(29, 33)), '00010000');
      expect(container.length, kContainerPreambleLen + 8 + 3);
      expect(_hex(container.sublist(kContainerPreambleLen)), _hex([...chunks[0], ...chunks[1]]));
    });

    test('空分片列表也是合法容器（只有前导段）', () {
      final container = buildContainer(header24: header, chunkSize: 8 * 1024, ciphertextChunks: const []);
      expect(container.length, kContainerPreambleLen);
      expect(_hex(container.sublist(29, 33)), '00002000');
    });

    test('header 长度不是 24 字节必须拒绝', () {
      expect(
        () => buildContainer(header24: Uint8List(23), chunkSize: chunkSize, ciphertextChunks: chunks),
        throwsArgumentError,
      );
    });

    test('chunk_size 必须为正', () {
      expect(
        () => buildContainer(header24: header, chunkSize: 0, ciphertextChunks: chunks),
        throwsArgumentError,
      );
    });
  });

  group('parseContainer 往返与校验', () {
    test('解析出的字段与写入时一致，重新拼装得到同样字节', () {
      final container = buildContainer(header24: header, chunkSize: chunkSize, ciphertextChunks: chunks);
      final parsed = parseContainer(container);

      expect(_hex(parsed.header), _hex(header));
      expect(parsed.chunkSize, chunkSize);
      expect(_hex(parsed.body), _hex([...chunks[0], ...chunks[1]]));
      expect(parsed.preambleLength, kContainerPreambleLen);

      final rebuilt =
          buildContainer(header24: parsed.header, chunkSize: parsed.chunkSize, ciphertextChunks: [parsed.body]);
      expect(_hex(rebuilt), _hex(container));
    });

    test('magic 被篡改必须报错', () {
      final bytes = buildContainer(header24: header, chunkSize: chunkSize, ciphertextChunks: chunks);
      bytes[0] = 'X'.codeUnitAt(0);
      expect(() => parseContainer(bytes), throwsFormatException);
    });

    test('版本号被篡改必须报错', () {
      final bytes = buildContainer(header24: header, chunkSize: chunkSize, ciphertextChunks: chunks);
      bytes[4] = 2;
      expect(() => parseContainer(bytes), throwsFormatException);
    });

    test('chunk_size 为 0 必须报错', () {
      final bytes = buildContainer(header24: header, chunkSize: chunkSize, ciphertextChunks: chunks);
      bytes[29] = 0;
      bytes[30] = 0;
      bytes[31] = 0;
      bytes[32] = 0;
      expect(() => parseContainer(bytes), throwsFormatException);
    });

    test('长度不足前导段必须报错', () {
      expect(() => parseContainer(Uint8List(kContainerPreambleLen - 1)), throwsFormatException);
      expect(() => parseContainer(Uint8List(0)), throwsFormatException);
    });
  });

  group('ciphertext_sha256 覆盖整个容器', () {
    test('长度为 32 字节且与容器内容一一对应', () {
      final a = buildContainer(header24: header, chunkSize: chunkSize, ciphertextChunks: chunks);
      final b = buildContainer(header24: header, chunkSize: chunkSize, ciphertextChunks: chunks);
      final digest = ciphertextSha256(a);

      expect(digest.length, 32);
      expect(_hex(ciphertextSha256(b)), _hex(digest));
    });

    test('只改 header 一个字节就会改变摘要', () {
      final a = buildContainer(header24: header, chunkSize: chunkSize, ciphertextChunks: chunks);
      final tamperedHeader = Uint8List.fromList(header);
      tamperedHeader[0] = tamperedHeader[0] ^ 0xff;
      final b = buildContainer(header24: tamperedHeader, chunkSize: chunkSize, ciphertextChunks: chunks);

      expect(_hex(ciphertextSha256(b)), isNot(_hex(ciphertextSha256(a))));
    });

    test('只改 chunk_size 或 version 也会改变摘要（覆盖只因整容器而有效）', () {
      final base = buildContainer(header24: header, chunkSize: chunkSize, ciphertextChunks: chunks);
      final otherChunkSize =
          buildContainer(header24: header, chunkSize: 8 * 1024, ciphertextChunks: chunks);
      final otherVersion = Uint8List.fromList(base)..[4] = 2;

      expect(_hex(ciphertextSha256(otherChunkSize)), isNot(_hex(ciphertextSha256(base))));
      expect(_hex(ciphertextSha256(otherVersion)), isNot(_hex(ciphertextSha256(base))));
    });
  });
}
