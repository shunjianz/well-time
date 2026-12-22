/// 密文容器（ARCHITECTURE §5.4 P0-2、§7.2 `asset_files.header`）。
///
/// 字节布局写死，与服务端 `server/internal/contract/container.go` 逐字节一致：
///
/// ```
/// magic(4)="WTCT" | version(1)=1 | header(24) | chunk_size(4, BE) | chunks…
/// ```
///
/// - `header`：libsodium secretstream 的随机 24 字节头部，**每个对象一份**、随密文存，
///   不做确定性派生（同一明文两次加密的 header 必须不同，R35）；
/// - `chunk_size`：每片**明文**长度（末片可短），默认 64 KB、弱设备 8 KB（§6.3.1）；
/// - `chunks`：各分片的密文依次拼接。
///
/// 本文件**不做任何 AEAD**：加密/解密由调用方的 `sodium.crypto.secretStream` 完成，
/// 这里只负责「字节拼接与校验」，避免自造密码学（R5）。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// 容器前 4 字节。文档未指定取值，取 "WTCT"（well-time ciphertext）。
const String kContainerMagic = 'WTCT';

/// 当前容器版本号。
const int kContainerVersion = 1;

/// secretstream 头部长度：24 字节（XChaCha20-Poly1305 的 nonce 前缀）。
const int kSecretStreamHeaderLen = 24;

/// 前导段长度：magic(4) + version(1) + header(24) + chunk_size(4)。
const int kContainerPreambleLen = 4 + 1 + kSecretStreamHeaderLen + 4;

/// 按固定布局拼出容器字节。
///
/// `chunkSize` 用大端 4 字节写入；`ciphertextChunks` 允许为空（空文件也是一个合法对象，
/// 只是不含任何分片）。
Uint8List buildContainer({
  required Uint8List header24,
  required int chunkSize,
  required List<Uint8List> ciphertextChunks,
}) {
  if (header24.length != kSecretStreamHeaderLen) {
    throw ArgumentError('secretstream 头部必须是 $kSecretStreamHeaderLen 字节，实际 ${header24.length}');
  }
  if (chunkSize <= 0) {
    throw ArgumentError('chunk_size 必须为正数，实际 $chunkSize');
  }
  if (chunkSize > 0xffffffff) {
    throw ArgumentError('chunk_size 超出 4 字节大端字段上限，实际 $chunkSize');
  }

  final out = BytesBuilder(copy: false);
  out.add(ascii.encode(kContainerMagic));
  out.addByte(kContainerVersion);
  out.add(header24);
  out.add((ByteData(4)..setUint32(0, chunkSize, Endian.big)).buffer.asUint8List());
  for (final chunk in ciphertextChunks) {
    out.add(chunk);
  }
  return out.toBytes();
}

/// 容器的 `ciphertext_sha256`：覆盖**整个**容器（含 magic、version、header、chunk_size）。
///
/// 只覆盖 chunks 的话，服务端就无法发现 header 或分块参数被篡改，校验也就失去意义
/// （§5.4、P0-2）。
Uint8List ciphertextSha256(Uint8List container) =>
    Uint8List.fromList(sha256.convert(container).bytes);

/// 解析后的容器视图。
///
/// `body` 保持「各分片密文的原样拼接」不做切分：切分需要知道 AEAD 的每片开销
/// （secretstream 为每片 17 字节标签），那是加密层的知识，不属于容器层。
/// 它是指向入参字节的视图（大容器不额外复制），调用方不要复用/改写那块内存。
class ParsedContainer {
  const ParsedContainer({
    required this.header,
    required this.chunkSize,
    required this.body,
  });

  /// 24 字节 secretstream 头部。
  final Uint8List header;

  /// 每片明文长度（末片可短）。
  final int chunkSize;

  /// `chunks…` 段原样字节。
  final Uint8List body;

  /// 前导段长度，便于调用方从原始字节里重新定位 `body`。
  int get preambleLength => kContainerPreambleLen;
}

/// 校验并解析容器前导段；任何不符合布局的输入都抛 [FormatException]。
///
/// 服务端只做长度/哈希等外部校验，永不解析容器内部（R1）；这里提供同样的校验，
/// 让客户端在读回自己上传的对象时能尽早发现截断或版本不符。
ParsedContainer parseContainer(Uint8List bytes) {
  if (bytes.length < kContainerPreambleLen) {
    throw FormatException('容器长度不足 $kContainerPreambleLen 字节的前导段，实际 ${bytes.length}');
  }

  final magic = ascii.decode(Uint8List.sublistView(bytes, 0, 4), allowInvalid: true);
  if (magic != kContainerMagic) {
    throw const FormatException('容器 magic 不是 "$kContainerMagic"（可能是别的对象）');
  }

  final version = bytes[4];
  if (version != kContainerVersion) {
    throw FormatException('容器版本不支持：期望 $kContainerVersion，实际 $version');
  }

  final header = Uint8List.sublistView(bytes, 5, 5 + kSecretStreamHeaderLen);
  final chunkSize = (ByteData.sublistView(bytes, 5 + kSecretStreamHeaderLen, kContainerPreambleLen))
      .getUint32(0, Endian.big);
  if (chunkSize <= 0) {
    throw FormatException('容器 chunk_size 非法：$chunkSize');
  }

  return ParsedContainer(
    header: Uint8List.fromList(header),
    chunkSize: chunkSize,
    body: Uint8List.sublistView(bytes, kContainerPreambleLen),
  );
}
