/// `GET /keys/me` 的客户端封装：只取"打开两层信封"所需的三样东西（§7.3 #6）。
///
/// 服务端下发的全是密文：MK 信封、库钥匙信封、KDF 盐。它们解不开，
/// 能解开的只有用户手里那把恢复码（§6.3.4）。
library;

import 'dart:convert';
import 'dart:typed_data';

import '../library/api.dart';

/// 账号的密钥封装。
class KeysEnvelope {
  const KeysEnvelope({
    required this.userId,
    required this.mkEnvelopeRecovery,
    required this.libraryId,
    required this.lkWrapped,
  });

  final String userId;

  /// `MK` 被 `KEK_rec` 包裹后的字节（nonce ‖ ciphertext）。
  final Uint8List mkEnvelopeRecovery;

  /// 云图库 ID（服务端告知，不需要客户端猜）。
  final String libraryId;

  /// `LK` 被 `MK` 包裹后的字节（nonce ‖ ciphertext）。
  final Uint8List lkWrapped;

  factory KeysEnvelope.fromJson(Map<String, Object?> json) {
    final userId = json['userId'];
    final mk = json['mkEnvelopeRecovery'];
    final library = json['library'];
    if (userId is! String || userId.isEmpty) {
      throw const FormatException('密钥接口缺少 userId');
    }
    if (mk is! String || mk.isEmpty) {
      throw const FormatException('账号还没有恢复码信封，无法解锁');
    }
    if (library is! Map<String, Object?>) {
      throw const FormatException('账号还没有云图库，无法解锁');
    }
    final libraryId = library['libraryId'];
    final lkWrapped = library['lkWrapped'];
    if (libraryId is! String || libraryId.isEmpty) {
      throw const FormatException('库信封缺少 libraryId');
    }
    if (lkWrapped is! String || lkWrapped.isEmpty) {
      throw const FormatException('库信封缺少 lkWrapped');
    }
    return KeysEnvelope(
      userId: userId,
      mkEnvelopeRecovery: base64.decode(mk),
      libraryId: libraryId,
      lkWrapped: base64.decode(lkWrapped),
    );
  }
}

/// 读取当前账号的密钥封装。
class KeysApi {
  KeysApi(this.transport);

  final ApiTransport transport;

  Future<KeysEnvelope> fetchMe() async {
    final data = await transport.get('keys/me');
    if (data is! Map<String, Object?>) {
      throw const FormatException('密钥接口返回的不是对象');
    }
    return KeysEnvelope.fromJson(data);
  }
}
