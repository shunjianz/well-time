/// 相册控制器（§8.0.3）：两栏列表、建册、删册/恢复，以及相册内时间线。
///
/// 纯 Dart：界面订阅 [AlbumsController.addListener]，单测直接喂假接口与假加密。
/// 口径：
///  - 「我创建的 / 我加入的」是两个独立列表，各自失败互不影响；
///  - 相册名是密文，只有解锁后才能解；解不开时列表仍显示（数量与日期是明文）；
///  - 删册只是"进回收站"，照片仍在云图库；彻底删除只接受已在回收站的。
library;

import 'dart:convert' show base64Decode;
import 'dart:typed_data' show Uint8List;

import '../download/downloader.dart' show DecryptException;
import '../library/api.dart' show ApiException;
import '../library/models.dart' show LibraryAsset;
import '../unlock/unlock_session.dart' show LockedException;
import 'album_crypto.dart';
import 'api.dart';
import 'models.dart';
import 'password.dart';

/// 相册列表控制器。
class AlbumsController {
  AlbumsController({
    required this.api,
    required this.crypto,
    required this.albumIdFactory,
  });

  final AlbumsApi api;

  /// 相册钥匙操作（用于建册加密名字、列表解密名字）。
  final AlbumCrypto crypto;

  /// 客户端生成 albumId（§7.1：ID 由客户端生成，不依赖服务端自增）。
  final String Function() albumIdFactory;

  List<Album> _created = const <Album>[];
  List<Album> _joined = const <Album>[];
  List<Album> _invited = const <Album>[];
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

  /// 待接受的邀请（对方接受前看不到相册内容）。
  List<Album> get invited => _invited;

  bool get isLoading => _loading;
  bool get isBusy => _busy;
  String? get error => _error;

  /// 是否两个列表都真的为空（用于空态）。
  bool get isEmpty =>
      _created.isEmpty && _joined.isEmpty && _invited.isEmpty && !_loading;

  /// 拉三栏（我创建的 / 我加入的 / 待接受的邀请）。
  Future<void> load() async {
    if (_loading) return;
    _loading = true;
    _error = null;
    _notify();
    try {
      final results = await Future.wait<List<Album>>(<Future<List<Album>>>[
        api.list('created'),
        api.list('joined'),
        api.list('invited'),
      ]);
      _created = results[0];
      _joined = results[1];
      _invited = results[2];
    } on ApiException catch (e) {
      _error = describe(e);
    } finally {
      _loading = false;
      _notify();
    }
  }

  /// 接受邀请：之后出现在"我加入的"里（信封可能还要等别人代补）。
  Future<Album?> acceptInvite(String albumId) async {
    if (_busy) return null;
    _busy = true;
    _error = null;
    _notify();
    try {
      final album = await api.acceptInvite(albumId);
      _invited = List<Album>.unmodifiable(
        _invited.where((a) => a.albumId != albumId),
      );
      _joined = List<Album>.unmodifiable(<Album>[album, ..._joined]);
      return album;
    } on ApiException catch (e) {
      _error = describe(e);
      return null;
    } finally {
      _busy = false;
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
    _invited = List<Album>.unmodifiable(
      _invited.where((a) => a.albumId != albumId),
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
    this.storyIdFactory,
    this.passwordCrypto,
  });

  final AlbumsApi api;
  final AlbumCrypto crypto;
  final String albumId;
  final int pageSize;

  /// 口令的密码学部分（Argon2id + HMAC + 封装 AK）。
  ///
  /// 只读宿主（分享预览等）可以不注入：那时口令相册直接显示"需要口令"，不给输入框。
  final AlbumPasswordCrypto? passwordCrypto;

  /// 客户端生成 storyId（§7.1）；没注入时（只读页面）建故事按钮直接置灰。
  final String Function()? storyIdFactory;

  Album? _album;
  AlbumItemsPage _page = const AlbumItemsPage();
  bool _loading = false;
  bool _loadingMore = false;
  String? _error;
  String _name = '';

  /// 口令元信息（服务端只有 KDF 参数与密文信封）。
  AlbumPasswordInfo? _password;
  bool _passwordRequired = false;
  String? _passwordError;
  int _passwordCooling = 0;

  /// 我的信封：epoch → wrappedAk（每代一条，老条目用旧 epoch 的那条）。
  final Map<int, String> _envelopes = <int, String>{};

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

  /// 口令元信息（还没拉过时为 null）。
  AlbumPasswordInfo? get password => _password;

  /// 这个相册设了口令、且手上的令牌缺失或已过期：界面要弹口令框。
  bool get passwordRequired => _passwordRequired;

  /// 口令相关的提示（错口令、冷却、KDF 失败等）。
  String? get passwordError => _passwordError;

  /// 限流剩余秒数（服务端按次数递增，界面只做倒计时提示）。
  int get passwordCoolingSeconds => _passwordCooling;

  /// 首屏：详情 + 我的信封 + 第一页条目。
  Future<void> loadFirst() async {
    if (_loading) return;
    _loading = true;
    _error = null;
    _notify();
    try {
      _album = await api.detail(albumId);
      _name = _decryptName(_album!);
      await _loadEnvelopes();
      _page = await api.items(albumId, limit: pageSize);
    } on ApiException catch (e) {
      if (_isPasswordGate(e)) {
        await _enterPasswordGate();
      } else {
        _error = describe(e);
      }
    } finally {
      _loading = false;
      _notify();
    }
  }

  /// 取本人在本册的全部信封（按 epoch 索引），用于解开每条引用里的 `wrappedFk`。
  Future<void> _loadEnvelopes() async {
    try {
      final keys = await api.keys(albumId);
      _envelopes
        ..clear()
        ..addEntries(keys.map((k) => MapEntry(k.epoch, k.wrappedAk)));
    } on ApiException {
      // 还没拿到信封（例如刚接受邀请）时降级成占位块，不影响时间线本身。
      _envelopes.clear();
    }
  }

  /// 取某条引用的素材 `FK`：用**该条目自己的 epoch** 的信封解 `wrappedFk`。
  ///
  /// 老条目在轮换后不会重封，而是继续用旧 epoch 的 AK——所以这里按条目取信封，
  /// 不能图省事用相册当前的 epoch。
  Uint8List? fkOf(AlbumEntry entry) {
    final wrappedAk = _envelopes[entry.keyEpoch];
    if (wrappedAk == null || wrappedAk.isEmpty || entry.wrappedFk.isEmpty) {
      return null;
    }
    try {
      final ak = crypto.akOf(
        albumId: albumId,
        epoch: entry.keyEpoch,
        akWrappedBase64: wrappedAk,
      );
      return crypto.unwrapFk(
        albumId: albumId,
        assetId: entry.assetId,
        epoch: entry.keyEpoch,
        wrappedFkBase64: entry.wrappedFk,
        ak: ak,
      );
    } catch (_) {
      return null;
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
      // 翻页时令牌过期（30 分钟到点）：回到口令门，重新输一次就继续。
      if (_isPasswordGate(e)) {
        await _enterPasswordGate();
      } else {
        _error = describe(e);
      }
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

  // ---- 访问口令（§8.16.2 P1-5 / P1-15）----

  /// 口令闸门：服务端用 `ALBUM_PASSWORD_REQUIRED` 表示"缺令牌或令牌过期"。
  bool _isPasswordGate(ApiException e) => e.code == 'ALBUM_PASSWORD_REQUIRED';

  /// 进入口令门：把普通错误清掉，拉一次元信息（KDF 参数 + 密文信封）。
  Future<void> _enterPasswordGate() async {
    _passwordRequired = true;
    _error = null;
    _storiesError = null;
    if (_password == null) {
      await _loadPasswordInfo();
    }
  }

  /// 拉口令元信息；界面在打开口令框前也会主动调一次（校正"已被别人改过"）。
  Future<void> loadPasswordInfo() async {
    await _loadPasswordInfo();
    _notify();
  }

  Future<void> _loadPasswordInfo() async {
    try {
      _password = await api.passwordInfo(albumId);
      if (!_password!.enabled) _passwordRequired = false;
    } on ApiException catch (e) {
      _passwordError = describe(e);
    }
  }

  /// 用口令换一次性令牌（TTL 30 分钟，绑 userId + albumId）。
  ///
  /// 口令本身不出设备：这里只把 `verifier` 发给服务端；`AK` 仍在本地解出来直接用。
  Future<bool> unlockWithPassword(String password) async {
    final pwCrypto = passwordCrypto;
    if (pwCrypto == null) {
      _passwordError = '这个页面不能输入口令';
      _notify();
      return false;
    }
    if (_password == null) {
      await _loadPasswordInfo();
    }
    final info = _password;
    if (info == null || !info.enabled) {
      _passwordError = '这个相册还没有设置口令';
      _notify();
      return false;
    }
    final derived = pwCrypto.deriveForUnlock(
      albumId: albumId,
      password: password,
      info: info,
    );
    try {
      await api.unlockPassword(albumId, derived.verifier);
    } on ApiException catch (e) {
      _passwordCooling = _retryAfter(e);
      _passwordError = describe(e);
      _notify();
      return false;
    }
    _passwordRequired = false;
    _passwordError = null;
    _passwordCooling = 0;
    _notify();
    // 拿到令牌后按正常路径重拉：条目与故事都会自动带上 `X-Album-Grant`。
    await loadFirst();
    await loadTimeline();
    return true;
  }

  /// 设置 / 修改口令（仅所有者）。
  ///
  /// 改口令不动 `AK`，只重封一条口令信封；`access_mode` 切到 `members_and_password`，
  /// 所有旧令牌作废——所以设完立刻用同一口令给自己换一张新令牌。
  Future<bool> setPassword(String password) async {
    final pwCrypto = passwordCrypto;
    final album = _album;
    if (pwCrypto == null || album == null) {
      _passwordError = '先刷新一下相册再设置口令';
      _notify();
      return false;
    }
    final problem = validateAlbumPassword(password);
    if (problem != null) {
      _passwordError = problem;
      _notify();
      return false;
    }
    final wrapped = album.akWrapped;
    if (wrapped == null || wrapped.isEmpty) {
      _passwordError = '解锁后才能设置相册口令';
      _notify();
      return false;
    }
    Uint8List ak;
    try {
      ak = crypto.openAlbumKey(
        albumId: albumId,
        epoch: album.keyEpoch,
        akWrappedBase64: wrapped,
      );
    } on LockedException {
      _passwordError = '解锁后才能设置相册口令';
      _notify();
      return false;
    } on DecryptException catch (e) {
      _passwordError = e.message;
      _notify();
      return false;
    }
    final payload = pwCrypto.buildPayload(
      albumId: albumId,
      epoch: album.keyEpoch,
      password: password,
      ak: ak,
      kdf: const AlbumPasswordKdf(),
    );
    try {
      _password = await api.setPassword(albumId, payload);
    } on ApiException catch (e) {
      _passwordError = describe(e);
      _notify();
      return false;
    }
    try {
      await api.unlockPassword(albumId, payload.verifier);
      _passwordRequired = false;
      _passwordError = null;
    } on ApiException catch (e) {
      // 设置成功但自动解锁失败（极少见）：留着密码门，让用户再输一次即可。
      _passwordError = describe(e);
    }
    _notify();
    await loadFirst();
    await loadTimeline();
    return true;
  }

  /// 关闭口令（仅所有者）：之后成员直接可看，已经发出去的令牌一并作废。
  Future<bool> disablePassword() async {
    try {
      await api.disablePassword(albumId);
    } on ApiException catch (e) {
      _passwordError = describe(e);
      _notify();
      return false;
    }
    _password = AlbumPasswordInfo(
      enabled: false,
      keyEpoch: _album?.keyEpoch ?? 1,
    );
    _passwordRequired = false;
    _passwordError = null;
    _passwordCooling = 0;
    _notify();
    await loadFirst();
    await loadTimeline();
    return true;
  }

  /// 服务端把冷却秒数放在 `details.retryAfterSeconds` 里。
  int _retryAfter(ApiException e) {
    final raw = e.details['retryAfterSeconds'];
    if (raw is num) return raw.toInt();
    return 0;
  }

  // ---- 故事与时间线（§8.0.2）----

  List<AlbumStory> _stories = const <AlbumStory>[];
  String? _storiesCursor;
  bool _storiesHasMore = false;
  bool _storiesLoading = false;
  bool _storiesLoadingMore = false;
  String? _storiesError;

  AlbumItemsPage _loose = const AlbumItemsPage();
  bool _looseLoadingMore = false;

  /// 故事时间线（20 个/页，story_date DESC）。
  List<AlbumStory> get stories => _stories;
  bool get storiesHasMore => _storiesHasMore;
  bool get storiesLoading => _storiesLoading;
  bool get storiesLoadingMore => _storiesLoadingMore;
  String? get storiesError => _storiesError;

  /// 散片区（与故事详情各自独立游标）。
  AlbumItemsPage get loose => _loose;
  bool get looseLoadingMore => _looseLoadingMore;

  /// 时间线首屏：故事 + 散片区。
  Future<void> loadTimeline() async {
    if (_storiesLoading) return;
    _storiesLoading = true;
    _storiesError = null;
    _notify();
    try {
      if (_album == null) {
        _album = await api.detail(albumId);
        _name = _decryptName(_album!);
        await _loadEnvelopes();
      }
      final results = await Future.wait<Object>(<Future<Object>>[
        api.stories(albumId),
        api.items(albumId, scope: 'loose', groupByDay: false),
      ]);
      final page = results[0] as AlbumStoriesPage;
      _stories = page.stories;
      _storiesCursor = page.nextCursor;
      _storiesHasMore = page.hasMore;
      _loose = results[1] as AlbumItemsPage;
    } on ApiException catch (e) {
      if (_isPasswordGate(e)) {
        await _enterPasswordGate();
      } else {
        _storiesError = describe(e);
      }
    } finally {
      _storiesLoading = false;
      _notify();
    }
  }

  /// 故事翻页。
  Future<void> loadMoreStories() async {
    if (_storiesLoading || _storiesLoadingMore || !_storiesHasMore) return;
    final cursor = _storiesCursor;
    if (cursor == null || cursor.isEmpty) return;
    _storiesLoadingMore = true;
    _notify();
    try {
      final page = await api.stories(albumId, cursor: cursor);
      final seen = _stories.map((s) => s.storyId).toSet();
      _stories = List<AlbumStory>.unmodifiable(<AlbumStory>[
        ..._stories,
        ...page.stories.where((s) => seen.add(s.storyId)),
      ]);
      _storiesCursor = page.nextCursor;
      _storiesHasMore = page.hasMore;
    } on ApiException catch (e) {
      _storiesError = describe(e);
    } finally {
      _storiesLoadingMore = false;
      _notify();
    }
  }

  /// 散片区翻页。
  Future<void> loadMoreLoose() async {
    if (_looseLoadingMore || !_loose.hasMore) return;
    final cursor = _loose.nextCursor;
    if (cursor == null || cursor.isEmpty) return;
    _looseLoadingMore = true;
    _notify();
    try {
      final next = await api.items(
        albumId,
        cursor: cursor,
        scope: 'loose',
        groupByDay: false,
      );
      final seen = _loose.items.map((e) => e.assetId).toSet();
      _loose = AlbumItemsPage(
        items: List<AlbumEntry>.unmodifiable(<AlbumEntry>[
          ..._loose.items,
          ...next.items.where((e) => seen.add(e.assetId)),
        ]),
        totalCount: next.totalCount,
        nextCursor: next.nextCursor,
        hasMore: next.hasMore,
      );
    } on ApiException catch (e) {
      if (_isPasswordGate(e)) {
        await _enterPasswordGate();
      } else {
        _error = describe(e);
      }
    } finally {
      _looseLoadingMore = false;
      _notify();
    }
  }

  /// 故事标题：用该故事自己的 epoch 的 AK 解；解不开就退回日期。
  String storyTitle(AlbumStory story) {
    if (!story.hasTitle) return story.fallbackTitle;
    final wrappedAk = _envelopes[story.keyEpoch];
    if (wrappedAk == null || wrappedAk.isEmpty) return story.fallbackTitle;
    try {
      final ak = crypto.akOf(
        albumId: albumId,
        epoch: story.keyEpoch,
        akWrappedBase64: wrappedAk,
      );
      final title = crypto.decryptStoryTitle(
        albumId: albumId,
        storyId: story.storyId,
        epoch: story.keyEpoch,
        titleCtBase64: story.titleCt,
        ak: ak,
      );
      return title.isEmpty ? story.fallbackTitle : title;
    } catch (_) {
      return story.fallbackTitle;
    }
  }

  /// 新建故事：只收日期 + 可选标题（没标题也能建）。
  Future<AlbumStory?> createStory({String? title, String? storyDate}) async {
    final album = _album;
    if (album == null) return null;
    if (album.role != 'owner' && album.role != 'upload') {
      _storiesError = '只有创建者与可上传成员能建故事';
      _notify();
      return null;
    }
    final factory = storyIdFactory;
    if (factory == null) {
      _storiesError = '这个页面不能新建故事';
      _notify();
      return null;
    }
    final wrapped = album.akWrapped;
    final storyId = factory();
    var titleCt = '';
    if (title != null && title.trim().isNotEmpty) {
      if (wrapped == null || wrapped.isEmpty) {
        _storiesError = '解锁后才能给故事起名';
        _notify();
        return null;
      }
      try {
        final ak = crypto.openAlbumKey(
          albumId: albumId,
          epoch: album.keyEpoch,
          akWrappedBase64: wrapped,
        );
        titleCt = crypto.encryptStoryTitle(
          albumId: albumId,
          storyId: storyId,
          epoch: album.keyEpoch,
          title: title.trim(),
          ak: ak,
        );
      } on LockedException {
        _storiesError = '解锁后才能给故事起名';
        _notify();
        return null;
      } on DecryptException catch (e) {
        _storiesError = e.message;
        _notify();
        return null;
      }
    }
    try {
      final story = await api.createStory(
        albumId,
        storyId: storyId,
        storyDate: storyDate ?? '',
        titleCt: titleCt,
      );
      _stories = List<AlbumStory>.unmodifiable(
        <AlbumStory>[story, ..._stories]
          ..sort((a, b) => b.storyDate.compareTo(a.storyDate)),
      );
      _notify();
      return story;
    } on ApiException catch (e) {
      _storiesError = describe(e);
      _notify();
      return null;
    }
  }

  /// 改故事（日期 / 标题）；`title` 传空串表示清空。
  Future<AlbumStory?> updateStory(
    AlbumStory story, {
    String? title,
    String? storyDate,
  }) async {
    String? titleCt;
    if (title != null) {
      final trimmed = title.trim();
      if (trimmed.isEmpty) {
        titleCt = '';
      } else {
        final wrappedAk = _envelopes[story.keyEpoch];
        if (wrappedAk == null || wrappedAk.isEmpty) {
          _storiesError = '你的钥匙还没到，暂时改不了标题';
          _notify();
          return null;
        }
        try {
          final ak = crypto.akOf(
            albumId: albumId,
            epoch: story.keyEpoch,
            akWrappedBase64: wrappedAk,
          );
          titleCt = crypto.encryptStoryTitle(
            albumId: albumId,
            storyId: story.storyId,
            epoch: story.keyEpoch,
            title: trimmed,
            ak: ak,
          );
        } on LockedException {
          _storiesError = '解锁后才能改标题';
          _notify();
          return null;
        } on DecryptException catch (e) {
          _storiesError = e.message;
          _notify();
          return null;
        }
      }
    }
    try {
      final updated = await api.updateStory(
        albumId,
        story.storyId,
        storyDate: storyDate ?? '',
        titleCt: titleCt,
      );
      _stories = List<AlbumStory>.unmodifiable(
        _stories.map((s) => s.storyId == updated.storyId ? updated : s),
      );
      _notify();
      return updated;
    } on ApiException catch (e) {
      _storiesError = describe(e);
      _notify();
      return null;
    }
  }

  /// 删故事：条目回散片（照片与配额不动），本地把它的条目并回散片区。
  Future<int?> deleteStory(AlbumStory story) async {
    try {
      final detached = await api.deleteStory(albumId, story.storyId);
      _stories = List<AlbumStory>.unmodifiable(
        _stories.where((s) => s.storyId != story.storyId),
      );
      _notify();
      return detached;
    } on ApiException catch (e) {
      _storiesError = describe(e);
      _notify();
      return null;
    }
  }

  /// 把条目归入 / 移出故事（storyId 为空即回散片）。
  Future<int> assignItems(String? storyId, List<String> assetIds) async {
    if (assetIds.isEmpty) return 0;
    try {
      return await api.assignStory(
        albumId,
        storyId: storyId,
        assetIds: assetIds,
      );
    } on ApiException catch (e) {
      _storiesError = describe(e);
      _notify();
      return 0;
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
    case 'ALBUM_MEMBER_LIMIT':
      return '这本相册的成员已经满了（最多 20 位）';
    case 'ALBUM_INVITEE_NOT_FOUND':
      return '这个手机号还没有注册娓娓时光';
    case 'ALBUM_EPOCH_CONFLICT':
      return '相册的钥匙刚被别人换过，请刷新后再试';
    case 'ALBUM_EPOCH_STALE':
      return '相册的钥匙变了，请刷新后再试';
    case 'ALBUM_KEY_PENDING':
      return '这把钥匙还没配好，稍等一下';
    case 'ALBUM_PASSWORD_REQUIRED':
      return '这个相册需要访问口令';
    case 'ALBUM_PASSWORD_WRONG':
      return '口令不对，再试一次';
    case 'ALBUM_PASSWORD_LOCKED':
      return '口令试错太多次，等一会儿再试';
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

/// 成员与权限（§8.3、§8.4）：邀请、改权限、移出、代补信封。
///
/// 三条口径直接来自架构，界面文案与它对齐：
///  - **移出成员 = 换锁**：走 rekey 的 B 类，一次原子提交；
///  - **移出只断未来**：他看不到之后新增的内容，已看过的收不回来；
///  - **邀请不发钥匙**：接受后由任一在线成员用他的 `UK` 公钥代补信封。
class AlbumMembersController {
  AlbumMembersController({
    required this.api,
    required this.crypto,
    required Album album,
    this.onAlbumChanged,
  }) : _album = album;

  final AlbumsApi api;
  final AlbumCrypto crypto;

  /// 轮换后把新的 epoch / 名字密文回传给列表或详情页。
  final void Function(Album album)? onAlbumChanged;

  Album _album;
  List<AlbumMember> _members = const <AlbumMember>[];
  List<AlbumKeyRequest> _requests = const <AlbumKeyRequest>[];
  bool _loading = false;
  bool _busy = false;
  String? _error;
  String _name = '';

  final List<void Function()> _listeners = <void Function()>[];

  void addListener(void Function() listener) => _listeners.add(listener);

  void removeListener(void Function() listener) => _listeners.remove(listener);

  Album get album => _album;

  /// 已解密的相册名（解不开为空串）。
  String get name => _name;

  bool get isOwner => _album.role == 'owner';
  bool get isLoading => _loading;
  bool get isBusy => _busy;
  String? get error => _error;

  /// 已加入的成员（含自己与 owner）。
  List<AlbumMember> get members =>
      _members.where((m) => m.state == 'active').toList(growable: false);

  /// 待接受的邀请。
  List<AlbumMember> get invitations =>
      _members.where((m) => m.state == 'invited').toList(growable: false);

  /// 待补信封的待办（谁在线谁代劳）。
  List<AlbumKeyRequest> get keyRequests => _requests;

  /// 有没有"补齐即可"的待办（任一成员都能做）。
  bool get canFillEnvelopes =>
      _requests.any((r) => !r.needsRotation && r.epoch == _album.keyEpoch);

  /// 有没有"必须先换代"的待办（只有 owner 能做）。
  bool get needsRotation => _requests.any((r) => r.needsRotation);

  /// 拉成员 + 待办 + 解密相册名。
  Future<void> load() async {
    if (_loading) return;
    _loading = true;
    _error = null;
    _notify();
    try {
      _album = await api.detail(_album.albumId);
      _members = await api.members(_album.albumId);
      _requests = await api.keyRequests(_album.albumId);
      _name = _decryptName();
    } on ApiException catch (e) {
      _error = describe(e);
    } finally {
      _loading = false;
      _notify();
    }
  }

  /// 邀请：只落一行"待接受"，不发钥匙。
  Future<bool> invite(String phone, String role) async {
    final trimmed = phone.trim();
    if (trimmed.isEmpty) {
      _error = '请输入对方的手机号';
      _notify();
      return false;
    }
    if (role != 'view' && role != 'upload') {
      _error = '只能选「一起加照片」或「只能看」';
      _notify();
      return false;
    }
    if (!isOwner) {
      _error = '只有创建者可以邀请成员';
      _notify();
      return false;
    }
    if (_busy) return false;
    _busy = true;
    _error = null;
    _notify();
    try {
      await api.invite(_album.albumId, phone: trimmed, role: role);
      _members = await api.members(_album.albumId);
      return true;
    } on ApiException catch (e) {
      _error = describe(e);
      return false;
    } finally {
      _busy = false;
      _notify();
    }
  }

  /// 改权限（view ↔ upload）：不换钥匙，之前上传的照片留在相册里。
  Future<bool> changeRole(AlbumMember member, String role) async {
    if (member.role == role) return true;
    if (!isOwner) {
      _error = '只有创建者可以改权限';
      _notify();
      return false;
    }
    if (_busy) return false;
    _busy = true;
    _error = null;
    _notify();
    try {
      await api.updateRole(_album.albumId, member.userId, role);
      _members = await api.members(_album.albumId);
      return true;
    } on ApiException catch (e) {
      _error = describe(e);
      return false;
    } finally {
      _busy = false;
      _notify();
    }
  }

  /// 移出成员：移出与换锁在同一个 rekey 请求里完成（没有单独的移除接口）。
  Future<bool> removeMember(AlbumMember member) async {
    if (!isOwner) {
      _error = '只有创建者可以移出成员';
      _notify();
      return false;
    }
    if (member.isOwner) {
      _error = '不能移出创建者';
      _notify();
      return false;
    }
    return _rotate(
      reason: 'member_removed',
      remove: <String>[member.userId],
      membersAfter: members
          .where((m) => m.userId != member.userId)
          .toList(growable: false),
    );
  }

  /// 代补信封（A 类）：epoch 不变，任一成员都能做。
  Future<bool> fillPendingKeys() async {
    final pending = _requests
        .where((r) => !r.needsRotation && r.epoch == _album.keyEpoch)
        .toList(growable: false);
    if (pending.isEmpty) return false;
    final wrapped = _album.akWrapped;
    if (wrapped == null || wrapped.isEmpty) {
      _error = '你的钥匙还没到，等别的成员补给你';
      _notify();
      return false;
    }
    if (_busy) return false;
    _busy = true;
    _error = null;
    _notify();
    try {
      final ak = crypto.akOf(
        albumId: _album.albumId,
        epoch: _album.keyEpoch,
        akWrappedBase64: wrapped,
      );
      final byID = <String, AlbumMember>{for (final m in _members) m.userId: m};
      final envelopes = <AlbumKeyEnvelope>[];
      for (final request in pending) {
        final target = byID[request.userId];
        if (target == null || target.ukPub.isEmpty) continue;
        envelopes.add(
          AlbumKeyEnvelope(
            userId: target.userId,
            epoch: _album.keyEpoch,
            wrappedAk: crypto.wrapAkForMember(
              albumId: _album.albumId,
              epoch: _album.keyEpoch,
              ak: ak,
              memberUserId: target.userId,
              memberUkPub: base64Decode(target.ukPub),
            ),
            alg: AlbumKeyMaterial.akAlg,
          ),
        );
      }
      if (envelopes.isEmpty) {
        _error = '拿不到对方的公钥，暂时补不了';
        return false;
      }
      await api.rekey(
        _album.albumId,
        expectedEpoch: _album.keyEpoch,
        reason: 'member_added',
        envelopes: envelopes,
      );
      _requests = await api.keyRequests(_album.albumId);
      _members = await api.members(_album.albumId);
      return true;
    } on LockedException {
      _error = '解锁后才能给别人补钥匙';
      return false;
    } on ApiException catch (e) {
      _error = describe(e);
      return false;
    } finally {
      _busy = false;
      _notify();
    }
  }

  /// 主动换代（B 类）：from_join 的新成员要等到下一代钥匙才看得到内容。
  Future<bool> rotateKeys() {
    return _rotate(
      reason: needsRotation ? 'from_join' : 'owner_request',
      remove: const <String>[],
      membersAfter: members,
    );
  }

  /// 换锁的公共路径：新 AK + 新名字密文 + 每位在册成员一条信封，一次提交。
  Future<bool> _rotate({
    required String reason,
    required List<String> remove,
    required List<AlbumMember> membersAfter,
  }) async {
    if (_busy) return false;
    _busy = true;
    _error = null;
    _notify();
    try {
      final newEpoch = _album.keyEpoch + 1;
      final material = crypto.rekeyMaterial(
        albumId: _album.albumId,
        newEpoch: newEpoch,
        name: _name,
        members: membersAfter,
      );
      final result = await api.rekey(
        _album.albumId,
        expectedEpoch: _album.keyEpoch,
        reason: reason,
        remove: remove,
        nameCt: material.nameCt,
        nameAlg: AlbumKeyMaterial.nameAlg,
        envelopes: material.envelopes,
      );
      crypto.cacheKey(
        albumId: _album.albumId,
        epoch: result.keyEpoch,
        ak: material.ak,
      );
      _album = result.album;
      _members = await api.members(_album.albumId);
      _requests = await api.keyRequests(_album.albumId);
      onAlbumChanged?.call(_album);
      return true;
    } on LockedException {
      _error = '解锁后才能换钥匙';
      return false;
    } on DecryptException catch (e) {
      _error = e.message;
      return false;
    } on ApiException catch (e) {
      _error = describe(e);
      return false;
    } finally {
      _busy = false;
      _notify();
    }
  }

  String _decryptName() {
    final wrapped = _album.akWrapped;
    if (wrapped == null || wrapped.isEmpty) return '';
    try {
      final ak = crypto.openAlbumKey(
        albumId: _album.albumId,
        epoch: _album.keyEpoch,
        akWrappedBase64: wrapped,
      );
      return crypto.decryptName(
        albumId: _album.albumId,
        epoch: _album.keyEpoch,
        nameCtBase64: _album.nameCt,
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

/// 故事详情的控制器：故事卡 + 60 张/页的条目（游标与散片区独立）。
///
/// 和 [AlbumDetailController] 分开是因为它与"整册时间线"是两条独立的翻页链路：
/// 从故事里退出来时，整册的游标不应当被故事内的滚动影响。
class AlbumStoryController {
  AlbumStoryController({
    required this.api,
    required this.crypto,
    required this.albumId,
    required this.storyId,
    this.pageSize = 60,
    this.initialStory,
  });

  final AlbumsApi api;
  final AlbumCrypto crypto;
  final String albumId;
  final String storyId;
  final int pageSize;

  /// 从时间线点进来时先拿到的故事卡（首屏不用等接口就能画标题）。
  final AlbumStory? initialStory;

  AlbumStory? _story;
  AlbumItemsPage _page = const AlbumItemsPage();
  bool _loading = false;
  bool _loadingMore = false;
  String? _error;
  final Map<int, String> _envelopes = <int, String>{};

  final List<void Function()> _listeners = <void Function()>[];

  void addListener(void Function() listener) => _listeners.add(listener);
  void removeListener(void Function() listener) => _listeners.remove(listener);

  AlbumStory? get story => _story ?? initialStory;
  List<AlbumEntry> get items => _page.items;
  int get totalCount => _page.totalCount;
  bool get hasMore => _page.hasMore;
  bool get isLoading => _loading;
  bool get isLoadingMore => _loadingMore;
  String? get error => _error;
  bool get isEmpty => _page.items.isEmpty && !_loading;

  /// 展示用标题：没起名时就是日期（`6月1日`）。
  String get title {
    final story = this.story;
    if (story == null) return '';
    if (!story.hasTitle) return story.fallbackTitle;
    final wrappedAk = _envelopes[story.keyEpoch];
    if (wrappedAk == null || wrappedAk.isEmpty) return story.fallbackTitle;
    try {
      final ak = crypto.akOf(
        albumId: albumId,
        epoch: story.keyEpoch,
        akWrappedBase64: wrappedAk,
      );
      final out = crypto.decryptStoryTitle(
        albumId: albumId,
        storyId: story.storyId,
        epoch: story.keyEpoch,
        titleCtBase64: story.titleCt,
        ak: ak,
      );
      return out.isEmpty ? story.fallbackTitle : out;
    } catch (_) {
      return story.fallbackTitle;
    }
  }

  /// 首屏：故事卡 + 第一页条目 + 我的信封。
  Future<void> loadFirst() async {
    if (_loading) return;
    _loading = true;
    _error = null;
    _notify();
    try {
      final results = await Future.wait<Object>(<Future<Object>>[
        api.storyDetail(albumId, storyId, limit: pageSize),
        api.keys(albumId),
      ]);
      final view = results[0] as AlbumStoryView;
      final keys = results[1] as List<AlbumKeyEnvelope>;
      _story = view.story;
      _page = view.items;
      _envelopes
        ..clear()
        ..addEntries(keys.map((k) => MapEntry(k.epoch, k.wrappedAk)));
    } on ApiException catch (e) {
      _error = describe(e);
    } finally {
      _loading = false;
      _notify();
    }
  }

  /// 上拉分页（60 张/页）。
  Future<void> loadMore() async {
    if (_loading || _loadingMore || !_page.hasMore) return;
    final cursor = _page.nextCursor;
    if (cursor == null || cursor.isEmpty) return;
    _loadingMore = true;
    _notify();
    try {
      final next = await api.storyDetail(
        albumId,
        storyId,
        cursor: cursor,
        limit: pageSize,
      );
      final seen = _page.items.map((e) => e.assetId).toSet();
      _page = AlbumItemsPage(
        items: List<AlbumEntry>.unmodifiable(<AlbumEntry>[
          ..._page.items,
          ...next.items.items.where((e) => seen.add(e.assetId)),
        ]),
        groups: _page.groups,
        totalCount: next.items.totalCount,
        nextCursor: next.items.nextCursor,
        hasMore: next.items.hasMore,
      );
    } on ApiException catch (e) {
      _error = describe(e);
    } finally {
      _loadingMore = false;
      _notify();
    }
  }

  /// 用该故事自己的 epoch 的 AK 加密新标题；拿不到钥匙返回 null（不改标题）。
  String? encryptTitle(String title) {
    final story = this.story;
    if (story == null) return null;
    final wrappedAk = _envelopes[story.keyEpoch];
    if (wrappedAk == null || wrappedAk.isEmpty) return null;
    try {
      final ak = crypto.akOf(
        albumId: albumId,
        epoch: story.keyEpoch,
        akWrappedBase64: wrappedAk,
      );
      return crypto.encryptStoryTitle(
        albumId: albumId,
        storyId: story.storyId,
        epoch: story.keyEpoch,
        title: title,
        ak: ak,
      );
    } catch (_) {
      return null;
    }
  }

  /// 条目自己的 `FK`：用该条目的 epoch 的信封解 `wrappedFk`。
  Uint8List? fkOf(AlbumEntry entry) {
    final wrappedAk = _envelopes[entry.keyEpoch];
    if (wrappedAk == null || wrappedAk.isEmpty || entry.wrappedFk.isEmpty) {
      return null;
    }
    try {
      final ak = crypto.akOf(
        albumId: albumId,
        epoch: entry.keyEpoch,
        akWrappedBase64: wrappedAk,
      );
      return crypto.unwrapFk(
        albumId: albumId,
        assetId: entry.assetId,
        epoch: entry.keyEpoch,
        wrappedFkBase64: entry.wrappedFk,
        ak: ak,
      );
    } catch (_) {
      return null;
    }
  }

  void _notify() {
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }
}
