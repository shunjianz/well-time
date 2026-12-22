import 'package:flutter_test/flutter_test.dart';
import 'package:weiweishiguang/core/library/models.dart';
import 'package:weiweishiguang/core/library/window.dart';

/// 造一张测试用素材（默认：photo、已备份、2026-11-02）。
LibraryAsset _asset({
  String assetId = '9H4M2KXQ7T3ZP8VA',
  String takenDay = '2026-11-02',
  String verifyState = 'verified',
}) => LibraryAsset(
  assetId: assetId,
  mediaType: 'photo',
  source: 'camera',
  takenDay: takenDay,
  dedupeTag: 'ab' * 32,
  hashAlg: 'blake3-256-1',
  verifyState: verifyState,
  ciphertextSize: 4194304,
  variants: const <String>['thumb', 'preview'],
  resourceRoles: const <String>['photo'],
);

DayGroup _group(
  String day, {
  int count = 1,
  int backedUp = 1,
  int pending = 0,
}) => DayGroup(day: day, count: count, backedUp: backedUp, pending: pending);

void main() {
  group('LibraryAsset', () {
    test('verify_state 决定「已备份 / 待备份」', () {
      expect(_asset(verifyState: 'verified').isBackedUp, isTrue);
      expect(_asset(verifyState: 'pending').isBackedUp, isFalse);
      // mismatch 也按待备份处理：宁可多留一份本机文件
      expect(_asset(verifyState: 'mismatch').backupState, BackupState.pending);
    });

    test('解析缺 dedupeTag 的素材直接报错（否则永远解不开）', () {
      expect(
        () => LibraryAsset.fromJson(<String, Object?>{
          'assetId': '9H4M2KXQ7T3ZP8VA',
          'takenDay': '2026-11-02',
          'dedupeTag': '',
        }),
        throwsFormatException,
      );
    });
  });

  group('LibraryFilter', () {
    test('空筛选不带查询参数', () {
      expect(const LibraryFilter().toQuery(), isEmpty);
      expect(const LibraryFilter().isActive, isFalse);
    });

    test('多选来源按字典序拼接，保证同条件同 URL', () {
      final filter = const LibraryFilter(
        sources: <String>{'screenshot', 'camera'},
      );
      expect(filter.toQuery()['source'], 'camera,screenshot');
      expect(
        filter,
        const LibraryFilter(sources: <String>{'camera', 'screenshot'}),
      );
    });
  });

  group('LibraryWindow', () {
    test('首屏整页替换但保留本机待备份项', () {
      final window = const LibraryWindow()
          .withPending(const <PendingUpload>[
            PendingUpload(assetId: 'X', variant: 'original'),
          ])
          .replacePage(
            LibraryPage(
              items: <LibraryAsset>[_asset()],
              groups: <DayGroup>[_group('2026-11-02')],
              totalCount: 1,
              hasMore: false,
            ),
          );

      expect(window.items, hasLength(1));
      expect(window.pending, hasLength(1));
      expect(window.isEmpty, isFalse);
      expect(window.backedUpCount, 1);
    });

    test('上拉分页按 assetId 去重，并用服务端计数覆盖同一天', () {
      final first = const LibraryWindow().replacePage(
        LibraryPage(
          items: <LibraryAsset>[_asset(assetId: 'A')],
          groups: <DayGroup>[_group('2026-11-02', count: 5)],
          totalCount: 6,
          hasMore: true,
          nextCursor: 'c1',
        ),
      );
      // 第二页重复带回 'A'（翻页期间有新上传插入），并补上 'B' 与更早的一天
      final merged = first.appendPage(
        LibraryPage(
          items: <LibraryAsset>[
            _asset(assetId: 'A'),
            _asset(assetId: 'B'),
            _asset(assetId: 'C', takenDay: '2026-11-01'),
          ],
          groups: <DayGroup>[
            _group('2026-11-02', count: 5),
            _group('2026-11-01', count: 1),
          ],
          totalCount: 6,
          hasMore: false,
        ),
      );

      expect(merged.items.map((a) => a.assetId).toList(), <String>[
        'A',
        'B',
        'C',
      ]);
      expect(merged.groups.map((g) => g.day).toList(), <String>[
        '2026-11-02',
        '2026-11-01',
      ]);
      expect(merged.groups.first.count, 5);
      expect(merged.hasMore, isFalse);
    });

    test('墓碑把素材摘掉并同步减少所在日的计数', () {
      final window = const LibraryWindow().replacePage(
        LibraryPage(
          items: <LibraryAsset>[
            _asset(assetId: 'A', takenDay: '2026-11-02'),
            _asset(
              assetId: 'B',
              takenDay: '2026-11-02',
              verifyState: 'pending',
            ),
          ],
          groups: <DayGroup>[
            _group('2026-11-02', count: 2, backedUp: 1, pending: 1),
          ],
          totalCount: 2,
          hasMore: false,
        ),
      );

      final after = window.withoutAsset('B');
      expect(after.items.map((a) => a.assetId).toList(), <String>['A']);
      expect(after.totalCount, 1);
      expect(after.groups.single.count, 1);
      expect(after.groups.single.pending, 0);

      // 再删最后一张：分桶随之消失
      final empty = after.withoutAsset('A');
      expect(empty.items, isEmpty);
      expect(empty.groups, isEmpty);
      expect(empty.totalCount, 0);
      // 不存在的素材是空操作
      expect(identical(empty.withoutAsset('ZZZ'), empty), isTrue);
    });

    test('复核通过后角标翻成已备份，日分桶同步', () {
      final window = const LibraryWindow().replacePage(
        LibraryPage(
          items: <LibraryAsset>[_asset(assetId: 'A', verifyState: 'pending')],
          groups: <DayGroup>[
            _group('2026-11-02', count: 1, backedUp: 0, pending: 1),
          ],
          totalCount: 1,
          hasMore: false,
        ),
      );

      final after = window.withVerifyState(
        'A',
        'verified',
        verifiedAt: '2026-11-06T09:00:00Z',
      );
      expect(after.items.single.isBackedUp, isTrue);
      expect(after.items.single.verifiedAt, '2026-11-06T09:00:00Z');
      expect(after.groups.single.backedUp, 1);
      expect(after.groups.single.pending, 0);

      // 状态没变时返回同一个实例，避免无谓重绘
      expect(identical(after.withVerifyState('A', 'verified'), after), isTrue);
    });
  });
}
