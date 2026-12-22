/// 相册接口（§7.4）。
library;

import '../library/api.dart' show ApiTransport;
import 'models.dart';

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

  /// 相册内时间线。
  Future<AlbumItemsPage> items(
    String albumId, {
    String? cursor,
    int limit,
    bool groupByDay,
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
}

/// HTTP 实现。
class HttpAlbumsApi implements AlbumsApi {
  HttpAlbumsApi(this.transport);

  final ApiTransport transport;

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
  }) async {
    final data = await transport.get(
      'albums/$albumId/items',
      query: <String, String>{
        'limit': '$limit',
        if (groupByDay) 'groupBy': 'day',
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      },
    );
    return AlbumItemsPage.fromJson(_asMap(data));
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
  Future<Album> trash(String albumId) async =>
      Album.fromJson(
        _asMap(await transport.post('albums/$albumId/trash', body: const <String, Object?>{})),
      );

  @override
  Future<Album> restore(String albumId) async =>
      Album.fromJson(
        _asMap(await transport.post('albums/$albumId/restore', body: const <String, Object?>{})),
      );

  @override
  Future<void> purge(String albumId) async {
    await transport.post('albums/$albumId/purge', body: const <String, Object?>{});
  }
}

Map<String, Object?> _asMap(Object? data) {
  if (data is Map<String, Object?>) return data;
  if (data is Map) return data.cast<String, Object?>();
  throw const FormatException('接口返回的不是对象');
}
