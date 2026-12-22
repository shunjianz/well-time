/// libsodium 的 secretstream 解密实现（§5.4、§6.3.1）。
///
/// 只做一件事：把容器里「header + 各分片密文」喂给 libsodium 的 pull 流，
/// 按顺序取出明文。**不自己实现任何 AEAD**（R5）。
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:sodium_libs/sodium_libs.dart';

import 'downloader.dart';

/// 基于 libsodium `crypto_secretstream_xchacha20poly1305` 的解密器。
class SodiumSlotDecrypter implements SlotDecrypter {
  const SodiumSlotDecrypter(this.sodium);

  /// 已初始化的 libsodium 实例（App 启动时 `sodiumInit()` 之后注入）。
  final Sodium sodium;

  @override
  Future<Uint8List> decrypt({
    required Uint8List key,
    required Uint8List header,
    required Uint8List body,
    required int chunkSize,
  }) async {
    final stream = sodium.crypto.secretStream;
    if (header.length != stream.headerBytes) {
      throw DecryptException(
        'secretstream 头部应为 ${stream.headerBytes} 字节，实际 ${header.length}',
      );
    }
    if (chunkSize <= 0) {
      throw DecryptException('分片长度非法：$chunkSize');
    }

    // 每片密文 = 明文片 + ABYTES 的认证标签；末片可以短。
    final cipherChunkSize = chunkSize + stream.aBytes;
    final messages = <SecretStreamCipherMessage>[
      // libsodium 要求第一帧就是 header（init_pull 的输入）。
      SecretStreamCipherMessage(header),
      for (var offset = 0; offset < body.length; offset += cipherChunkSize)
        SecretStreamCipherMessage(
          Uint8List.sublistView(
            body,
            offset,
            math.min(offset + cipherChunkSize, body.length),
          ),
        ),
    ];

    final plain = BytesBuilder(copy: false);
    // 密钥放进 libsodium 的受保护内存，用完立即释放。
    final secureKey = sodium.secureCopy(key);
    try {
      final decrypted = stream.pullEx(
        cipherStream: Stream<SecretStreamCipherMessage>.fromIterable(messages),
        key: secureKey,
      );
      await for (final message in decrypted) {
        plain.add(message.message);
      }
    } on DecryptException {
      rethrow;
    } catch (_) {
      throw const DecryptException('解密失败，文件可能已损坏');
    } finally {
      secureKey.dispose();
    }
    return plain.toBytes();
  }
}
