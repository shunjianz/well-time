/// 相册控制器（§8.0.3）：两栏列表、建册、删册/恢复，以及相册内时间线。
///
/// 纯 Dart：界面订阅 [AlbumsController.addListener]，单测直接喂假接口与假加密。
/// 口径：
///  - 「我创建的 / 我加入的」是两个独立列表，各自失败互不影响；
///  - 相册名是密文，只有解锁后才能解；解不开时列表仍显示（数量与日期是明文）；
///  - 删册只是"进回收站"，照片仍在云图库；彻底删除只接受已在回收站的。
library;

import '../library/api.dart' show ApiException;
import '../library/models.dart' show LibraryAsset;
import '../unlock/unlock_session.dart' show LockedException;
import 'album_crypto.dart';
import 'api.dart';
import 'models.dart';

/// 相册列表控制器。
class AlbumsController {
  AlbumsController({required this.api, required this.crypto, required this.albumIdFactory});

  final AlbumsApi api;

  /// 相册钥匙操作（用于建册加密名字、列表解密名字）。
  final AlbumCrypto crypto;

  /// 客户端生成 albumId（§7.1：ID 由客户端生成，不依赖服务端自增）。
  final String Function() albumIdFactory;

  List<Album> _created = const <Album>[];
  List<Album> _joined = const <Album>[];
  bool _loading = false;
  bool _busy = false;
  String? _error;
  final Map<String, String> _nameCache = <String, String>{};

  final List<void Function()> _listeners = <void Function()>[];

  /// 订阅变化。
  void addListener(void Function() listener) => _listeners.add(listener);

  /// 退订。
  void removeListener(void Function() listener) => _listeners.remove(listener);

  /// 我创建的。
  List<Album> get created => _created;

  /// 我加入的（成员邀请轮次后才会非空）。
  List<Album> get joined => _joined;

  bool get isLoading => _loading;
  bool get isBusy => _busy;
  String? get error => _error;

  /// 是否两个列表都真的为空（用于空态）。
  bool get isEmpty => _created.isEmpty && _joined.isEmpty && !_loading;

  /// 拉两栏。
  Future<void> load() async {
    if (_loading) return;
    _loading = true;
    _error = null;
    _notify();
    try {
      final results = await Future.wait<List<Album>>(<Future<List<Album>>>[
        api.list('created'),
        api.list('joined'),
      ]);
      _created = results[0];
      _joined = results[1];
    } on ApiException catch (e) {
      _error = describe(e);
    } finally {
      _loading = false;
      _notify();
    }
  }

  /// 建册：生成 AK、加密名字、写库。返回新相册。
  Future<Album?> create(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      _error = '相册名不能为空';
      _notify();
      return null;
    }
    if (trimmed.length > 40) {
      _error = '相册名最多 40 个字';
      _notify();
      return null;
    }
    final albumId = albumIdFactory();
    final AlbumKeyMaterial material;
    try {
      material = crypto.createAlbumKeys(albumId: albumId, name: trimmed);
    } on LockedException {
      _error = '解锁后才能创建相册';
      _notify();
      return null;
    }
    _busy = true;
    _error = null;
    _notify();
    try {
      final album = await api.create(
        albumId: albumId,
        nameCt: material.nameCt,
        akWrapped: material.akWrapped,
        akAlg: AlbumKeyMaterial.akAlg,
        nameAlg: AlbumKeyMaterial.nameAlg,
      );
      _nameCache[album.albumId] = trimmed;
      _created = <Album>[album, ..._created];
      return album;
    } on ApiException catch (e) {
      _error = describe(e);
      return null;
    } finally {
      _busy = false;
      _notify();
    }
  }

  /// 把选中的素材加入相册（宫格多选「加入相册」）。
  ///
  /// 照片必须已加密且有 FK，所以这里要求解锁；未解锁直接给文案，不发请求。
  Future<int> addAssets(Album album, List<LibraryAsset> assets) async {
    if (assets.isEmpty) return 0;
    final wrapped = album.akWrapped;
    if (wrapped == null || wrapped.isEmpty) {
      _error = '这个相册缺少钥匙，请重新解锁后再试';
      _notify();
      return 0;
    }
    if (_busy) return 0;
    _busy = true;
    _error = null;
    _notify();
    try {
      final items = <AlbumItemRequest>[];
      for (final asset in assets) {
        items.add(
          crypto.wrapAssetFk(
            albumId: album.albumId,
            epoch: album.keyEpoch,
            akWrappedBase64: wrapped,
            assetId: asset.assetId,
            dedupeTagHex: asset.dedupeTag,
          ),
        );
      }
      final added = await api.addItems(album.albumId, items);
      _upsert(album.copyWith(itemCount: album.itemCount + added));
      return added;
    } on LockedException {
      _error = '解锁后才能把照片加入相册';
      return 0;
    } on ApiException catch (e) {
      _error = describe(e);
      return 0;
    } finally {
      _busy = false;
      _notify();
    }
  }

  /// 相册名（解锁不解密不出来时返回空串，界面显示「已加密的相册」）。
  String nameOf(Album album) {
    final cached = _nameCache[album.albumId];
    if (cached != null) return cached;
    final wrapped = album.akWrapped;
    if (wrapped == null || wrapped.isEmpty) return '';
    try {
      final ak = crypto.openAlbumKey(
        albumId: album.albumId,
        epoch: album.keyEpoch,
        akWrappedBase64: wrapped,
      );
      final name = crypto.decryptName(
        albumId: album.albumId,
        epoch: album.keyEpoch,
        nameCtBase64: album.nameCt,
        ak: ak,
      );
      if (name.isNotEmpty) _nameCache[album.albumId] = name;
      return name;
    } catch (_) {
      return '';
    }
  }

  /// 删册（进回收站）。成功后从两栏移除（回收站里的册子不出现在列表）。
  Future<bool> trash(String albumId) async {
    return _applyChange(albumId, () => api.trash(albumId), remove: true);
  }

  /// 恢复相册。
  Future<bool> restore(String albumId) async {
    return _applyChange(albumId, () => api.restore(albumId), remove: false);
  }

  /// 彻底删除相册（服务端只接受已在回收站的册子）。
  Future<bool> purge(String albumId) async {
    if (_busy) return false;
    _busy = true;
    _error = null;
    _notify();
    try {
      await api.purge(albumId);
      _removeLocally(albumId);
      return true;
    } on ApiException catch (e) {
      _error = describe(e);
      return false;
    } finally {
      _busy = false;
      _notify();
    }
  }

  Future<bool> _applyChange(
    String albumId,
    Future<Album> Function() action, {
    required bool remove,
  }) async {
    final updated = await _run(action);
    if (updated == null) return false;
    if (remove) {
      _removeLocally(albumId);
    } else {
      _upsert(updated);
    }
    return true;
  }

  Future<Album?> _run(Future<Album> Function() action) async {
    if (_busy) return null;
    _busy = true;
    _error = null;
    _notify();
    try {
      return await action();
    } on ApiException catch (e) {
      _error = describe(e);
      return null;
    } finally {
      _busy = false;
      _notify();
    }
  }

  void _upsert(Album album) {
    _created = _replace(_created, album);
    _joined = _replace(_joined, album);
  }

  List<Album> _replace(List<Album> list, Album album) {
    final out = <Album>[];
    var found = false;
    for (final item in list) {
      if (item.albumId == album.albumId) {
        out.add(album);
        found = true;
      } else {
        out.add(item);
      }
    }
    if (!found && album.role == 'owner') out.insert(0, album);
    return List<Album>.unmodifiable(out);
  }

  void _removeLocally(String albumId) {
    _created = List<Album>.unmodifiable(
      _created.where((a) => a.albumId != albumId),
    );
    _joined = List<Album>.unmodifiable(
      _joined.where((a) => a.albumId != albumId),
    );
    _notify();
  }

  void _notify() {
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }
}

/// 相册内时间线的控制器（宫格与时间线同源）。
class AlbumDetailController {
  AlbumDetailController({
    required this.api,
    required this.crypto,
    required this.albumId,
    this.pageSize = 60,
  });

  final AlbumsApi api;
  final AlbumCrypto crypto;
  final String albumId;
  final int pageSize;

  Album? _album;
  AlbumItemsPage _page = const AlbumItemsPage();
  bool _loading = false;
  bool _loadingMore = false;
  String? _error;
  String _name = '';

  final List<void Function()> _listeners = <void Function()>[];

  void addListener(void Function() listener) => _listeners.add(listener);

  void removeListener(void Function() listener) => _listeners.remove(listener);

  Album? get album => _album;

  /// 已解密的相册名（解不开为空串）。
  String get name => _name;

  List<AlbumEntry> get items => _page.items;

  /// 按天分组（用于时间线标题），保持服务端顺序。
  List<AlbumDayGroup> get groups => _page.groups;

  int get totalCount => _page.totalCount;
  bool get hasMore => _page.hasMore;
  bool get isLoading => _loading;
  bool get isLoadingMore => _loadingMore;
  String? get error => _error;
  bool get isEmpty => _page.items.isEmpty && !_loading;

  /// 首屏：详情 + 第一页条目。
  Future<void> loadFirst() async {
    if (_loading) return;
    _loading = true;
    _error = null;
    _notify();
    try {
      _album = await api.detail(albumId);
      _name = _decryptName(_album!);
      _page = await api.items(albumId, limit: pageSize);
    } on ApiException catch (e) {
      _error = describe(e);
    } finally {
      _loading = false;
      _notify();
    }
  }

  /// 上拉分页。
  Future<void> loadMore() async {
    if (_loading || _loadingMore || !_page.hasMore) return;
    final cursor = _page.nextCursor;
    if (cursor == null || cursor.isEmpty) return;
    _loadingMore = true;
    _notify();
    try {
      final next = await api.items(albumId, cursor: cursor, limit: pageSize);
      final seen = _page.items.map((e) => e.assetId).toSet();
      final merged = <AlbumEntry>[..._page.items];
      for (final entry in next.items) {
        if (seen.add(entry.assetId)) merged.add(entry);
      }
      // 分桶按天去重：翻页时同一天可能出现在两页边界上。
      final days = <String>{for (final g in _page.groups) g.day};
      final groups = <AlbumDayGroup>[..._page.groups];
      for (final g in next.groups) {
        if (days.add(g.day)) groups.add(g);
      }
      _page = AlbumItemsPage(
        items: List<AlbumEntry>.unmodifiable(merged),
        groups: List<AlbumDayGroup>.unmodifiable(groups),
        totalCount: next.totalCount > 0 ? next.totalCount : _page.totalCount,
        nextCursor: next.nextCursor,
        hasMore: next.hasMore,
      );
    } on ApiException catch (e) {
      _error = describe(e);
    } finally {
      _loadingMore = false;
      _notify();
    }
  }

  /// 移出相册（只删引用；照片仍在云图库）。
  Future<int> removeItems(List<String> assetIds) async {
    try {
      final removed = await api.removeItems(albumId, assetIds);
      if (removed > 0) {
        final gone = assetIds.toSet();
        _page = AlbumItemsPage(
          items: List<AlbumEntry>.unmodifiable(
            _page.items.where((e) => !gone.contains(e.assetId)),
          ),
          groups: _page.groups,
          totalCount: _page.totalCount > removed
              ? _page.totalCount - removed
              : 0,
          nextCursor: _page.nextCursor,
          hasMore: _page.hasMore,
        );
        _notify();
      }
      return removed;
    } on ApiException catch (e) {
      _error = describe(e);
      _notify();
      return 0;
    }
  }

  /// 彻底删除本册（需已在回收站）。
  Future<bool> purge() async {
    try {
      await api.purge(albumId);
      return true;
    } on ApiException catch (e) {
      _error = describe(e);
      _notify();
      return false;
    }
  }

  String _decryptName(Album album) {
    final wrapped = album.akWrapped;
    if (wrapped == null || wrapped.isEmpty) return '';
    try {
      final ak = crypto.openAlbumKey(
        albumId: album.albumId,
        epoch: album.keyEpoch,
        akWrappedBase64: wrapped,
      );
      return crypto.decryptName(
        albumId: album.albumId,
        epoch: album.keyEpoch,
        nameCtBase64: album.nameCt,
        ak: ak,
      );
    } catch (_) {
      return '';
    }
  }

  void _notify() {
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }
}

/// 契约错误码 → 用户文案（与云图库同一口径）。
String describe(ApiException e) {
  switch (e.code) {
    case 'AUTH_INVALID':
    case 'DEVICE_REVOKED':
      return '登录状态已失效，请重新登录';
    case 'ALBUM_FORBIDDEN':
      return '这个相册不在了，或者你没有权限';
    case 'ALBUM_ROLE_INSUFFICIENT':
      return '只有创建者可以做这个操作';
    case 'ALBUM_ITEM_LIMIT':
      return '这个相册装满了，先清理一些再加';
    case 'ASSET_NOT_IN_LIBRARY':
      return '这些照片已经不在你的云图库里';
    case 'RATE_LIMITED':
      return '请求太频繁了，稍等一下再试';
    case 'INTERNAL':
      return '服务暂时不可用，请稍后再试';
    default:
      return '操作失败，请稍后重试';
  }
}
