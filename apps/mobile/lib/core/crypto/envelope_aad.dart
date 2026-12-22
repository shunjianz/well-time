/// 信封 AAD 的客户端实现（ARCHITECTURE §8.16.2 P1-1）。
///
/// 与服务端 `server/internal/contract/aad.go` 必须逐字节一致：任何一方的编码改动
/// 都会让已有信封解不开，因此双方各自都有硬编码字节的测试。
///
/// 编码规则：`tag ‖ 0x00 ‖ field0 ‖ 0x00 ‖ field1 …`
library;

import 'dart:convert';
import 'dart:typed_data';

class EnvelopeAad {
  const EnvelopeAad._();

  static Uint8List _build(String tag, List<String> fields) {
    final out = BytesBuilder();
    out.add(utf8.encode(tag));
    out.addByte(0);
    for (var i = 0; i < fields.length; i++) {
      if (i > 0) out.addByte(0);
      out.add(utf8.encode(fields[i]));
    }
    return out.toBytes();
  }

  /// `mk\x00<userId>\x00<kdfId>`
  static Uint8List mkEnvelope(String userId, String kdfId) => _build('mk', [userId, kdfId]);

  /// `lk\x00<userId>\x00<libraryId>`
  static Uint8List libraryKey(String userId, String libraryId) => _build('lk', [userId, libraryId]);

  /// `uk\x00<userId>`：`UK` 私钥封装（`users.uk_priv_wrapped`）。
  ///
  /// 相册成员信封用 `UK` 公钥做 ECIES，因此接收方必须先能取出自己的 `UK` 私钥。
  static Uint8List ukEnvelope(String userId) => _build('uk', [userId]);

  /// `ak\x00<albumId>\x00<epoch>\x00<userId>`
  static Uint8List albumKey(String albumId, int epoch, String userId) =>
      _build('ak', [albumId, epoch.toString(), userId]);

  /// `item\x00<albumId>\x00<assetId>\x00<epoch>`
  /// 相册名密文：`album-name\0albumId\0epoch`（名字不能被搬到别的册子里用）。
  static Uint8List albumName(String albumId, int epoch) =>
      _build('album-name', [albumId, '$epoch']);

  static Uint8List albumItem(String albumId, String assetId, int epoch) =>
      _build('item', [albumId, assetId, epoch.toString()]);

  /// 故事标题密文：`story-title\0albumId\0storyId\0epoch`
  ///
  /// 与相册名分开：标题不能被搬到另一个故事里用，也不能换 epoch 复用。
  static Uint8List storyTitle(String albumId, String storyId, int epoch) =>
      _build('story-title', [albumId, storyId, '$epoch']);

  /// 应用锁封装：`lock\0userId`（换账号解不开旧封装，§8.13.5）。
  static Uint8List appLock(String userId) => _build('lock', [userId]);

  /// 相册口令信封：`album-password\0albumId\0epoch`（信封不能被搬到别的册子或纪元）。
  static Uint8List albumPassword(String albumId, int epoch) =>
      _build('album-password', [albumId, '$epoch']);

  /// `link\x00<linkId>\x00<assetId>\x00<variant>`
  static Uint8List shareLinkItem(String linkId, String assetId, String variant) =>
      _build('link', [linkId, assetId, variant]);
}
