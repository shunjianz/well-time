/// 云图库控制器（§7.3 #42 / #14）：首屏、上拉分页、筛选、增量对账。
///
/// 刻意不继承 Flutter 的 `ChangeNotifier`：这一层是纯 Dart 状态机，单测直接 new 出来喂假 API
/// 就能验证分页与墓碑，不需要 Flutter 引擎。UI 侧用 `AnimatedBuilder`/`setState` 订阅
/// [LibraryController.onChanged]。
library;

import 'api.dart';
import 'models.dart';
import 'window.dart';

/// 云图库一屏的控制器。
class LibraryController {
  LibraryController({required this.api, this.mutations, this.pageSize = 60});

  /// 读接口（假实现用于单测）。
  final LibraryReadApi api;

  /// 回收站写接口；为空表示当前会话只读（例如未解锁时）。
  final LibraryTrashApi? mutations;

  /// 一页条数，与服务端默认值一致。
  final int pageSize;

  LibraryWindow _window = const LibraryWindow();
  LibraryFilter _filter = const LibraryFilter();
  LibraryUsage? _usage;

  bool _loading = false;
  bool _loadingMore = false;
  String? _error;
  int _lastSeq = 0;
  bool _needsRefresh = false;

  final List<void Function()> _listeners = <void Function()>[];

  /// 订阅数据变化（UI 在 `initState` 里订阅、`dispose` 里退订）。
  void addListener(void Function() listener) => _listeners.add(listener);

  /// 退订。
  void removeListener(void Function() listener) => _listeners.remove(listener);

  /// 当前窗口。
  LibraryWindow get window => _window;

  /// 当前筛选条件。
  LibraryFilter get filter => _filter;

  /// 最近一次拉到的用量。
  LibraryUsage? get usage => _usage;

  /// 首屏是否在加载（骨架屏）。
  bool get isLoading => _loading;

  /// 是否在加载下一页（底部转圈）。
  bool get isLoadingMore => _loadingMore;

  /// 最近一次错误文案（已按用户口径组织，可直接展示）。
  String? get error => _error;

  /// 增量同步的游标。
  int get lastSeq => _lastSeq;

  /// 首屏加载：第一页 + 用量。
  Future<void> loadFirst() async {
    if (_loading) return;
    _loading = true;
    _error = null;
    _notify();
    try {
      final page = await api.fetchAssets(
        limit: pageSize,
        groupByDay: true,
        filter: _filter,
      );
      _window = _window.replacePage(page);
      // 首屏把游标对齐到当前水位：之后只看"这一屏之后发生的事"。
      _lastSeq = await _currentWatermark();
      _needsRefresh = false;
      await _loadUsage();
    } on ApiException catch (e) {
      _error = _describe(e);
    } finally {
      _loading = false;
      _notify();
    }
  }

  /// 上拉分页。没有更多或正在加载时是空操作（滚动回调里可以放心调用）。
  Future<void> loadMore() async {
    if (_loading || _loadingMore) return;
    if (!_window.hasMore) return;
    final cursor = _window.nextCursor;
    if (cursor == null || cursor.isEmpty) return;

    _loadingMore = true;
    _notify();
    try {
      final page = await api.fetchAssets(
        cursor: cursor,
        limit: pageSize,
        groupByDay: true,
        filter: _filter,
      );
      _window = _window.appendPage(page);
      _error = null;
    } on ApiException catch (e) {
      _error = _describe(e);
    } finally {
      _loadingMore = false;
      _notify();
    }
  }

  /// 重新拉第一页（下拉刷新 / 同步后发现窗口里缺素材）。
  Future<void> refresh() async {
    _window = const LibraryWindow().withPending(_window.pending);
    _notify();
    await loadFirst();
  }

  /// 切换筛选条件并重新拉第一页。
  Future<void> applyFilter(LibraryFilter next) async {
    if (next == _filter) return;
    _filter = next;
    _window = const LibraryWindow().withPending(_window.pending);
    _notify();
    await loadFirst();
  }

  /// 更新本机待备份项（上传队列进度变化时调用；不触发网络请求）。
  void setPending(List<PendingUpload> pending) {
    _window = _window.withPending(pending);
    _notify();
  }

  /// 增量对账：拉到游标之后的所有变更并就地应用。
  ///
  /// 返回本轮应用的变更条数，便于界面上"刚刚更新"的提示。
  ///
  /// 处理规则：
  /// - `op='delete'` 的素材 → 立刻从窗口摘除（对应"删除后同步消失"）；
  /// - 窗口里已有的素材 → 用 `verifyState` 翻角标（待备份 ↔ 已备份）；
  /// - 窗口里没有的素材 → 只打 `needsRefresh`，不为一条变更去拼半张图；
  ///   本轮结束后统一重拉第一页，保证顺序与分组仍是服务端口径。
  Future<int> syncChanges({int maxRounds = 5}) async {
    var applied = 0;
    try {
      for (var round = 0; round < maxRounds; round++) {
        final batch = await api.fetchChanges(since: _lastSeq, limit: 500);
        for (final entry in batch.changes) {
          if (!entry.isAsset) continue;
          if (entry.isDelete) {
            if (_window.assetById(entry.entityId) != null) {
              _window = _window.withoutAsset(entry.entityId);
              applied++;
            }
            continue;
          }
          final verifyState = entry.verifyState;
          if (verifyState != null) {
            if (_window.assetById(entry.entityId) != null) {
              _window = _window.withVerifyState(entry.entityId, verifyState);
              applied++;
            } else {
              _needsRefresh = true;
            }
          }
        }
        _lastSeq = batch.nextSeq;
        _notify();
        if (!batch.hasMore || batch.changes.isEmpty) break;
      }

      if (_needsRefresh) {
        _needsRefresh = false;
        await refresh();
      }
      _error = null;
    } on ApiException catch (e) {
      _error = _describe(e);
      _notify();
    }
    return applied;
  }

  /// 移入回收站（宫格多选删除）。
  ///
  /// 服务端已经在同一个事务里下发了 `op='delete'`，本地仍然立刻摘除：
  /// 删除是用户最不能容忍"没反应"的操作，不能等下一次增量对账才消失。
  Future<MutateResult> trashAssets(List<String> assetIds) async {
    final api = mutations;
    if (api == null) {
      throw StateError('当前会话未接入回收站接口');
    }
    final result = await api.trashAssets(assetIds);
    for (final id in result.updated) {
      _window = _window.withoutAsset(id);
    }
    _notify();
    // 回收站占用立刻反映到容量页（usedBytes 不变，trashedBytes 变），不刷新会让用户以为没删掉。
    await reloadUsage();
    return result;
  }

  /// 重新拉用量（容量页进入时调用）。
  Future<void> reloadUsage() async {
    try {
      await _loadUsage();
      _notify();
    } on ApiException catch (e) {
      _error = _describe(e);
      _notify();
    }
  }

  /// 退出登录时清空。
  void reset() {
    _window = const LibraryWindow();
    _usage = null;
    _error = null;
    _lastSeq = 0;
    _needsRefresh = false;
    _filter = const LibraryFilter();
    _notify();
  }

  Future<void> _loadUsage() async {
    _usage = await api.fetchUsage();
  }

  /// 当前同步水位：不传 since 让服务端只回答"现在到哪儿了"，不重放历史。
  Future<int> _currentWatermark() async {
    final batch = await api.fetchChanges(limit: 1);
    return batch.nextSeq;
  }

  void _notify() {
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }

  /// 把契约错误码翻成用户能看懂的一句话（服务端 message 只用于排障，R24）。
  String _describe(ApiException e) {
    switch (e.code) {
      case 'AUTH_INVALID':
      case 'DEVICE_REVOKED':
        return '登录状态已失效，请重新登录';
      case 'ASSET_NOT_IN_LIBRARY':
        return '这张照片不在你的云图库里';
      case 'QUOTA_EXCEEDED':
        return '云图库空间不足，已有照片不受影响';
      case 'RATE_LIMITED':
        return '请求太频繁了，稍等一下再试';
      case 'INTERNAL':
        return '服务暂时不可用，请稍后再试';
      default:
        return '加载失败，请稍后重试';
    }
  }
}
