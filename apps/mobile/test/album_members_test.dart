import 'dart:convert' show base64;
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sodium_libs/sodium_libs_sumo.dart';
import 'package:weiweishiguang/core/albums/album_crypto.dart';
import 'package:weiweishiguang/core/albums/api.dart';
import 'package:weiweishiguang/core/albums/controller.dart';
import 'package:weiweishiguang/core/albums/models.dart';
import 'package:weiweishiguang/core/albums/password.dart';
import 'package:weiweishiguang/core/crypto/envelope_aad.dart';
import 'package:weiweishiguang/core/crypto/kdf.dart';
import 'package:weiweishiguang/core/crypto/mk_unseal.dart';
import 'package:weiweishiguang/core/download/downloader.dart'
    show DecryptException;
import 'package:weiweishiguang/core/unlock/unlock_session.dart';

/// 成员邀请与相册密钥信封（Phase 1-2，§8.4.2 / §8.4.3）。
///
/// 这里全部走**真 libsodium**（X25519 + HKDF + XChaCha20-Poly1305），
/// 验证的是"成员看不到 AK 就解不开"与"移出后拿不到新 epoch"这两条边界，
/// 而不是假实现的自洽。
void main() {
  late SodiumSumo sodium;

  setUpAll(() async {
    sodium = await _initSodium();
  });

  /// 造一个身份：解锁会话 + 相册钥匙。`seed` 只用来错开固定的密钥材料。
  ({UnlockSession session, AlbumCrypto crypto, Uint8List ukPub}) identity(
    String userId,
    int seed,
  ) {
    final entropy = Uint8List.fromList(
      List<int>.generate(32, (i) => (i * 5 + seed) & 0xff),
    );
    final mk = Uint8List.fromList(
      List<int>.generate(32, (i) => (i * 9 + seed * 3) & 0xff),
    );
    final lk = Uint8List.fromList(
      List<int>.generate(32, (i) => (i * 3 + seed * 7) & 0xff),
    );
    final ukPriv = Uint8List.fromList(
      List<int>.generate(32, (i) => (i * 11 + seed * 13) & 0xff),
    );
    final securePriv = sodium.secureCopy(ukPriv);
    final ukPub = sodium.crypto.scalarmult.base(n: securePriv);
    securePriv.dispose();
    final session = UnlockSession(
      sodium: sodium,
      autoLockAfter: const Duration(minutes: 5),
    );
    session.unlockWithRecoveryCode(
      entropy: entropy,
      userId: userId,
      libraryId: 'L1BRARYAAAAAAAAA',
      mkEnvelope: _seal(
        sodium,
        key: hkdfSha256(
          ikm: entropy,
          info: kdfInfo(kInfoKekRecovery),
          length: 32,
        ),
        plain: mk,
        aad: EnvelopeAad.mkEnvelope(userId, kMkKdfIdRecovery),
      ),
      lkWrapped: _seal(
        sodium,
        key: mk,
        plain: lk,
        aad: EnvelopeAad.libraryKey(userId, 'L1BRARYAAAAAAAAA'),
      ),
      ukPrivWrapped: _seal(
        sodium,
        key: mk,
        plain: ukPriv,
        aad: EnvelopeAad.ukEnvelope(userId),
      ),
      ukPub: ukPub,
    );
    return (
      session: session,
      crypto: AlbumCrypto(
        sodium: sodium,
        session: session,
        scalarmult: sodium.crypto.scalarmult,
      ),
      ukPub: ukPub,
    );
  }

  test('ECIES 信封：只有收件人的 UK 私钥能解，AAD 绑定 albumId / epoch / userId', () {
    const albumId = 'ALBUMAAAAAAAAAAA';
    final owner = identity('OWNERRRRRRRRRRRR', 1);
    final member = identity('MEMBERRRRRRRRRRR', 5);
    final stranger = identity('STRANGERRRRRRRRR', 9);

    final material = owner.crypto.createAlbumKeys(
      albumId: albumId,
      name: '家庭相册',
    );
    // 建册信封就是"用本人 UK 公钥封的"，自己解自己的必须成立。
    final opened = owner.crypto.openAlbumKey(
      albumId: albumId,
      epoch: 1,
      akWrappedBase64: material.akWrapped,
    );
    expect(opened, equals(material.ak));

    // 用成员的 UK 公钥代补一条信封（邀请者离线也不影响）。
    final forMember = owner.crypto.wrapAkForMember(
      albumId: albumId,
      epoch: 1,
      ak: material.ak,
      memberUserId: 'MEMBERRRRRRRRRRR',
      memberUkPub: member.ukPub,
    );
    expect(forMember.length, greaterThan(0));
    expect(
      member.crypto.openAlbumKey(
        albumId: albumId,
        epoch: 1,
        akWrappedBase64: forMember,
      ),
      equals(material.ak),
      reason: '成员拿到自己的信封必须能解出同一把 AK',
    );

    // 别人（哪怕持有另一把 UK 私钥）解不开这条信封。
    expect(
      () => stranger.crypto.openAlbumKey(
        albumId: albumId,
        epoch: 1,
        akWrappedBase64: forMember,
      ),
      throwsA(isA<DecryptException>()),
    );
    // AAD 绑定：换个 epoch 就解不开（信封不能被挪到别的纪元用）。
    expect(
      () => member.crypto.openAlbumKey(
        albumId: albumId,
        epoch: 2,
        akWrappedBase64: forMember,
      ),
      throwsA(isA<DecryptException>()),
    );
    // AAD 绑定：换个 albumId 也解不开。
    expect(
      () => member.crypto.openAlbumKey(
        albumId: 'ALBUMBBBBBBBBBBB',
        epoch: 1,
        akWrappedBase64: forMember,
      ),
      throwsA(isA<DecryptException>()),
    );
  });

  test('补信封：成员接受后由任一在线成员封装，成员侧可直接进相册', () async {
    const albumId = 'ALBUMAAAAAAAAAAA';
    final owner = identity('OWNERRRRRRRRRRRR', 2);
    final member = identity('MEMBERRRRRRRRRRR', 6);
    final material = owner.crypto.createAlbumKeys(
      albumId: albumId,
      name: '旅行的照片',
    );

    final api = _FakeAlbumsApi(album: _albumOf(albumId, material.akWrapped));
    api.created_ = <Album>[api.album];
    api.members_ = <AlbumMember>[
      const AlbumMember(
        userId: 'OWNERRRRRRRRRRRR',
        role: 'owner',
        state: 'active',
        joinedEpoch: 1,
        isOwner: true,
        isSelf: true,
      ),
      AlbumMember(
        userId: 'MEMBERRRRRRRRRRR',
        role: 'view',
        state: 'active',
        joinedEpoch: 1,
        ukPub: _b64(member.ukPub),
      ),
    ];
    api.pending = const <AlbumKeyRequest>[
      AlbumKeyRequest(
        userId: 'MEMBERRRRRRRRRRR',
        epoch: 1,
        reason: 'member_accepted',
      ),
    ];
    final controller = AlbumMembersController(
      api: api,
      crypto: owner.crypto,
      album: _albumOf(albumId, material.akWrapped),
    );
    await controller.load();

    expect(controller.canFillEnvelopes, isTrue);
    await controller.fillPendingKeys();

    expect(api.rekeyCalls, 1);
    final call = api.lastRekey!;
    expect(call.reason, 'member_added');
    expect(call.expectedEpoch, 1);
    expect(call.rotated, isFalse, reason: 'A 类只补信封，不推进 epoch');
    expect(call.envelopes.single.userId, 'MEMBERRRRRRRRRRR');
    expect(call.envelopes.single.epoch, 1);
    // 代补出来的信封，成员侧能解出同一把 AK。
    expect(
      member.crypto.openAlbumKey(
        albumId: albumId,
        epoch: 1,
        akWrappedBase64: call.envelopes.single.wrappedAk,
      ),
      equals(material.ak),
    );
  });

  test('移出成员 = rekey：新 epoch 的信封不含被移出者，名字用新 AK 重加密', () async {
    const albumId = 'ALBUMAAAAAAAAAAA';
    final owner = identity('OWNERRRRRRRRRRRR', 3);
    final leaving = identity('MEMBERRRRRRRRRRR', 7);
    final material = owner.crypto.createAlbumKeys(
      albumId: albumId,
      name: '家庭相册',
    );

    final member = AlbumMember(
      userId: 'MEMBERRRRRRRRRRR',
      role: 'upload',
      state: 'active',
      joinedEpoch: 1,
      ukPub: _b64(leaving.ukPub),
    );
    final nameCt = owner.crypto.encryptName(
      albumId: albumId,
      epoch: 1,
      name: '家庭相册',
      ak: material.ak,
    );
    final api = _FakeAlbumsApi(
      album: _albumOf(albumId, material.akWrapped, nameCt: nameCt),
    );
    api.members_ = <AlbumMember>[
      AlbumMember(
        userId: 'OWNERRRRRRRRRRRR',
        role: 'owner',
        state: 'active',
        joinedEpoch: 1,
        isOwner: true,
        isSelf: true,
        ukPub: _b64(owner.ukPub),
      ),
      member,
    ];
    final controller = AlbumMembersController(
      api: api,
      crypto: owner.crypto,
      album: _albumOf(albumId, material.akWrapped, nameCt: nameCt),
    );
    controller.addListener(() {});
    await controller.load();
    expect(controller.name, '家庭相册', reason: '成员页要能解出相册名');

    await controller.removeMember(member);

    final call = api.lastRekey!;
    expect(call.reason, 'member_removed');
    expect(call.remove, contains('MEMBERRRRRRRRRRR'));
    expect(call.rotated, isTrue);
    expect(call.expectedEpoch, 1);
    // 只剩 owner：新 epoch 的信封只有一条，且不是被移出者的。
    expect(call.envelopes.length, 1);
    expect(call.envelopes.single.userId, 'OWNERRRRRRRRRRRR');
    expect(call.envelopes.single.epoch, 2);
    expect(call.nameCt, isNotNull);
    expect(call.nameAlg, 'xchacha20p1305-1');

    // 用 owner 的新信封解出新 AK，再用它解新名字密文：名字必须原样回来。
    final newAk = owner.crypto.openAlbumKey(
      albumId: albumId,
      epoch: 2,
      akWrappedBase64: call.envelopes.single.wrappedAk,
    );
    expect(
      owner.crypto.decryptName(
        albumId: albumId,
        epoch: 2,
        nameCtBase64: call.nameCt!,
        ak: newAk,
      ),
      '家庭相册',
    );
    // 新 epoch 的 AK 与旧的不同：被移出者拿着旧 AK 打不开 epoch 2 的内容。
    expect(newAk, isNot(equals(material.ak)));
    // 被移出者从头到尾没有收到任何 epoch 2 的信封。
    expect(
      call.envelopes.where((e) => e.userId == 'MEMBERRRRRRRRRRR'),
      isEmpty,
    );
  });

  test('接受邀请：从"待接受"移到"我加入的"，并带上真实角色', () async {
    final album = const Album(
      albumId: 'ALBUMAAAAAAAAAAA',
      nameCt: 'bmFtZQ==',
      nameAlg: 'xchacha20p1305-1',
      keyEpoch: 1,
      role: 'upload',
      itemCount: 0,
      memberCount: 2,
      state: 'active',
    );
    final api = _FakeAlbumsApi(album: album);
    api.invited_ = <Album>[album.copyWith(state: 'invited')];
    final controller = AlbumsController(
      api: api,
      crypto: identity('MEMBERRRRRRRRRRR', 11).crypto,
      albumIdFactory: () => 'ALBUMNEWAAAAAAAA',
    );
    await controller.load();
    expect(controller.invited.length, 1);
    expect(controller.joined, isEmpty);

    final accepted = await controller.acceptInvite('ALBUMAAAAAAAAAAA');
    expect(accepted, isNotNull);
    expect(controller.invited, isEmpty);
    expect(controller.joined.length, 1);
    expect(controller.joined.single.role, 'upload');
  });
}

Album _albumOf(String albumId, String akWrapped, {String nameCt = ''}) => Album(
  albumId: albumId,
  nameCt: nameCt,
  nameAlg: 'xchacha20p1305-1',
  keyEpoch: 1,
  role: 'owner',
  itemCount: 0,
  memberCount: 2,
  state: 'active',
  akWrapped: akWrapped,
  akAlg: AlbumKeyMaterial.akAlg,
);

String _b64(Uint8List bytes) => base64.encode(bytes);

/// 记录 rekey 入参的假接口。
class _RekeyCall {
  _RekeyCall({
    required this.expectedEpoch,
    required this.reason,
    required this.remove,
    required this.nameCt,
    required this.nameAlg,
    required this.envelopes,
    required this.rotated,
  });

  final int expectedEpoch;
  final String reason;
  final List<String> remove;
  final String? nameCt;
  final String? nameAlg;
  final List<AlbumKeyEnvelope> envelopes;
  final bool rotated;
}

class _FakeAlbumsApi implements AlbumsApi {
  _FakeAlbumsApi({required Album album}) : _album = album;

  Album _album;
  Album get album => _album;
  List<AlbumMember> members_ = const <AlbumMember>[];
  List<Album> created_ = const <Album>[];
  List<Album> joined_ = const <Album>[];
  List<Album> invited_ = const <Album>[];
  List<AlbumKeyRequest> pending = const <AlbumKeyRequest>[];

  int rekeyCalls = 0;
  _RekeyCall? lastRekey;

  @override
  Future<Album> detail(String albumId) async => _album;

  @override
  Future<List<Album>> list(String scope) async => switch (scope) {
    'created' => created_,
    'joined' => joined_,
    'invited' => invited_,
    _ => const <Album>[],
  };

  @override
  Future<List<AlbumMember>> members(String albumId) async => members_;

  @override
  Future<List<AlbumKeyRequest>> keyRequests(String albumId) async => pending;

  @override
  Future<List<AlbumKeyEnvelope>> keys(String albumId) async =>
      const <AlbumKeyEnvelope>[];

  @override
  Future<Album> acceptInvite(String albumId) async {
    invited_ = invited_
        .where((a) => a.albumId != albumId)
        .toList(growable: false);
    _album = _album.copyWith(state: 'active');
    joined_ = <Album>[_album, ...joined_];
    return _album;
  }

  @override
  Future<AlbumMember> invite(
    String albumId, {
    required String phone,
    required String role,
  }) async {
    final member = AlbumMember(
      userId: 'INVITEDRRRRRRRRR',
      role: role,
      state: 'invited',
      joinedEpoch: _album.keyEpoch,
    );
    members_ = <AlbumMember>[...members_, member];
    return member;
  }

  @override
  Future<AlbumMember> updateRole(
    String albumId,
    String userId,
    String role,
  ) async {
    final updated = AlbumMember(
      userId: userId,
      role: role,
      state: 'active',
      joinedEpoch: 1,
    );
    members_ = members_
        .map((m) => m.userId == userId ? updated : m)
        .toList(growable: false);
    return updated;
  }

  @override
  Future<AlbumRekeyResult> rekey(
    String albumId, {
    required int expectedEpoch,
    required String reason,
    List<String> remove = const <String>[],
    String? nameCt,
    String? nameAlg,
    required List<AlbumKeyEnvelope> envelopes,
  }) async {
    rekeyCalls++;
    final rotated = reason != 'member_added';
    lastRekey = _RekeyCall(
      expectedEpoch: expectedEpoch,
      reason: reason,
      remove: remove,
      nameCt: nameCt,
      nameAlg: nameAlg,
      envelopes: envelopes,
      rotated: rotated,
    );
    _album = Album(
      albumId: _album.albumId,
      nameCt: nameCt ?? _album.nameCt,
      nameAlg: nameAlg ?? _album.nameAlg,
      keyEpoch: rotated ? expectedEpoch + 1 : expectedEpoch,
      role: _album.role,
      itemCount: _album.itemCount,
      memberCount: remove.isEmpty
          ? _album.memberCount
          : _album.memberCount - remove.length,
      state: _album.state,
      akWrapped: _album.akWrapped,
      akAlg: _album.akAlg,
    );
    pending = const <AlbumKeyRequest>[];
    return AlbumRekeyResult(
      album: _album,
      keyEpoch: _album.keyEpoch,
      rotated: rotated,
      removed: remove.length,
      envelopes: envelopes.length,
    );
  }

  @override
  Future<Album> create({
    required String albumId,
    required String nameCt,
    required String akWrapped,
    String nameAlg = 'xchacha20p1305-1',
    String akAlg = 'ecies-x25519-hkdf-1',
  }) async => _album;

  @override
  Future<AlbumItemsPage> items(
    String albumId, {
    String? cursor,
    int limit = 60,
    bool groupByDay = true,
    String scope = 'all',
    String? storyId,
  }) async => const AlbumItemsPage();

  // 故事不在本文件覆盖范围内：给最小实现，保持接口可编译。
  @override
  Future<AlbumStoriesPage> stories(
    String albumId, {
    String? cursor,
    int limit = 20,
  }) async => const AlbumStoriesPage();

  @override
  Future<AlbumStory> createStory(
    String albumId, {
    required String storyId,
    String storyDate = '',
    String titleCt = '',
  }) async => throw UnimplementedError('本用例不建故事');

  @override
  Future<AlbumStoryView> storyDetail(
    String albumId,
    String storyId, {
    String? cursor,
    int limit = 60,
  }) async => throw UnimplementedError('本用例不看故事');

  @override
  Future<AlbumStory> updateStory(
    String albumId,
    String storyId, {
    String storyDate = '',
    String? titleCt,
  }) async => throw UnimplementedError('本用例不改故事');

  @override
  Future<int> deleteStory(String albumId, String storyId) async => 0;

  @override
  Future<int> assignStory(
    String albumId, {
    String? storyId,
    required List<String> assetIds,
  }) async => assetIds.length;

  // 口令不在本文件覆盖范围内：给最小实现，保持接口可编译。
  @override
  Future<AlbumPasswordInfo> passwordInfo(String albumId) async =>
      const AlbumPasswordInfo(enabled: false, keyEpoch: 1);

  @override
  Future<AlbumPasswordInfo> setPassword(
    String albumId,
    AlbumPasswordPayload payload,
  ) async => throw UnimplementedError('本用例不设口令');

  @override
  Future<void> disablePassword(String albumId) async {}

  @override
  Future<AlbumGrant> unlockPassword(String albumId, String verifier) async =>
      throw UnimplementedError('本用例不解锁');

  @override
  bool hasGrant(String albumId) => false;

  @override
  Future<int> addItems(String albumId, List<AlbumItemRequest> items) async =>
      items.length;

  @override
  Future<int> removeItems(String albumId, List<String> assetIds) async =>
      assetIds.length;

  @override
  Future<Album> trash(String albumId) async => _album;

  @override
  Future<Album> restore(String albumId) async => _album;

  @override
  Future<void> purge(String albumId) async {}
}

Future<SodiumSumo> _initSodium() {
  final override = Platform.environment['WT_LIBSODIUM'];
  final name = override == null || override.isEmpty ? 'libsodium.so' : override;
  return SodiumSumoInit.init(() => DynamicLibrary.open(name));
}

Uint8List _seal(
  Sodium sodium, {
  required Uint8List key,
  required Uint8List plain,
  required Uint8List aad,
}) {
  final nonce = Uint8List.fromList(
    List<int>.generate(24, (i) => (i * 3 + 7) & 0xff),
  );
  final secureKey = sodium.secureCopy(key);
  try {
    final body = sodium.crypto.aeadXChaCha20Poly1305IETF.encrypt(
      message: plain,
      nonce: nonce,
      key: secureKey,
      additionalData: aad,
    );
    return Uint8List.fromList(<int>[...nonce, ...body]);
  } finally {
    secureKey.dispose();
  }
}
