/// 回收站控制器（§8.10）：列表、恢复、清空。
///
/// 纯 Dart，不依赖 Flutter：界面订阅 [onChanged]，单测直接喂假接口。
/// 三条口径：
///  - 列出的是"已经不在宫格里"的素材，恢复后要回宫格，因此恢复成功会回调 `onRestored`，
///    由云图库那一层重拉第一页（顺序与分组以服务端为准）；
///  - 清空只接受已在回收站的素材，服务端会跳过宫格里的（这里不做二次判断）；
///  - 失败保留列表原样，只把错误文案交给界面。
library;

import 'api.dart';
import 'models.dart';

/// 回收站一屏的控制器。
class TrashController {
  TrashController({required this.api, this.pageSize = 60});

  /// 回收站接口。
  final LibraryTrashApi api;

  /// 一页条数。
  final int pageSize;

  TrashPage _page = const TrashPage();
  bool _loading = false;
  bool _loadingMore = false;
  bool _busy = false;
  String? _error;

  final List<void Function()> _listeners = <void Function()>[];

  /// 恢复成功后的回调（云图库用它刷新宫格）。
  Future<void> Function()? onRestored;

  /// 订阅数据变化。
  void addListener(void Function() listener) => _listeners.add(listener);

  /// 退订。
  void removeListener(void Function() listener) => _listeners.remove(listener);

  /// 当前回收站条目。
  List<TrashedAsset> get items => _page.items;

  /// 本库回收站总数（含未加载页）。
  int get totalCount => _page.totalCount;

  /// 是否还有下一页。
  bool get hasMore => _page.hasMore;

  /// 首屏是否在加载。
  bool get isLoading => _loading;

  /// 是否在加载下一页。
  bool get isLoadingMore => _loadingMore;

  /// 是否有恢复 / 清空正在进行（按钮置灰，避免重复提交）。
  bool get isBusy => _busy;

  /// 最近一次错误文案（已是用户口径）。
  String? get error => _error;

  /// 空态：真的没有素材，而不是还在加载。
  bool get isEmpty => _page.items.isEmpty && !_loading;

  /// 拉第一页。
  Future<void> loadFirst() async {
    if (_loading) return;
    _loading = true;
    _error = null;
    _notify();
    try {
      _page = await api.fetchTrash(limit: pageSize);
    } on ApiException catch (e) {
      _error = _describe(e);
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
      final next = await api.fetchTrash(cursor: cursor, limit: pageSize);
      final seen = _page.items.map((a) => a.assetId).toSet();
      final merged = <TrashedAsset>[..._page.items];
      for (final item in next.items) {
        if (seen.add(item.assetId)) merged.add(item);
      }
      _page = TrashPage(
        items: List<TrashedAsset>.unmodifiable(merged),
        totalCount: next.totalCount > 0 ? next.totalCount : _page.totalCount,
        nextCursor: next.nextCursor,
        hasMore: next.hasMore,
      );
      _error = null;
    } on ApiException catch (e) {
      _error = _describe(e);
    } finally {
      _loadingMore = false;
      _notify();
    }
  }

  /// 恢复一张：成功后从列表摘除，并通知云图库刷新。
  Future<bool> restore(String assetId) async {
    final result = await _run(() => api.restoreAssets(<String>[assetId]));
    if (result == null) return false;
    _removeLocally(result.updated);
    await onRestored?.call();
    return result.updated.isNotEmpty;
  }

  /// 彻底删除指定的若干张（回收站行内操作）。
  Future<int> purgeAssets(List<String> assetIds) async {
    final result = await _run(() => api.purgeAssets(assetIds));
    if (result == null) return 0;
    _removeLocally(result.updated);
    return result.updated.length;
  }

  /// 立即清空回收站（全部条目）。
  ///
  /// 分批提交（每批 50）：一次请求太多素材会让 worker 单轮做得太慢，
  /// 而用户点"清空"要的是尽快看到回收站变空。
  Future<int> purgeAll() async {
    if (_page.items.isEmpty) return 0;
    var done = 0;
    final ids = _page.items.map((a) => a.assetId).toList(growable: false);
    for (var i = 0; i < ids.length; i += 50) {
      final batch = ids.sublist(i, i + 50 > ids.length ? ids.length : i + 50);
      final result = await _run(() => api.purgeAssets(batch));
      if (result == null) break;
      done += result.updated.length;
      _removeLocally(result.updated);
    }
    return done;
  }

  /// 恢复 / 清空共用：拿写锁、翻译错误、通知界面。
  Future<MutateResult?> _run(Future<MutateResult> Function() action) async {
    if (_busy) return null;
    _busy = true;
    _error = null;
    _notify();
    try {
      return await action();
    } on ApiException catch (e) {
      _error = _describe(e);
      return null;
    } finally {
      _busy = false;
      _notify();
    }
  }

  void _removeLocally(List<String> ids) {
    if (ids.isEmpty) return;
    final gone = ids.toSet();
    _page = TrashPage(
      items: List<TrashedAsset>.unmodifiable(
        _page.items.where((a) => !gone.contains(a.assetId)),
      ),
      totalCount: _page.totalCount > gone.length
          ? _page.totalCount - gone.length
          : 0,
      nextCursor: _page.nextCursor,
      hasMore: _page.hasMore,
    );
    _notify();
  }

  /// 退出登录时清空。
  void reset() {
    _page = const TrashPage();
    _error = null;
    _busy = false;
    _notify();
  }

  void _notify() {
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }

  /// 契约错误码 → 用户文案（与云图库同一套口径）。
  String _describe(ApiException e) {
    switch (e.code) {
      case 'AUTH_INVALID':
      case 'DEVICE_REVOKED':
        return '登录状态已失效，请重新登录';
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
}
