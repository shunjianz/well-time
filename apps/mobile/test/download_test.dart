import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:weiweishiguang/core/crypto/container.dart';
import 'package:weiweishiguang/core/crypto/mk_unseal.dart';
import 'package:weiweishiguang/core/download/downloader.dart';
import 'package:weiweishiguang/core/library/api.dart';
import 'package:weiweishiguang/core/library/models.dart';

/// 假解密器：把解密收到的密钥记下来，并按测试侧约定的 XOR 还原明文。
class _RecordingDecrypter implements SlotDecrypter {
  Uint8List? lastKey;
  Uint8List? lastHeader;
  int? lastChunkSize;

  @override
  Future<Uint8List> decrypt({
    required Uint8List key,
    required Uint8List header,
    required Uint8List body,
    required int chunkSize,
  }) async {
    lastKey = Uint8List.fromList(key);
    lastHeader = Uint8List.fromList(header);
    lastChunkSize = chunkSize;
    final out = Uint8List(body.length);
    for (var i = 0; i < body.length; i++) {
      out[i] = body[i] ^ key[i % key.length];
    }
    return out;
  }
}

class _FakeApi implements LibraryReadApi {
  _FakeApi(this.slot);

  final SignedSlot slot;

  /// 最近一次取签名地址时的相册上下文（验证"相册视图带令牌"）。
  String? lastAlbumId;
  Map<String, String>? lastHeaders;

  @override
  Future<List<SignedSlot>> fetchSlots(
    List<SlotRequest> requests, {
    String? albumId,
    Map<String, String>? headers,
  }) async {
    lastAlbumId = albumId;
    lastHeaders = headers;
    return <SignedSlot>[slot];
  }

  @override
  Future<LibraryPage> fetchAssets({
    String? cursor,
    int limit = 60,
    bool groupByDay = true,
    LibraryFilter filter = const LibraryFilter(),
  }) async => const LibraryPage(
    items: <LibraryAsset>[],
    groups: <DayGroup>[],
    totalCount: 0,
    hasMore: false,
  );

  @override
  Future<ChangeBatch> fetchChanges({int? since, int limit = 500}) async =>
      const ChangeBatch(changes: <ChangeEntry>[], nextSeq: 0, hasMore: false);

  @override
  Future<LibraryUsage> fetchUsage() async => throw UnimplementedError();
}

class _BytesFetcher implements CiphertextFetcher {
  _BytesFetcher(this.bytes);

  Uint8List bytes;

  @override
  Future<Uint8List> fetch(String url) async => bytes;
}

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// 用 XOR "加密"造一个可还原的容器：只为验证下载器的校验顺序与密钥选择。
Uint8List _seal(
  Uint8List plaintext,
  Uint8List key,
  Uint8List header,
  int chunkSize,
) {
  final body = Uint8List(plaintext.length);
  for (var i = 0; i < plaintext.length; i++) {
    body[i] = plaintext[i] ^ key[i % key.length];
  }
  return buildContainer(
    header24: header,
    chunkSize: chunkSize,
    ciphertextChunks: <Uint8List>[body],
  );
}

void main() {
  final libraryKey = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
  final dedupeTag = Uint8List.fromList(List<int>.generate(32, (i) => i + 100));
  final dedupeTagHex = _hex(dedupeTag);
  final plaintext = Uint8List.fromList(
    utf8.encode('娓娓时光 · 原图字节 · 一 byte 不差' * 4),
  );
  final header = Uint8List.fromList(List<int>.generate(24, (i) => 200 + i));
  const chunkSize = 64;

  final fk = deriveFkFromLibraryKey(
    libraryKey: libraryKey,
    dedupeTag: dedupeTag,
  );

  LibraryAsset asset({String variant = 'original'}) => LibraryAsset(
    assetId: '9H4M2KXQ7T3ZP8VA',
    mediaType: 'photo',
    source: 'camera',
    takenDay: '2026-11-02',
    dedupeTag: dedupeTagHex,
    hashAlg: 'blake3-256-1',
    verifyState: 'verified',
    ciphertextSize: plaintext.length,
    variants: const <String>['thumb', 'preview'],
    resourceRoles: const <String>['photo'],
  );

  test('下载解密：校验密文、按 FK 解 original、明文 SHA-256 与原文件一致', () async {
    final container = _seal(plaintext, fk, header, chunkSize);
    final decrypter = _RecordingDecrypter();
    final downloader = AssetDownloader(
      api: _FakeApi(
        SignedSlot(
          assetId: '9H4M2KXQ7T3ZP8VA',
          resourceRole: 'photo',
          variant: 'original',
          url: 'https://objects.example/u/x.bin',
          ciphertextSize: container.length,
          ciphertextSha256: _hex(sha256.convert(container).bytes),
          header: base64.encode(header),
          chunkSize: chunkSize,
          alg: 'xchacha20p1305-1',
        ),
      ),
      fetcher: _BytesFetcher(container),
      decrypter: decrypter,
    );

    final originalSha = Uint8List.fromList(sha256.convert(plaintext).bytes);
    final result = await downloader.download(
      asset: asset(),
      libraryKey: libraryKey,
      expectedPlaintextSha256: originalSha,
    );

    expect(result.bytes, plaintext);
    expect(result.plaintextSha256, originalSha);
    expect(decrypter.lastKey, fk, reason: 'original 应直接用 FK');
    expect(decrypter.lastHeader, header);
    expect(decrypter.lastChunkSize, chunkSize);
  });

  test('thumb 走 FK_variant，而不是复用 FK', () async {
    final thumbKey = deriveFkVariant(fk: fk, variant: 'thumb');
    final container = _seal(plaintext, thumbKey, header, chunkSize);
    final decrypter = _RecordingDecrypter();
    final downloader = AssetDownloader(
      api: _FakeApi(
        SignedSlot(
          assetId: '9H4M2KXQ7T3ZP8VA',
          resourceRole: 'photo',
          variant: 'thumb',
          url: 'https://objects.example/u/thumb.bin',
          ciphertextSize: container.length,
          ciphertextSha256: _hex(sha256.convert(container).bytes),
          header: base64.encode(header),
          chunkSize: chunkSize,
          alg: 'xchacha20p1305-1',
        ),
      ),
      fetcher: _BytesFetcher(container),
      decrypter: decrypter,
    );

    await downloader.download(
      asset: asset(),
      libraryKey: libraryKey,
      variant: 'thumb',
    );
    expect(decrypter.lastKey, thumbKey);
    expect(decrypter.lastKey, isNot(fk));
  });

  test('密文哈希不符：拒绝解密（先校验后解密）', () async {
    final container = _seal(plaintext, fk, header, chunkSize);
    final decrypter = _RecordingDecrypter();
    final downloader = AssetDownloader(
      api: _FakeApi(
        SignedSlot(
          assetId: '9H4M2KXQ7T3ZP8VA',
          resourceRole: 'photo',
          variant: 'original',
          url: 'https://objects.example/u/x.bin',
          ciphertextSize: container.length,
          ciphertextSha256: _hex(List<int>.filled(32, 0)),
          header: base64.encode(header),
          chunkSize: chunkSize,
          alg: 'xchacha20p1305-1',
        ),
      ),
      fetcher: _BytesFetcher(container),
      decrypter: decrypter,
    );

    await expectLater(
      downloader.download(asset: asset(), libraryKey: libraryKey),
      throwsA(isA<DecryptException>()),
    );
    expect(decrypter.lastKey, isNull, reason: '校验不通过就不该进入解密');
  });

  test('头部被替换：拒绝解密（防 nonce 复用）', () async {
    final container = _seal(plaintext, fk, header, chunkSize);
    final otherHeader = Uint8List.fromList(List<int>.generate(24, (i) => i));
    final downloader = AssetDownloader(
      api: _FakeApi(
        SignedSlot(
          assetId: '9H4M2KXQ7T3ZP8VA',
          resourceRole: 'photo',
          variant: 'original',
          url: 'https://objects.example/u/x.bin',
          ciphertextSize: container.length,
          ciphertextSha256: _hex(sha256.convert(container).bytes),
          header: base64.encode(otherHeader),
          chunkSize: chunkSize,
          alg: 'xchacha20p1305-1',
        ),
      ),
      fetcher: _BytesFetcher(container),
      decrypter: _RecordingDecrypter(),
    );

    await expectLater(
      downloader.download(asset: asset(), libraryKey: libraryKey),
      throwsA(isA<DecryptException>()),
    );
  });

  test('明文哈希与原文件不一致：判为校验失败', () async {
    final container = _seal(plaintext, fk, header, chunkSize);
    final downloader = AssetDownloader(
      api: _FakeApi(
        SignedSlot(
          assetId: '9H4M2KXQ7T3ZP8VA',
          resourceRole: 'photo',
          variant: 'original',
          url: 'https://objects.example/u/x.bin',
          ciphertextSize: container.length,
          ciphertextSha256: _hex(sha256.convert(container).bytes),
          header: base64.encode(header),
          chunkSize: chunkSize,
          alg: 'xchacha20p1305-1',
        ),
      ),
      fetcher: _BytesFetcher(container),
      decrypter: _RecordingDecrypter(),
    );

    await expectLater(
      downloader.download(
        asset: asset(),
        libraryKey: libraryKey,
        expectedPlaintextSha256: Uint8List.fromList(List<int>.filled(32, 7)),
      ),
      throwsA(isA<DecryptException>()),
    );
  });

  test('相册视图取图：签名 URL 带 albumId 与 X-Album-Grant', () async {
    final container = _seal(plaintext, fk, header, chunkSize);
    final api = _FakeApi(
      SignedSlot(
        assetId: '9H4M2KXQ7T3ZP8VA',
        resourceRole: 'photo',
        variant: 'original',
        url: 'https://objects.example/u/x.bin',
        ciphertextSize: container.length,
        ciphertextSha256: _hex(sha256.convert(container).bytes),
        header: base64.encode(header),
        chunkSize: chunkSize,
        alg: 'xchacha20p1305-1',
      ),
    );
    final downloader = AssetDownloader(
      api: api,
      fetcher: _BytesFetcher(container),
      decrypter: _RecordingDecrypter(),
      // 相册里"我"刚解锁拿到的令牌。
      grantToken: (albumId) => 'grant-$albumId',
    );

    await downloader.download(
      asset: asset(),
      libraryKey: libraryKey,
      albumId: 'ALBUMAAAAAAAAAAA',
    );
    expect(api.lastAlbumId, 'ALBUMAAAAAAAAAAA');
    expect(api.lastHeaders, <String, String>{
      'X-Album-Grant': 'grant-ALBUMAAAAAAAAAAA',
    });

    // 云图库自己的宫格：不带相册上下文，也不带令牌。
    await downloader.download(asset: asset(), libraryKey: libraryKey);
    expect(api.lastAlbumId, isNull);
    expect(api.lastHeaders, isNull);
  });
}
