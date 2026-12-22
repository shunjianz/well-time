/// 相册接口（§7.4）。
library;

import '../library/api.dart' show ApiTransport;
import 'models.dart';
import 'password.dart';

/// 相册的读写能力。
///
/// 与云图库分开定义：相册是另一套权限模型（角色 + AK 信封），
/// 只读页面（分享预览）不应该顺手拿到"删册"的能力。
abstract class AlbumsApi {
  /// 建册（名字与 AK 信封都是密文）。
  Future<Album> create({
    required String albumId,
    required String nameCt,
    required String akWrapped,
    String nameAlg,
    String akAlg,
  });

  /// 列表：`scope=created|joined`。
  Future<List<Album>> list(String scope);

  /// 详情（含本人 AK 信封）。
  Future<Album> detail(String albumId);

  /// 相册内时间线（`scope=all|loose|story`；`story` 时必须带 storyId）。
  Future<AlbumItemsPage> items(
    String albumId, {
    String? cursor,
    int limit,
    bool groupByDay,
    String scope,
    String? storyId,
  });

  /// 加入相册（每条要带 wrappedFk）。
  Future<int> addItems(String albumId, List<AlbumItemRequest> items);

  /// 移出相册（只删引用）。
  Future<int> removeItems(String albumId, List<String> assetIds);

  /// 删册进回收站（30 天）。
  Future<Album> trash(String albumId);

  /// 从回收站恢复。
  Future<Album> restore(String albumId);

  /// 彻底删除相册。
  Future<void> purge(String albumId);

  // ---- 成员与 AK 信封（§8.4.2、§8.4.3）----

  /// 邀请成员（仅 owner；按手机号定位账号）。
  Future<AlbumMember> invite(
    String albumId, {
    required String phone,
    required String role,
  });

  /// 成员列表（含待接受的邀请与各自的 ukPub）。
  Future<List<AlbumMember>> members(String albumId);

  /// 接受邀请（被邀请者自己调用）。
  Future<Album> acceptInvite(String albumId);

  /// 改权限（仅 owner；view ↔ upload，不换密钥）。
  Future<AlbumMember> updateRole(String albumId, String userId, String role);

  /// 轮换 / 补信封：**成员变更的唯一入口**。
  Future<AlbumRekeyResult> rekey(
    String albumId, {
    required int expectedEpoch,
    required String reason,
    List<String> remove = const <String>[],
    String? nameCt,
    String? nameAlg,
    required List<AlbumKeyEnvelope> envelopes,
  });

  /// 我在该相册的全部 AK 信封。
  Future<List<AlbumKeyEnvelope>> keys(String albumId);

  /// 待补信封的待办。
  Future<List<AlbumKeyRequest>> keyRequests(String albumId);

  // ---- 故事与时间线（§8.0.2）----

  /// 故事时间线（20 个/页，story_date DESC）。
  Future<AlbumStoriesPage> stories(String albumId, {String? cursor, int limit});

  /// 新建故事：只传日期（空即今天）+ 可选标题。
  Future<AlbumStory> createStory(
    String albumId, {
    required String storyId,
    String storyDate,
    String titleCt,
  });

  /// 故事详情（60 张/页，独立游标）。
  Future<AlbumStoryView> storyDetail(
    String albumId,
    String storyId, {
    String? cursor,
    int limit,
  });

  /// 改故事：`titleCt` 传 null 表示不改，传空串表示清空标题。
  Future<AlbumStory> updateStory(
    String albumId,
    String storyId, {
    String storyDate,
    String? titleCt,
  });

  /// 删故事（只解散分组，条目回散片），返回回散片的条目数。
  Future<int> deleteStory(String albumId, String storyId);

  /// 条目归入 / 移出故事（storyId 为空即回散片）。
  Future<int> assignStory(
    String albumId, {
    String? storyId,
    required List<String> assetIds,
  });

  // ---- 访问口令与一次性令牌（§8.16.2 P1-15）----

  /// 口令元信息（KDF 参数 + 密文信封；服务端没有口令本身）。
  Future<AlbumPasswordInfo> passwordInfo(String albumId);

  /// 设置 / 修改口令（仅所有者；改口令即作废旧令牌）。
  Future<AlbumPasswordInfo> setPassword(
    String albumId,
    AlbumPasswordPayload payload,
  );

  /// 关闭口令（仅所有者）。
  Future<void> disablePassword(String albumId);

  /// 用 verifier 换一次性令牌；成功后内部记住它，读接口自动带上。
  Future<AlbumGrant> unlockPassword(String albumId, String verifier);

  /// 本地是否还有该相册的有效令牌（界面据此决定要不要弹口令框）。
  bool hasGrant(String albumId);
}

/// HTTP 实现。
class HttpAlbumsApi implements AlbumsApi {
  HttpAlbumsApi(this.transport);

  final ApiTransport transport;

  /// 口令令牌：只在内存里，进程退出即失效（符合"一次性、30 分钟"的口径）。
  final Map<String, AlbumGrant> _grants = <String, AlbumGrant>{};

  @override
  bool hasGrant(String albumId) {
    final grant = _grants[albumId];
    if (grant == null || grant.grantToken.isEmpty) return false;
    if (!grant.isValid) {
      _grants.remove(albumId);
      return false;
    }
    return true;
  }

  /// 读接口的请求头：有令牌就带上 `X-Album-Grant`。
  Map<String, String>? _grantHeaders(String albumId) {
    if (!hasGrant(albumId)) return null;
    return <String, String>{'X-Album-Grant': _grants[albumId]!.grantToken};
  }

  /// 给签名 URL 用的令牌：相册视图里取别人的素材时，下载器要用它。
  String? grantToken(String albumId) =>
      hasGrant(albumId) ? _grants[albumId]!.grantToken : null;

  @override
  Future<Album> create({
    required String albumId,
    required String nameCt,
    required String akWrapped,
    String nameAlg = 'xchacha20p1305-1',
    String akAlg = 'xchacha20p1305-lk-1',
  }) async {
    final data = await transport.post(
      'albums',
      body: <String, Object?>{
        'albumId': albumId,
        'nameCt': nameCt,
        'nameAlg': nameAlg,
        'akWrapped': akWrapped,
        'akAlg': akAlg,
      },
    );
    return Album.fromJson(_asMap(data));
  }

  @override
  Future<List<Album>> list(String scope) async {
    final data = await transport.get(
      'albums',
      query: <String, String>{'scope': scope},
    );
    final items = _asMap(data)['items'];
    if (items is! List) return const <Album>[];
    return items
        .whereType<Map<String, Object?>>()
        .map(Album.fromJson)
        .toList(growable: false);
  }

  @override
  Future<Album> detail(String albumId) async =>
      Album.fromJson(_asMap(await transport.get('albums/$albumId')));

  @override
  Future<AlbumItemsPage> items(
    String albumId, {
    String? cursor,
    int limit = 60,
    bool groupByDay = true,
    String scope = 'all',
    String? storyId,
  }) async {
    final data = await transport.get(
      'albums/$albumId/items',
      query: <String, String>{
        'limit': '$limit',
        if (groupByDay) 'groupBy': 'day',
        if (scope != 'all') 'scope': scope,
        if (storyId != null && storyId.isNotEmpty) 'storyId': storyId,
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      },
      headers: _grantHeaders(albumId),
    );
    return AlbumItemsPage.fromJson(_asMap(data));
  }

  @override
  Future<AlbumStoriesPage> stories(
    String albumId, {
    String? cursor,
    int limit = 20,
  }) async {
    final data = await transport.get(
      'albums/$albumId/stories',
      query: <String, String>{
        'limit': '$limit',
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      },
      headers: _grantHeaders(albumId),
    );
    return AlbumStoriesPage.fromJson(_asMap(data));
  }

  @override
  Future<AlbumStory> createStory(
    String albumId, {
    required String storyId,
    String storyDate = '',
    String titleCt = '',
  }) async {
    final data = await transport.post(
      'albums/$albumId/stories',
      body: <String, Object?>{
        'storyId': storyId,
        'storyDate': storyDate,
        'titleCt': titleCt,
      },
    );
    return AlbumStory.fromJson(_asMap(data));
  }

  @override
  Future<AlbumStoryView> storyDetail(
    String albumId,
    String storyId, {
    String? cursor,
    int limit = 60,
  }) async {
    final data = await transport.get(
      'albums/$albumId/stories/$storyId',
      query: <String, String>{
        'limit': '$limit',
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      },
      headers: _grantHeaders(albumId),
    );
    return AlbumStoryView.fromJson(_asMap(data));
  }

  @override
  Future<AlbumStory> updateStory(
    String albumId,
    String storyId, {
    String storyDate = '',
    String? titleCt,
  }) async {
    final data = await transport.patch(
      'albums/$albumId/stories/$storyId',
      body: <String, Object?>{
        if (storyDate.isNotEmpty) 'storyDate': storyDate,
        if (titleCt != null) 'titleCt': titleCt,
      },
    );
    return AlbumStory.fromJson(_asMap(data));
  }

  @override
  Future<int> deleteStory(String albumId, String storyId) async {
    final data = await transport.delete('albums/$albumId/stories/$storyId');
    final detached = _asMap(data)['detached'];
    return detached is int ? detached : 0;
  }

  @override
  Future<int> assignStory(
    String albumId, {
    String? storyId,
    required List<String> assetIds,
  }) async {
    if (assetIds.isEmpty) throw ArgumentError('assetIds 不能为空');
    final data = await transport.post(
      'albums/$albumId/items:story',
      body: <String, Object?>{'storyId': storyId ?? '', 'assetIds': assetIds},
    );
    final moved = _asMap(data)['moved'];
    return moved is int ? moved : 0;
  }

  @override
  Future<AlbumPasswordInfo> passwordInfo(String albumId) async {
    final data = await transport.get('albums/$albumId/password');
    return AlbumPasswordInfo.fromJson(_asMap(data));
  }

  @override
  Future<AlbumPasswordInfo> setPassword(
    String albumId,
    AlbumPasswordPayload payload,
  ) async {
    final data = await transport.put(
      'albums/$albumId/password',
      body: payload.toJson(),
    );
    return AlbumPasswordInfo.fromJson(_asMap(data));
  }

  @override
  Future<void> disablePassword(String albumId) async {
    await transport.delete('albums/$albumId/password');
    _grants.remove(albumId);
  }

  @override
  Future<AlbumGrant> unlockPassword(String albumId, String verifier) async {
    final data = await transport.post(
      'albums/$albumId/password:unlock',
      body: <String, Object?>{'verifier': verifier},
    );
    final grant = AlbumGrant.fromJson(_asMap(data));
    _grants[albumId] = grant;
    return grant;
  }

  @override
  Future<int> addItems(String albumId, List<AlbumItemRequest> items) async {
    if (items.isEmpty) throw ArgumentError('items 不能为空');
    final data = await transport.post(
      'albums/$albumId/items:batch',
      body: <String, Object?>{
        'items': items.map((e) => e.toJson()).toList(growable: false),
      },
    );
    final added = _asMap(data)['added'];
    return added is int ? added : 0;
  }

  @override
  Future<int> removeItems(String albumId, List<String> assetIds) async {
    if (assetIds.isEmpty) throw ArgumentError('assetIds 不能为空');
    final data = await transport.post(
      'albums/$albumId/items:remove',
      body: <String, Object?>{'assetIds': assetIds},
    );
    final removed = _asMap(data)['removed'];
    return removed is int ? removed : 0;
  }

  @override
  Future<Album> trash(String albumId) async => Album.fromJson(
    _asMap(
      await transport.post(
        'albums/$albumId/trash',
        body: const <String, Object?>{},
      ),
    ),
  );

  @override
  Future<Album> restore(String albumId) async => Album.fromJson(
    _asMap(
      await transport.post(
        'albums/$albumId/restore',
        body: const <String, Object?>{},
      ),
    ),
  );

  @override
  Future<void> purge(String albumId) async {
    await transport.post(
      'albums/$albumId/purge',
      body: const <String, Object?>{},
    );
  }

  @override
  Future<AlbumMember> invite(
    String albumId, {
    required String phone,
    required String role,
  }) async {
    final data = await transport.post(
      'albums/$albumId/members',
      body: <String, Object?>{'phone': phone, 'role': role},
    );
    return AlbumMember.fromJson(_asMap(data));
  }

  @override
  Future<List<AlbumMember>> members(String albumId) async {
    final data = await transport.get('albums/$albumId/members');
    final items = _asMap(data)['items'];
    if (items is! List) return const <AlbumMember>[];
    return items
        .whereType<Map<String, Object?>>()
        .map(AlbumMember.fromJson)
        .toList(growable: false);
  }

  @override
  Future<Album> acceptInvite(String albumId) async => Album.fromJson(
    _asMap(
      await transport.post(
        'albums/$albumId/members:accept',
        body: const <String, Object?>{},
      ),
    ),
  );

  @override
  Future<AlbumMember> updateRole(
    String albumId,
    String userId,
    String role,
  ) async {
    final data = await transport.patch(
      'albums/$albumId/members/$userId',
      body: <String, Object?>{'role': role},
    );
    return AlbumMember.fromJson(_asMap(data));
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
    final data = await transport.post(
      'albums/$albumId/rekey',
      body: <String, Object?>{
        'expectedEpoch': expectedEpoch,
        'reason': reason,
        if (remove.isNotEmpty) 'remove': remove,
        if (nameCt != null && nameCt.isNotEmpty) 'nameCt': nameCt,
        if (nameAlg != null && nameAlg.isNotEmpty) 'nameAlg': nameAlg,
        'envelopes': envelopes.map((e) => e.toJson()).toList(growable: false),
      },
    );
    return AlbumRekeyResult.fromJson(_asMap(data));
  }

  @override
  Future<List<AlbumKeyEnvelope>> keys(String albumId) async {
    final data = await transport.get('albums/$albumId/keys');
    final items = _asMap(data)['items'];
    if (items is! List) return const <AlbumKeyEnvelope>[];
    return items
        .whereType<Map<String, Object?>>()
        .map(AlbumKeyEnvelope.fromJson)
        .toList(growable: false);
  }

  @override
  Future<List<AlbumKeyRequest>> keyRequests(String albumId) async {
    final data = await transport.get('albums/$albumId/key-requests');
    final items = _asMap(data)['items'];
    if (items is! List) return const <AlbumKeyRequest>[];
    return items
        .whereType<Map<String, Object?>>()
        .map(AlbumKeyRequest.fromJson)
        .toList(growable: false);
  }
}

Map<String, Object?> _asMap(Object? data) {
  if (data is Map<String, Object?>) return data;
  if (data is Map) return data.cast<String, Object?>();
  throw const FormatException('接口返回的不是对象');
}
