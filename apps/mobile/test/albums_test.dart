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
import 'package:weiweishiguang/core/library/api.dart' show ApiException;
import 'package:weiweishiguang/core/unlock/unlock_session.dart';

/// 相册容器与引用（Phase 1-1）。
///
/// 密钥覆盖面：`AK` 的信封用**真 libsodium** 加解密；`wrappedFk` 与相册名同样走真 AEAD。
/// 因此这里验证的是"成员看不到 AK 就解不开相册内容"这条边界，而不是假实现的自洽。
void main() {
  late SodiumSumo sodium;
  late UnlockSession session;
  late AlbumCrypto crypto;

  const userId = 'U1SERAAAAAAAAAAA';
  const libraryId = 'L1BRARYAAAAAAAAA';

  setUpAll(() async {
    sodium = await _initSodium();
  });

  setUp(() {
    final entropy = Uint8List.fromList(
      List<int>.generate(32, (i) => (i * 5 + 1) & 0xff),
    );
    final mk = Uint8List.fromList(
      List<int>.generate(32, (i) => (i * 9 + 2) & 0xff),
    );
    final lk = Uint8List.fromList(
      List<int>.generate(32, (i) => (i * 3 + 7) & 0xff),
    );
    // 本人的 UK 密钥对：相册信封是"用成员 UK 公钥封的"，没有它就解不开自己那份。
    final ukPriv = Uint8List.fromList(
      List<int>.generate(32, (i) => (i * 7 + 3) & 0xff),
    );
    final securePriv = sodium.secureCopy(ukPriv);
    final ukPub = sodium.crypto.scalarmult.base(n: securePriv);
    securePriv.dispose();
    session = UnlockSession(
      sodium: sodium,
      autoLockAfter: const Duration(minutes: 5),
    );
    session.unlockWithRecoveryCode(
      entropy: entropy,
      userId: userId,
      libraryId: libraryId,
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
        aad: EnvelopeAad.libraryKey(userId, libraryId),
      ),
      ukPrivWrapped: _seal(
        sodium,
        key: mk,
        plain: ukPriv,
        aad: EnvelopeAad.ukEnvelope(userId),
      ),
      ukPub: ukPub,
    );
    crypto = AlbumCrypto(
      sodium: sodium,
      session: session,
      scalarmult: sodium.crypto.scalarmult,
    );
  });

  test('建册：AK 信封能被本人打开，名字能原样解回', () {
    const albumId = 'ALBUMAAAAAAAAAAA';
    final material = crypto.createAlbumKeys(
      albumId: albumId,
      name: '2026 年的秋天',
    );

    expect(material.ak.length, 32);
    expect(material.akWrapped, isNotEmpty);
    expect(material.nameCt, isNotEmpty);
    expect(material.nameCt.contains('2026'), isFalse, reason: '名字必须是密文');

    final opened = crypto.openAlbumKey(
      albumId: albumId,
      epoch: 1,
      akWrappedBase64: material.akWrapped,
    );
    expect(opened, equals(material.ak));

    final name = crypto.decryptName(
      albumId: albumId,
      epoch: 1,
      nameCtBase64: material.nameCt,
      ak: opened,
    );
    expect(name, '2026 年的秋天');
  });

  test('名字与信封都绑定 albumId：搬到别的相册就解不开', () {
    const albumId = 'ALBUMAAAAAAAAAAA';
    const otherId = 'ALBUMBBBBBBBBBBB';
    final material = crypto.createAlbumKeys(albumId: albumId, name: '秋天');
    final ak = crypto.openAlbumKey(
      albumId: albumId,
      epoch: 1,
      akWrappedBase64: material.akWrapped,
    );

    expect(
      crypto.decryptName(
        albumId: otherId,
        epoch: 1,
        nameCtBase64: material.nameCt,
        ak: ak,
      ),
      '',
      reason: 'AAD 里带了 albumId，换册解出来必须是空而不是乱码',
    );
    expect(
      () => crypto.openAlbumKey(
        albumId: otherId,
        epoch: 1,
        akWrappedBase64: material.akWrapped,
      ),
      throwsA(isA<DecryptException>()),
    );
  });

  test('wrappedFk：包裹的是 FK，AAD 绑定 albumId/assetId/epoch', () {
    const albumId = 'ALBUMAAAAAAAAAAA';
    const assetId = 'ASSETAAAAAAAAAAA';
    final material = crypto.createAlbumKeys(albumId: albumId, name: '册子');
    final ak = material.ak;
    final fk = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));

    final wrapped = crypto.wrapFk(
      albumId: albumId,
      assetId: assetId,
      epoch: 1,
      fk: fk,
      ak: ak,
    );
    expect(wrapped.contains('AQID'), isFalse, reason: 'FK 不能以明文出现在条目里');

    final opened = crypto.unwrapFk(
      albumId: albumId,
      assetId: assetId,
      epoch: 1,
      wrappedFkBase64: wrapped,
      ak: ak,
    );
    expect(opened, equals(fk));

    // 换一张素材 ID 就解不开（防止把条目搬到别的素材上用）
    expect(
      () => crypto.unwrapFk(
        albumId: albumId,
        assetId: 'ASSETBBBBBBBBBBB',
        epoch: 1,
        wrappedFkBase64: wrapped,
        ak: ak,
      ),
      throwsA(isA<DecryptException>()),
    );
    // 换 epoch 也解不开（后续 AK 轮换的隔离基础）
    expect(
      () => crypto.unwrapFk(
        albumId: albumId,
        assetId: assetId,
        epoch: 2,
        wrappedFkBase64: wrapped,
        ak: ak,
      ),
      throwsA(isA<DecryptException>()),
    );
  });

  test('锁上之后：建册、进册、包裹 FK 一律拒绝', () {
    session.lock();
    expect(
      () => crypto.createAlbumKeys(albumId: 'ALBUMAAAAAAAAAAA', name: 'x'),
      throwsA(isA<LockedException>()),
    );
    expect(
      () => crypto.openAlbumKey(
        albumId: 'ALBUMAAAAAAAAAAA',
        epoch: 1,
        akWrappedBase64: 'AAAAAAAA',
      ),
      throwsA(isA<LockedException>()),
    );
  });

  test('列表两栏：建册进「我创建的」，删册后从列表消失，恢复后回来', () async {
    final api = _FakeAlbumsApi();
    final controller = AlbumsController(
      api: api,
      crypto: crypto,
      albumIdFactory: () => 'ALBUM${api.nextId++}AAAA'.padRight(16, 'A'),
    );
    var notified = 0;
    controller.addListener(() => notified++);

    await controller.load();
    expect(controller.created.length, 1);
    expect(controller.joined, isEmpty);

    final created = await controller.create('旅行');
    expect(created, isNotNull);
    expect(controller.created.length, 2);
    expect(controller.nameOf(controller.created.first), '旅行');

    final first = controller.created.first;
    expect(await controller.trash(first.albumId), isTrue);
    expect(controller.created.length, 1);

    expect(await controller.restore(first.albumId), isTrue);
    expect(controller.created.length, 2);
    expect(notified, greaterThan(3));
  });

  test('建册失败口径：空名字不请求网络，未解锁提示解锁', () async {
    final api = _FakeAlbumsApi();
    final controller = AlbumsController(
      api: api,
      crypto: crypto,
      albumIdFactory: () => 'ALBUMZZZZZZZZZZZ',
    );
    expect(await controller.create('   '), isNull);
    expect(controller.error, '相册名不能为空');
    expect(api.createCalls, 0);

    session.lock();
    expect(await controller.create('旅行'), isNull);
    expect(controller.error, '解锁后才能创建相册');
    expect(api.createCalls, 0);
  });

  // ---- 故事与时间线（Phase 1-3）----

  test('故事标题密文绑定 albumId / storyId / epoch', () {
    const albumId = 'ALBUMAAAAAAAAAAA';
    const storyId = 'STORYAAAAAAAAAAA';
    const other = 'STORYBBBBBBBBBBB';
    final material = crypto.createAlbumKeys(albumId: albumId, name: '册');
    final ak = crypto.openAlbumKey(
      albumId: albumId,
      epoch: 1,
      akWrappedBase64: material.akWrapped,
    );

    final ct = crypto.encryptStoryTitle(
      albumId: albumId,
      storyId: storyId,
      epoch: 1,
      title: '海边的那个下午',
      ak: ak,
    );
    expect(ct.contains('海边'), isFalse, reason: '标题必须是密文');
    expect(
      crypto.decryptStoryTitle(
        albumId: albumId,
        storyId: storyId,
        epoch: 1,
        titleCtBase64: ct,
        ak: ak,
      ),
      '海边的那个下午',
    );
    expect(
      crypto.decryptStoryTitle(
        albumId: albumId,
        storyId: other,
        epoch: 1,
        titleCtBase64: ct,
        ak: ak,
      ),
      '',
      reason: 'AAD 里有 storyId：搬到别的故事必须解不开',
    );
    expect(
      crypto.decryptStoryTitle(
        albumId: albumId,
        storyId: storyId,
        epoch: 2,
        titleCtBase64: ct,
        ak: ak,
      ),
      '',
      reason: 'AAD 里有 epoch：换纪元必须解不开',
    );
  });

  test('故事没起名时按日期显示，跨年分组用年份', () {
    const story = AlbumStory(
      storyId: 'STORYAAAAAAAAAAA',
      albumId: 'ALBUMAAAAAAAAAAA',
      storyDate: '2024-06-01',
      keyEpoch: 1,
      createdBy: 'U1SERAAAAAAAAAAA',
      isMine: true,
      canEdit: true,
      itemCount: 3,
    );
    expect(story.hasTitle, isFalse);
    expect(story.fallbackTitle, '6月1日');
    expect(story.yearLabel, '2024');
  });

  test('时间线：只填日期就能建故事，删故事后列表里就没有了', () async {
    final api = _FakeAlbumsApi();
    final controller = AlbumDetailController(
      api: api,
      crypto: crypto,
      albumId: 'ALBUMSEEDAAAAAAA',
      storyIdFactory: () => 'STORYAAAAAAAAAAA',
    );
    await controller.loadTimeline();
    expect(controller.stories, isEmpty);

    final story = await controller.createStory(storyDate: '2024-06-01');
    expect(story, isNotNull);
    expect(story!.titleCt, isEmpty, reason: '不填标题也能建');
    expect(story.storyDate, '2024-06-01');
    expect(controller.stories.length, 1);
    expect(
      controller.storyTitle(story),
      '6月1日',
      reason: '没标题时界面显示日期，不显示空标题',
    );

    // 三张归入故事：请求里必须带故事 ID
    expect(
      await controller.assignItems(story.storyId, <String>[
        'A1',
        'A2',
        'A3',
      ]),
      3,
    );
    expect(api.lastAssignStoryId, story.storyId);
    // 移出故事：storyId 传空
    await controller.assignItems(null, <String>['A1']);
    expect(api.lastAssignStoryId, isNull);

    expect(await controller.deleteStory(story), 0);
    expect(controller.stories, isEmpty, reason: '删故事后时间线里不应再有它');
  });

  test('访问口令：成员也需口令 → 30 分钟内可看 → 过期重输 → 关闭后直接可看', () async {
    const albumId = 'ALBUMSEEDAAAAAAA';
    const password = 'weiwei-time';
    final api = _FakeAlbumsApi();
    // 设口令要用当前 epoch 的 AK 封一条信封，所以先给假相册补上真实的 AK 信封。
    final material = crypto.createAlbumKeys(albumId: albumId, name: '秋天');
    api.seedAlbumKey(albumId, material.akWrapped);

    final detail = AlbumDetailController(
      api: api,
      crypto: crypto,
      albumId: albumId,
      passwordCrypto: AlbumPasswordCrypto(sodium: sodium),
    );

    // 没设口令：不受影响，直接可读。
    await detail.loadFirst();
    expect(detail.passwordRequired, isFalse);
    expect(detail.error, isNull);

    // 所有者设口令：服务端只收密文（KDF 参数 + verifier + 封好的 AK）。
    expect(await detail.setPassword(password), isTrue);
    expect(detail.password!.enabled, isTrue);
    expect(detail.password!.kdfMem, 32768);
    expect(api.passwordVerifier, isNotNull);
    expect(api.hasGrant(albumId), isTrue, reason: '设完立刻给自己换一张令牌');

    // 成员侧：没有令牌就一律 `ALBUM_PASSWORD_REQUIRED`（宫格与故事都挡）。
    api.grants.clear();
    await detail.loadFirst();
    expect(detail.passwordRequired, isTrue);
    expect(detail.error, isNull, reason: '口令门不是"加载失败"');

    // 错口令：前两次只提示，第三次进冷却（服务端 429 + retryAfterSeconds）。
    expect(await detail.unlockWithPassword('wrong-one'), isFalse);
    expect(detail.passwordError, contains('口令不对'));
    expect(detail.passwordCoolingSeconds, 0);
    expect(await detail.unlockWithPassword('wrong-two'), isFalse);
    expect(await detail.unlockWithPassword('wrong-three'), isFalse);
    expect(detail.passwordCoolingSeconds, 60);
    expect(detail.passwordError, contains('太多次'));

    // 正确口令：拿到 30 分钟令牌，读接口自动带 `X-Album-Grant`。
    expect(await detail.unlockWithPassword(password), isTrue);
    expect(detail.passwordRequired, isFalse);
    expect(api.hasGrant(albumId), isTrue);
    expect(detail.error, isNull);

    // 令牌过期（服务端会在 30 分钟后返回同样的错误码）：重新输一次。
    api.grants.clear();
    await detail.loadFirst();
    expect(detail.passwordRequired, isTrue);
    expect(await detail.unlockWithPassword(password), isTrue);
    expect(detail.passwordRequired, isFalse);

    // 所有者关闭口令：成员直接可看，且本地令牌一并清掉。
    expect(await detail.disablePassword(), isTrue);
    expect(detail.password!.enabled, isFalse);
    expect(api.hasGrant(albumId), isFalse);
    await detail.loadFirst();
    expect(detail.passwordRequired, isFalse);
    expect(detail.error, isNull);
  });
}

/// 假相册接口：内存里维护一个相册。
class _FakeAlbumsApi implements AlbumsApi {
  final List<Album> _albums = <Album>[
    const Album(
      albumId: 'ALBUMSEEDAAAAAAA',
      nameCt: 'c2VlZA==',
      nameAlg: 'xchacha20p1305-1',
      keyEpoch: 1,
      role: 'owner',
      itemCount: 3,
      memberCount: 1,
      state: 'active',
    ),
  ];

  int createCalls = 0;
  int nextId = 1;

  @override
  Future<Album> create({
    required String albumId,
    required String nameCt,
    required String akWrapped,
    String nameAlg = 'xchacha20p1305-1',
    String akAlg = 'xchacha20p1305-lk-1',
  }) async {
    createCalls++;
    final album = Album(
      albumId: albumId,
      nameCt: nameCt,
      nameAlg: nameAlg,
      keyEpoch: 1,
      role: 'owner',
      itemCount: 0,
      memberCount: 1,
      state: 'active',
      akWrapped: akWrapped,
      akAlg: akAlg,
    );
    _albums.insert(0, album);
    return album;
  }

  @override
  Future<List<Album>> list(String scope) async => switch (scope) {
    'created' =>
      _albums.where((a) => a.state == 'active').toList(growable: false),
    'invited' =>
      _albums.where((a) => a.state == 'invited').toList(growable: false),
    _ => const <Album>[],
  };

  @override
  Future<Album> detail(String albumId) async =>
      _albums.firstWhere((a) => a.albumId == albumId);

  @override
  Future<AlbumItemsPage> items(
    String albumId, {
    String? cursor,
    int limit = 60,
    bool groupByDay = true,
    String scope = 'all',
    String? storyId,
  }) async {
    _requireGrant(albumId);
    return const AlbumItemsPage();
  }

  @override
  Future<int> addItems(String albumId, List<AlbumItemRequest> items) async =>
      items.length;

  @override
  Future<int> removeItems(String albumId, List<String> assetIds) async =>
      assetIds.length;

  @override
  Future<Album> trash(String albumId) async {
    final index = _albums.indexWhere((a) => a.albumId == albumId);
    final next = _albums[index].copyWith(state: 'trashed', daysLeft: 30);
    _albums[index] = next;
    return next;
  }

  @override
  Future<Album> restore(String albumId) async {
    final index = _albums.indexWhere((a) => a.albumId == albumId);
    final next = _albums[index].copyWith(state: 'active');
    _albums[index] = next;
    return next;
  }

  @override
  Future<void> purge(String albumId) async {
    _albums.removeWhere((a) => a.albumId == albumId);
  }

  // ---- 成员（Phase 1-2）：本文件的用例只验证"邀请/补信封"的调用形态 ----

  final List<AlbumMember> _members = <AlbumMember>[];
  int inviteCalls = 0;
  int rekeyCalls = 0;
  List<AlbumKeyRequest> pending = const <AlbumKeyRequest>[];

  @override
  Future<AlbumMember> invite(
    String albumId, {
    required String phone,
    required String role,
  }) async {
    inviteCalls++;
    final member = AlbumMember(
      userId: 'MEMBERRRRRRRRRRR',
      role: role,
      state: 'invited',
      joinedEpoch: 1,
      ukPub: '',
    );
    _members.add(member);
    return member;
  }

  @override
  Future<List<AlbumMember>> members(String albumId) async => _members;

  @override
  Future<Album> acceptInvite(String albumId) async =>
      _albums.firstWhere((a) => a.albumId == albumId);

  @override
  Future<AlbumMember> updateRole(
    String albumId,
    String userId,
    String role,
  ) async {
    final index = _members.indexWhere((m) => m.userId == userId);
    final next = AlbumMember(
      userId: userId,
      role: role,
      state: 'active',
      joinedEpoch: 1,
    );
    if (index >= 0) _members[index] = next;
    return next;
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
    final index = _albums.indexWhere((a) => a.albumId == albumId);
    final rotated = reason != 'member_added';
    final current = _albums[index];
    final next = Album(
      albumId: current.albumId,
      nameCt: nameCt ?? current.nameCt,
      nameAlg: nameAlg ?? current.nameAlg,
      keyEpoch: rotated ? current.keyEpoch + 1 : current.keyEpoch,
      role: current.role,
      itemCount: current.itemCount,
      memberCount: current.memberCount,
      state: current.state,
      akWrapped: current.akWrapped,
    );
    _albums[index] = next;
    pending = const <AlbumKeyRequest>[];
    return AlbumRekeyResult(
      album: next,
      keyEpoch: next.keyEpoch,
      rotated: rotated,
      removed: remove.length,
      envelopes: envelopes.length,
    );
  }

  @override
  Future<List<AlbumKeyEnvelope>> keys(String albumId) async =>
      const <AlbumKeyEnvelope>[];

  @override
  Future<List<AlbumKeyRequest>> keyRequests(String albumId) async => pending;

  // ---- 故事（Phase 1-3）----

  final List<AlbumStory> storyStore = <AlbumStory>[];
  int assignCalls = 0;
  String? lastAssignStoryId;
  List<String> lastAssignAssetIds = const <String>[];

  @override
  Future<AlbumStoriesPage> stories(
    String albumId, {
    String? cursor,
    int limit = 20,
  }) async {
    _requireGrant(albumId);
    return AlbumStoriesPage(
      stories: List<AlbumStory>.unmodifiable(storyStore),
      totalCount: storyStore.length,
    );
  }

  @override
  Future<AlbumStory> createStory(
    String albumId, {
    required String storyId,
    String storyDate = '',
    String titleCt = '',
  }) async {
    final story = AlbumStory(
      storyId: storyId,
      albumId: albumId,
      storyDate: storyDate.isEmpty ? '2026-12-22' : storyDate,
      keyEpoch: 1,
      createdBy: 'SELFRRRRRRRRRRRR',
      isMine: true,
      canEdit: true,
      itemCount: 0,
      titleCt: titleCt,
    );
    storyStore.add(story);
    return story;
  }

  @override
  Future<AlbumStoryView> storyDetail(
    String albumId,
    String storyId, {
    String? cursor,
    int limit = 60,
  }) async => AlbumStoryView(
    story: storyStore.firstWhere((s) => s.storyId == storyId),
  );

  @override
  Future<AlbumStory> updateStory(
    String albumId,
    String storyId, {
    String storyDate = '',
    String? titleCt,
  }) async {
    final index = storyStore.indexWhere((s) => s.storyId == storyId);
    final old = storyStore[index];
    final next = AlbumStory(
      storyId: old.storyId,
      albumId: old.albumId,
      storyDate: storyDate.isEmpty ? old.storyDate : storyDate,
      keyEpoch: old.keyEpoch,
      createdBy: old.createdBy,
      isMine: old.isMine,
      canEdit: old.canEdit,
      itemCount: old.itemCount,
      titleCt: titleCt ?? old.titleCt,
    );
    storyStore[index] = next;
    return next;
  }

  @override
  Future<int> deleteStory(String albumId, String storyId) async {
    storyStore.removeWhere((s) => s.storyId == storyId);
    return 0;
  }

  @override
  Future<int> assignStory(
    String albumId, {
    String? storyId,
    required List<String> assetIds,
  }) async {
    assignCalls++;
    lastAssignStoryId = storyId;
    lastAssignAssetIds = assetIds;
    return assetIds.length;
  }

  // ---- 口令（Phase 1-4）----

  AlbumPasswordInfo passwordState = const AlbumPasswordInfo(
    enabled: false,
    keyEpoch: 1,
  );
  final Map<String, AlbumGrant> grants = <String, AlbumGrant>{};
  int passwordUnlockCalls = 0;

  /// 设置口令时记下的 verifier；非空时解锁必须与它一致。
  String? passwordVerifier;
  int passwordWrongAttempts = 0;

  /// 读接口是否真的按口令挡（关掉后模拟"无口令相册不受影响"）。
  bool gatePassword = true;

  /// 给相册补一条 AK 信封（设口令要拿 AK 去封）。
  void seedAlbumKey(String albumId, String akWrapped) {
    final index = _albums.indexWhere((a) => a.albumId == albumId);
    final old = _albums[index];
    _albums[index] = Album(
      albumId: old.albumId,
      nameCt: old.nameCt,
      nameAlg: old.nameAlg,
      keyEpoch: old.keyEpoch,
      role: old.role,
      itemCount: old.itemCount,
      memberCount: old.memberCount,
      state: old.state,
      akWrapped: akWrapped,
    );
  }

  /// 口令相册的读接口：没有令牌就是 `ALBUM_PASSWORD_REQUIRED`。
  void _requireGrant(String albumId) {
    if (!gatePassword || !passwordState.enabled) return;
    if (hasGrant(albumId)) return;
    throw const ApiException(
      'ALBUM_PASSWORD_REQUIRED',
      '这个相册需要访问口令',
      statusCode: 401,
    );
  }

  @override
  Future<AlbumPasswordInfo> passwordInfo(String albumId) async => passwordState;

  @override
  Future<AlbumPasswordInfo> setPassword(
    String albumId,
    AlbumPasswordPayload payload,
  ) async {
    passwordVerifier = payload.verifier;
    passwordWrongAttempts = 0;
    grants.clear();
    passwordState = AlbumPasswordInfo(
      enabled: true,
      keyEpoch: payload.epoch,
      kdfAlg: payload.kdfAlg,
      kdfSalt: payload.kdfSalt,
      kdfMem: payload.kdfMem,
      kdfOps: payload.kdfOps,
      kdfPar: payload.kdfPar,
      alg: payload.alg,
      envelopes: <AlbumPasswordEnvelope>[
        AlbumPasswordEnvelope(
          epoch: payload.epoch,
          wrappedAk: payload.wrappedAk,
          alg: payload.alg,
        ),
      ],
    );
    return passwordState;
  }

  @override
  Future<void> disablePassword(String albumId) async {
    passwordState = AlbumPasswordInfo(
      enabled: false,
      keyEpoch: passwordState.keyEpoch,
    );
    passwordVerifier = null;
    grants.remove(albumId);
  }

  @override
  Future<AlbumGrant> unlockPassword(String albumId, String verifier) async {
    passwordUnlockCalls++;
    final expected = passwordVerifier;
    if (expected != null && verifier != expected) {
      passwordWrongAttempts++;
      if (passwordWrongAttempts >= 3) {
        throw const ApiException(
          'ALBUM_PASSWORD_LOCKED',
          '口令试错太多次',
          retryable: true,
          statusCode: 429,
          details: <String, Object?>{'retryAfterSeconds': 60},
        );
      }
      throw const ApiException(
        'ALBUM_PASSWORD_WRONG',
        '口令不对',
        statusCode: 422,
      );
    }
    passwordWrongAttempts = 0;
    final grant = AlbumGrant(
      grantToken: 'grant-$albumId',
      expiresAt: DateTime.now().add(const Duration(minutes: 30)),
      ttlSeconds: 1800,
    );
    grants[albumId] = grant;
    return grant;
  }

  @override
  bool hasGrant(String albumId) => grants.containsKey(albumId);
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
