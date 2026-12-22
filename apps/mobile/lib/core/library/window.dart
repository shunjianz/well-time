/// 云图库当前这一屏的数据窗口（纯数据，无 Flutter 依赖）。
///
/// 分页、增量对账、删除后消失这三件事都落在这里，控制器只负责"什么时候调用"。
/// 窗口是**不可变**的：每次变更返回新实例，UI 直接比较对象即可，不需要 diff。
library;

import 'models.dart';

/// 云图库的一屏数据：已加载的素材 + 日分桶 + 本机待备份项。
class LibraryWindow {
  const LibraryWindow({
    this.items = const <LibraryAsset>[],
    this.groups = const <DayGroup>[],
    this.pending = const <PendingUpload>[],
    this.totalCount = 0,
    this.nextCursor,
    this.hasMore = false,
  });

  /// 已加载的素材，按服务端顺序（时间倒序）。
  final List<LibraryAsset> items;

  /// 日分桶，按时间倒序；桶里的计数是整天口径。
  final List<DayGroup> groups;

  /// 本机还没传完的项（来自上传队列），显示为「待备份」。
  final List<PendingUpload> pending;

  /// 当前筛选条件下的总张数。
  final int totalCount;

  final String? nextCursor;
  final bool hasMore;

  /// 纯云端与纯本机都为空时才算空态。
  bool get isEmpty => items.isEmpty && pending.isEmpty;

  /// 已备份的张数（本屏已加载部分）。
  int get backedUpCount => items.where((a) => a.isBackedUp).length;

  /// 待备份的张数 = 未复核的服务端素材 + 本机队列。
  int get pendingCount =>
      items.where((a) => !a.isBackedUp).length + pending.length;

  /// 按 assetId 找一张。
  LibraryAsset? assetById(String assetId) {
    for (final asset in items) {
      if (asset.assetId == assetId) return asset;
    }
    return null;
  }

  /// 首屏 / 刷新：整页替换，**保留**本机待备份项。
  LibraryWindow replacePage(LibraryPage page) => LibraryWindow(
    items: List<LibraryAsset>.unmodifiable(page.items),
    groups: List<DayGroup>.unmodifiable(page.groups),
    pending: pending,
    totalCount: page.totalCount,
    nextCursor: page.nextCursor,
    hasMore: page.hasMore,
  );

  /// 上拉分页：把新一页接在后面。
  ///
  /// - 素材按 `assetId` 去重：翻页期间有新上传插到前面时，服务端可能把同一张返回两次，
  ///   重复渲染会让 `ValueKey` 冲突；
  /// - 日分桶用服务端的最新计数覆盖同一天的旧值（服务端的计数是整天口径，比本地累加准）。
  LibraryWindow appendPage(LibraryPage page) {
    final seen = items.map((a) => a.assetId).toSet();
    final merged = <LibraryAsset>[...items];
    for (final asset in page.items) {
      if (seen.add(asset.assetId)) merged.add(asset);
    }

    final mergedGroups = <DayGroup>[...groups];
    for (final group in page.groups) {
      final index = mergedGroups.indexWhere((g) => g.day == group.day);
      if (index >= 0) {
        mergedGroups[index] = group;
      } else {
        mergedGroups.add(group);
      }
    }
    mergedGroups.sort((a, b) => b.day.compareTo(a.day));

    return LibraryWindow(
      items: List<LibraryAsset>.unmodifiable(merged),
      groups: List<DayGroup>.unmodifiable(mergedGroups),
      pending: pending,
      totalCount: page.totalCount > 0 ? page.totalCount : totalCount,
      nextCursor: page.nextCursor,
      hasMore: page.hasMore,
    );
  }

  /// 更新本机待备份项（上传队列每次进度变化时调用）。
  LibraryWindow withPending(List<PendingUpload> next) => LibraryWindow(
    items: items,
    groups: groups,
    pending: List<PendingUpload>.unmodifiable(next),
    totalCount: totalCount,
    nextCursor: nextCursor,
    hasMore: hasMore,
  );

  /// 墓碑：把一张从窗口里摘掉，并把所在日分桶的计数减一（桶空了就删桶）。
  ///
  /// 这是"删除后同步消失"的客户端一半：服务端 `sync/changes` 给出 `op='delete'`，
  /// 这里就地摘除，不需要重新拉整页。
  LibraryWindow withoutAsset(String assetId) {
    final asset = assetById(assetId);
    if (asset == null) return this;

    final nextItems = items
        .where((a) => a.assetId != assetId)
        .toList(growable: false);
    final nextGroups = <DayGroup>[];
    for (final group in groups) {
      if (group.day != asset.takenDay) {
        nextGroups.add(group);
        continue;
      }
      final count = group.count > 0 ? group.count - 1 : 0;
      if (count == 0) continue;
      nextGroups.add(
        group.copyWith(
          count: count,
          backedUp: asset.isBackedUp
              ? (group.backedUp > 0 ? group.backedUp - 1 : 0)
              : group.backedUp,
          pending: asset.isBackedUp
              ? group.pending
              : (group.pending > 0 ? group.pending - 1 : 0),
        ),
      );
    }

    return LibraryWindow(
      items: List<LibraryAsset>.unmodifiable(nextItems),
      groups: List<DayGroup>.unmodifiable(nextGroups),
      pending: pending,
      totalCount: totalCount > 0 ? totalCount - 1 : 0,
      nextCursor: nextCursor,
      hasMore: hasMore,
    );
  }

  /// 复核结论变化：只改状态字段与所在日分桶的已备份/待备份计数。
  LibraryWindow withVerifyState(
    String assetId,
    String verifyState, {
    String? verifiedAt,
  }) {
    final index = items.indexWhere((a) => a.assetId == assetId);
    if (index < 0) return this;
    final before = items[index];
    if (before.verifyState == verifyState) return this;

    final after = before.withVerifyState(verifyState, verifiedAt: verifiedAt);
    final nextItems = <LibraryAsset>[...items];
    nextItems[index] = after;

    final becameBackedUp = after.isBackedUp && !before.isBackedUp;
    final becamePending = !after.isBackedUp && before.isBackedUp;
    final nextGroups = groups
        .map((group) {
          if (group.day != after.takenDay) return group;
          if (becameBackedUp) {
            return group.copyWith(
              backedUp: group.backedUp + 1,
              pending: group.pending > 0 ? group.pending - 1 : 0,
            );
          }
          if (becamePending) {
            return group.copyWith(
              backedUp: group.backedUp > 0 ? group.backedUp - 1 : 0,
              pending: group.pending + 1,
            );
          }
          return group;
        })
        .toList(growable: false);

    return LibraryWindow(
      items: List<LibraryAsset>.unmodifiable(nextItems),
      groups: List<DayGroup>.unmodifiable(nextGroups),
      pending: pending,
      totalCount: totalCount,
      nextCursor: nextCursor,
      hasMore: hasMore,
    );
  }
}
