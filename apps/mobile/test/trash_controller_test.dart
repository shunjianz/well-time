import 'package:flutter_test/flutter_test.dart';
import 'package:weiweishiguang/core/library/api.dart';
import 'package:weiweishiguang/core/library/controller.dart';
import 'package:weiweishiguang/core/library/models.dart';
import 'package:weiweishiguang/core/library/trash_controller.dart';

/// 回收站控制器（§8.10）：列表、恢复、清空、幂等与错误口径。
void main() {
  test('首屏 + 上拉分页：按 assetId 去重，不重复渲染', () async {
    final api = _FakeTrashApi([
      _item('A', daysLeft: 60),
      _item('B', daysLeft: 59),
      _item('B', daysLeft: 59), // 服务端重复给出（翻页期间未变化），本地必须去重
      _item('C', daysLeft: 58),
    ]);
    final controller = TrashController(api: api, pageSize: 2);

    await controller.loadFirst();
    expect(controller.items.map((a) => a.assetId), <String>[_id('A'), _id('B')]);
    expect(controller.hasMore, isTrue);

    await controller.loadMore();
    expect(
      controller.items.map((a) => a.assetId),
      <String>[_id('A'), _id('B'), _id('C')],
    );
    expect(controller.hasMore, isFalse);
  });

  test('恢复：从回收站摘除并回调云图库刷新', () async {
    final api = _FakeTrashApi([_item('A'), _item('B')]);
    final controller = TrashController(api: api);
    var refreshed = 0;
    controller.onRestored = () async => refreshed++;

    await controller.loadFirst();
    final ok = await controller.restore(_id('A'));

    expect(ok, isTrue);
    expect(controller.items.map((a) => a.assetId), <String>[_id('B')]);
    expect(controller.totalCount, 1);
    expect(refreshed, 1);
  });

  test('清空：分批提交（每批最多 50），全部成功后列表为空', () async {
    final api = _FakeTrashApi([
      for (var i = 0; i < 120; i++) _item('ID$i', daysLeft: 60),
    ]);
    final controller = TrashController(api: api, pageSize: 200);
    await controller.loadFirst();

    final done = await controller.purgeAll();

    expect(done, 120);
    expect(controller.items, isEmpty);
    expect(api.purgeBatches, <int>[50, 50, 20]);
  });

  test('失败只报文案，不改列表', () async {
    final api = _FakeTrashApi([_item('A')], failPurge: true);
    final controller = TrashController(api: api);
    await controller.loadFirst();

    final done = await controller.purgeAll();

    expect(done, 0);
    expect(controller.items.length, 1);
    expect(controller.error, '服务暂时不可用，请稍后再试');
  });

  test('宫格多选删除：本地立刻摘除，不等下一次对账', () async {
    final api = _FakeLibraryApi();
    final controller = LibraryController(api: api, mutations: api);
    await controller.loadFirst();
    expect(controller.window.items.length, 2);

    final result = await controller.trashAssets(<String>[_id('A')]);

    expect(result.updated, <String>[_id('A')]);
    expect(
      controller.window.items.map((a) => a.assetId),
      <String>[_id('B')],
      reason: '删除后不能等同步才消失',
    );
    expect(api.usageCalls, greaterThanOrEqualTo(1), reason: '回收站占用要立刻反映到容量');
  });

  test('恢复计数口径：剩余天数来自服务端，不在客户端推算', () {
    final item = _item('A', daysLeft: 60);
    expect(item.countdownLabel, '还有 60 天清空');
    expect(_item('B', daysLeft: 0).countdownLabel, '即将清空');
  });
}

/// 与服务端一致：ID 固定 16 字符。
String _id(String raw) => raw.padRight(16, 'A');

TrashedAsset _item(String id, {int daysLeft = 60}) => TrashedAsset(
  assetId: _id(id),
  mediaType: 'photo',
  source: 'camera',
  takenDay: '2026-11-04',
  dedupeTag: 'a' * 64,
  verifyState: 'verified',
  ciphertextSize: 1024,
  trashedAt: '2026-11-05T09:00:00Z',
  purgeAfter: '2027-01-04T09:00:00Z',
  daysLeft: daysLeft,
);

/// 假回收站接口：按游标切片，可注入失败。
class _FakeTrashApi implements LibraryTrashApi {
  _FakeTrashApi(this.all, {this.failPurge = false});

  final List<TrashedAsset> all;
  final bool failPurge;

  /// 每次清空提交的批大小，用于断言分批策略。
  final List<int> purgeBatches = <int>[];

  @override
  Future<TrashPage> fetchTrash({String? cursor, int limit = 60}) async {
    final start = cursor == null ? 0 : int.parse(cursor);
    final end = start + limit > all.length ? all.length : start + limit;
    if (start >= all.length) {
      return const TrashPage(items: <TrashedAsset>[], totalCount: 0);
    }
    return TrashPage(
      items: all.sublist(start, end),
      totalCount: all.length,
      nextCursor: end < all.length ? '$end' : null,
      hasMore: end < all.length,
    );
  }

  @override
  Future<MutateResult> trashAssets(List<String> assetIds) async =>
      MutateResult(updated: assetIds);

  @override
  Future<MutateResult> restoreAssets(List<String> assetIds) async {
    all.removeWhere((a) => assetIds.contains(a.assetId));
    return MutateResult(updated: assetIds);
  }

  @override
  Future<MutateResult> purgeAssets(List<String> assetIds) async {
    if (failPurge) {
      throw const ApiException('INTERNAL', '数据库出错');
    }
    purgeBatches.add(assetIds.length);
    all.removeWhere((a) => assetIds.contains(a.assetId));
    return MutateResult(updated: assetIds);
  }
}

/// 假云图库：两张素材 + 一次删除，用于验证"本地立刻摘除"。
class _FakeLibraryApi implements LibraryReadApi, LibraryTrashApi {
  int usageCalls = 0;
  List<String> items = <String>[_id('A'), _id('B')];

  LibraryAsset _asset(String id) => LibraryAsset(
    assetId: id,
    mediaType: 'photo',
    source: 'camera',
    takenDay: '2026-11-04',
    dedupeTag: 'b' * 64,
    hashAlg: 'blake3-256-1',
    verifyState: 'verified',
    ciphertextSize: 1024,
    variants: const <String>['thumb'],
    resourceRoles: const <String>['photo'],
  );

  @override
  Future<LibraryPage> fetchAssets({
    String? cursor,
    int limit = 60,
    bool groupByDay = true,
    LibraryFilter filter = const LibraryFilter(),
  }) async {
    final assets = items.map(_asset).toList(growable: false);
    return LibraryPage(
      items: assets,
      groups: const <DayGroup>[
        DayGroup(day: '2026-11-04', count: 2, backedUp: 2, pending: 0),
      ],
      totalCount: assets.length,
      hasMore: false,
    );
  }

  @override
  Future<LibraryUsage> fetchUsage() async {
    usageCalls++;
    return const LibraryUsage(
      usedBytes: 2048,
      quotaBytes: 5368709120,
      quotaPlan: 'free',
      freeBytes: 5368707072,
      overQuota: false,
      assetCount: 2,
      activeAssetCount: 2,
      backedUpCount: 2,
      trashedBytes: 0,
      trashedCount: 0,
      byMediaType: <UsageSlice>[],
      bySource: <UsageSlice>[],
      byDevice: <UsageSlice>[],
      devices: <DeviceSummary>[],
    );
  }

  @override
  Future<ChangeBatch> fetchChanges({int? since, int limit = 500}) async =>
      const ChangeBatch(
        changes: <ChangeEntry>[],
        nextSeq: 0,
        hasMore: false,
      );

  @override
  Future<List<SignedSlot>> fetchSlots(
    List<SlotRequest> requests, {
    String? albumId,
    Map<String, String>? headers,
  }) async => const <SignedSlot>[];

  @override
  Future<MutateResult> trashAssets(List<String> assetIds) async {
    items = items.where((id) => !assetIds.contains(id)).toList();
    return MutateResult(updated: assetIds);
  }

  @override
  Future<MutateResult> restoreAssets(List<String> assetIds) async =>
      MutateResult(updated: assetIds);

  @override
  Future<MutateResult> purgeAssets(List<String> assetIds) async =>
      MutateResult(updated: assetIds);

  @override
  Future<TrashPage> fetchTrash({String? cursor, int limit = 60}) async =>
      const TrashPage();
}
