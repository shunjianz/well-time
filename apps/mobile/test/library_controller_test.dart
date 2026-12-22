import 'package:flutter_test/flutter_test.dart';
import 'package:weiweishiguang/core/library/api.dart';
import 'package:weiweishiguang/core/library/controller.dart';
import 'package:weiweishiguang/core/library/models.dart';

/// 内存版读接口：记录调用参数，返回预置数据，用于验证控制器状态机。
class _FakeApi implements LibraryReadApi {
  _FakeApi({List<LibraryPage>? pages, List<ChangeBatch>? batches})
    : _pages = pages ?? <LibraryPage>[],
      _batches = batches ?? <ChangeBatch>[];

  final List<LibraryPage> _pages;
  final List<ChangeBatch> _batches;

  /// 用量夹具：配额 1000 字节、已用 100，便于断言比例与余量。
  final LibraryUsage usage = const LibraryUsage(
    usedBytes: 100,
    quotaBytes: 1000,
    quotaPlan: 'free',
    freeBytes: 900,
    overQuota: false,
    assetCount: 2,
    activeAssetCount: 2,
    backedUpCount: 1,
    trashedBytes: 0,
    trashedCount: 0,
    byMediaType: <UsageSlice>[],
    bySource: <UsageSlice>[],
    byDevice: <UsageSlice>[],
    devices: <DeviceSummary>[],
  );

  int pageCalls = 0;
  int changeCalls = 0;
  final List<String?> cursors = <String?>[];
  final List<LibraryFilter> filters = <LibraryFilter>[];
  final List<int?> sinceCalls = <int?>[];

  @override
  Future<LibraryPage> fetchAssets({
    String? cursor,
    int limit = 60,
    bool groupByDay = true,
    LibraryFilter filter = const LibraryFilter(),
  }) async {
    cursors.add(cursor);
    filters.add(filter);
    final index = pageCalls;
    pageCalls++;
    if (index < _pages.length) return _pages[index];
    return const LibraryPage(
      items: <LibraryAsset>[],
      groups: <DayGroup>[],
      totalCount: 0,
      hasMore: false,
    );
  }

  @override
  Future<ChangeBatch> fetchChanges({int? since, int limit = 500}) async {
    sinceCalls.add(since);
    // 第一次调用（since == null）是首屏对齐水位
    if (since == null) {
      return const ChangeBatch(
        changes: <ChangeEntry>[],
        nextSeq: 100,
        hasMore: false,
      );
    }
    final index = changeCalls;
    changeCalls++;
    if (index < _batches.length) return _batches[index];
    return const ChangeBatch(
      changes: <ChangeEntry>[],
      nextSeq: 100,
      hasMore: false,
    );
  }

  @override
  Future<LibraryUsage> fetchUsage() async => usage;

  @override
  Future<List<SignedSlot>> fetchSlots(
    List<SlotRequest> requests, {
    String? albumId,
    Map<String, String>? headers,
  }) async => const <SignedSlot>[];
}

LibraryAsset _asset(
  String id, {
  String day = '2026-11-02',
  String state = 'verified',
}) => LibraryAsset(
  assetId: id,
  mediaType: 'photo',
  source: 'camera',
  takenDay: day,
  dedupeTag: 'ab' * 32,
  hashAlg: 'blake3-256-1',
  verifyState: state,
  ciphertextSize: 1024,
  variants: const <String>['thumb'],
  resourceRoles: const <String>['photo'],
);

void main() {
  test('首屏：加载第一页、对齐水位、拉用量', () async {
    final api = _FakeApi(
      pages: <LibraryPage>[
        LibraryPage(
          items: <LibraryAsset>[_asset('A'), _asset('B')],
          groups: <DayGroup>[
            const DayGroup(
              day: '2026-11-02',
              count: 2,
              backedUp: 2,
              pending: 0,
            ),
          ],
          totalCount: 2,
          hasMore: true,
          nextCursor: 'cursor-1',
        ),
      ],
    );
    final controller = LibraryController(api: api);

    await controller.loadFirst();

    expect(controller.window.items, hasLength(2));
    expect(controller.window.hasMore, isTrue);
    expect(controller.lastSeq, 100, reason: '首屏应把游标对齐到当前水位');
    expect(api.cursors.first, isNull, reason: '首屏不带游标');
    expect(controller.usage?.usedBytes, 100);
    expect(controller.isLoading, isFalse);
  });

  test('上拉分页：带上游标、去重、到底后不再请求', () async {
    final api = _FakeApi(
      pages: <LibraryPage>[
        LibraryPage(
          items: <LibraryAsset>[_asset('A')],
          groups: <DayGroup>[
            const DayGroup(
              day: '2026-11-02',
              count: 2,
              backedUp: 2,
              pending: 0,
            ),
          ],
          totalCount: 2,
          hasMore: true,
          nextCursor: 'cursor-1',
        ),
        LibraryPage(
          items: <LibraryAsset>[
            _asset('A'),
            _asset('B', day: '2026-11-01'),
          ],
          groups: <DayGroup>[
            const DayGroup(
              day: '2026-11-02',
              count: 2,
              backedUp: 2,
              pending: 0,
            ),
            const DayGroup(
              day: '2026-11-01',
              count: 1,
              backedUp: 1,
              pending: 0,
            ),
          ],
          totalCount: 2,
          hasMore: false,
        ),
      ],
    );
    final controller = LibraryController(api: api);
    await controller.loadFirst();
    await controller.loadMore();

    expect(api.cursors, <String?>[null, 'cursor-1']);
    expect(controller.window.items.map((a) => a.assetId).toList(), <String>[
      'A',
      'B',
    ]);
    expect(controller.window.hasMore, isFalse);

    // 到底之后再滚不产生请求
    await controller.loadMore();
    expect(api.cursors, hasLength(2));
  });

  test('墓碑：删除后同步消失（不重拉整页）', () async {
    final api = _FakeApi(
      pages: <LibraryPage>[
        LibraryPage(
          items: <LibraryAsset>[_asset('A'), _asset('B')],
          groups: <DayGroup>[
            const DayGroup(
              day: '2026-11-02',
              count: 2,
              backedUp: 2,
              pending: 0,
            ),
          ],
          totalCount: 2,
          hasMore: false,
        ),
      ],
      batches: <ChangeBatch>[
        const ChangeBatch(
          changes: <ChangeEntry>[
            ChangeEntry(
              seq: 101,
              entity: 'asset',
              entityId: 'B',
              op: 'delete',
              state: 'purged',
            ),
          ],
          nextSeq: 101,
          hasMore: false,
        ),
      ],
    );
    final controller = LibraryController(api: api);
    await controller.loadFirst();

    final applied = await controller.syncChanges();

    expect(applied, 1);
    expect(controller.window.items.map((a) => a.assetId).toList(), <String>[
      'A',
    ]);
    expect(controller.window.groups.single.count, 1);
    expect(controller.lastSeq, 101);
    expect(api.pageCalls, 1, reason: '墓碑不应触发整页重拉');
  });

  test('待备份翻成已备份：只更新角标，不重拉', () async {
    final api = _FakeApi(
      pages: <LibraryPage>[
        LibraryPage(
          items: <LibraryAsset>[_asset('A', state: 'pending')],
          groups: <DayGroup>[
            const DayGroup(
              day: '2026-11-02',
              count: 1,
              backedUp: 0,
              pending: 1,
            ),
          ],
          totalCount: 1,
          hasMore: false,
        ),
      ],
      batches: <ChangeBatch>[
        const ChangeBatch(
          changes: <ChangeEntry>[
            ChangeEntry(
              seq: 102,
              entity: 'asset',
              entityId: 'A',
              op: 'upsert',
              state: 'active',
              verifyState: 'verified',
            ),
          ],
          nextSeq: 102,
          hasMore: false,
        ),
      ],
    );
    final controller = LibraryController(api: api);
    await controller.loadFirst();
    await controller.syncChanges();

    expect(controller.window.items.single.isBackedUp, isTrue);
    expect(controller.window.groups.single.backedUp, 1);
    expect(api.pageCalls, 1);
  });

  test('窗口里没有的素材出现 upsert：标记需要重拉，并在本轮结束后重载第一页', () async {
    final api = _FakeApi(
      pages: <LibraryPage>[
        LibraryPage(
          items: <LibraryAsset>[_asset('A')],
          groups: <DayGroup>[
            const DayGroup(
              day: '2026-11-02',
              count: 1,
              backedUp: 1,
              pending: 0,
            ),
          ],
          totalCount: 1,
          hasMore: false,
        ),
        LibraryPage(
          items: <LibraryAsset>[_asset('NEW'), _asset('A')],
          groups: <DayGroup>[
            const DayGroup(
              day: '2026-11-02',
              count: 2,
              backedUp: 2,
              pending: 0,
            ),
          ],
          totalCount: 2,
          hasMore: false,
        ),
      ],
      batches: <ChangeBatch>[
        const ChangeBatch(
          changes: <ChangeEntry>[
            ChangeEntry(
              seq: 103,
              entity: 'asset',
              entityId: 'NEW',
              op: 'upsert',
              verifyState: 'verified',
            ),
          ],
          nextSeq: 103,
          hasMore: false,
        ),
      ],
    );
    final controller = LibraryController(api: api);
    await controller.loadFirst();
    await controller.syncChanges();

    expect(api.pageCalls, 2, reason: '未知素材需要重拉第一页补齐');
    expect(controller.window.items.map((a) => a.assetId).toList(), <String>[
      'NEW',
      'A',
    ]);
  });

  test('切换筛选会清空窗口并带上新的筛选参数', () async {
    final api = _FakeApi(
      pages: <LibraryPage>[
        LibraryPage(
          items: <LibraryAsset>[_asset('A')],
          groups: <DayGroup>[
            const DayGroup(
              day: '2026-11-02',
              count: 1,
              backedUp: 1,
              pending: 0,
            ),
          ],
          totalCount: 1,
          hasMore: false,
        ),
        const LibraryPage(
          items: <LibraryAsset>[],
          groups: <DayGroup>[],
          totalCount: 0,
          hasMore: false,
        ),
      ],
    );
    final controller = LibraryController(api: api);
    await controller.loadFirst();

    await controller.applyFilter(
      const LibraryFilter(sources: <String>{'screenshot'}),
    );

    expect(api.filters.last.toQuery()['source'], 'screenshot');
    expect(controller.window.items, isEmpty);
  });
}
