import 'package:flutter_test/flutter_test.dart';
import 'package:weiweishiguang/core/upload/upload_queue.dart';

/// 构造一条测试用上传记录（默认：photo 原图、已加密、单 PUT）。
UploadRecord _record({
  String assetId = '9H4M2KXQ7T3ZP8VA',
  String variant = 'original',
  String resourceRole = 'photo',
  int bytes = 1024,
  String mode = UploadRecord.modeSingle,
  int partsTotal = 1,
  UploadState state = UploadState.encrypted,
}) =>
    UploadRecord(
      assetId: assetId,
      variant: variant,
      resourceRole: resourceRole,
      bytes: bytes,
      mode: mode,
      partsTotal: partsTotal,
      state: state,
    );

/// 固定返回值的加密门（§5.1.1）。
class _FixedGate implements EncryptionGate {
  _FixedGate(this.value);

  final bool value;

  @override
  Future<bool> canEncryptNow() async => value;
}

void main() {
  late InMemoryUploadRecordStore store;
  late UploadQueue queue;

  setUp(() {
    store = InMemoryUploadRecordStore();
    queue = UploadQueue(store: store);
  });

  group('入队与取批', () {
    test('同一项不会被两次取批重复取走', () async {
      await queue.enqueue(_record(assetId: 'A'));
      await queue.enqueue(_record(assetId: 'B'));

      final first = await queue.nextBatch(1);
      expect(first.length, 1);
      expect(first.single.state, UploadState.uploading);

      final second = await queue.nextBatch(10);
      expect(second.length, 1);
      expect(second.single.assetId, isNot(first.single.assetId));

      expect(await queue.nextBatch(10), isEmpty);
      expect(await queue.nextBatch(0), isEmpty);
    });

    test('waitingUnlock 的项永远不参与上传', () async {
      await queue.enqueue(_record(assetId: 'W', state: UploadState.waitingUnlock));
      await queue.enqueue(_record(assetId: 'E'));

      final batch = await queue.nextBatch(10);
      expect(batch.map((r) => r.assetId).toList(), ['E']);
      expect((await store.load()).length, 2, reason: '等待解锁的项仍在队列里，只是不传');
    });

    test('done 的项不参与取批，重复入队保持幂等', () async {
      final record = await queue.enqueue(_record(assetId: 'A'));
      await queue.markDone(record);
      expect(await queue.nextBatch(10), isEmpty);

      final again = await queue.enqueue(_record(assetId: 'A'));
      expect(again.state, UploadState.done);
      expect((await store.load()).length, 1, reason: '同 key 不应新增记录');
    });

    test('加密门未开时，声称已加密的项降级为等待解锁', () async {
      final gated = UploadQueue(store: store, gate: _FixedGate(false));
      final record = await gated.enqueue(_record(assetId: 'A'));

      expect(record.state, UploadState.waitingUnlock);
      expect(await gated.nextBatch(10), isEmpty);
    });

    test('加密门打开时按密文正常入队', () async {
      final gated = UploadQueue(store: store, gate: _FixedGate(true));
      final record = await gated.enqueue(_record(assetId: 'A'));

      expect(record.state, UploadState.encrypted);
      expect((await gated.nextBatch(10)).length, 1);
    });

    test('队列深度只统计未完成项', () async {
      final shallow = UploadQueue(store: store, depth: 2);
      final first = await shallow.enqueue(_record(assetId: 'A'));
      await shallow.enqueue(_record(assetId: 'B'));

      await expectLater(shallow.enqueue(_record(assetId: 'C')), throwsStateError);

      await shallow.markDone(first);
      final added = await shallow.enqueue(_record(assetId: 'C'));
      expect(added.assetId, 'C');
      expect((await store.load()).length, 3, reason: 'done 项保留给 UI 但不占队列容量');
    });

    test('进程重启后磁盘上的 uploading 视为可续传', () async {
      await store.save([_record(assetId: 'A', state: UploadState.uploading)]);

      final restarted = UploadQueue(store: store);
      final batch = await restarted.nextBatch(10);
      expect(batch.length, 1);
      expect(batch.single.assetId, 'A');
    });
  });

  group('分片进度与完成', () {
    test('markPartDone 记录分片号与 etag 并落盘', () async {
      final record = await queue.enqueue(
        _record(assetId: 'A', mode: UploadRecord.modeMultipart, partsTotal: 2),
      );
      await queue.markPartDone(record, partNumber: 1, etag: 'etag-1');
      await queue.markPartDone(record, partNumber: 2, etag: 'etag-2');

      final persisted = (await store.load()).single;
      final parts = persisted.completedParts.toList()..sort();
      expect(parts, [1, 2]);
      expect(persisted.partEtags, {1: 'etag-1', 2: 'etag-2'});
      expect(persisted.completedCount, 2);
    });

    test('markDone 清掉失败痕迹', () async {
      final record = await queue.enqueue(_record(assetId: 'A'));
      await queue.markFailed(record, '网络中断');
      await queue.markDone(record);

      final persisted = (await store.load()).single;
      expect(persisted.state, UploadState.done);
      expect(persisted.lastError, isNull);
      expect(persisted.nextAttemptAt, isNull);
      expect(persisted.attempts, 1, reason: 'attempts 是累计量，成功不清零');
    });
  });

  group('断点续传合并（§5.2）', () {
    test('合并服务端 uploadId 与已完成分片，避免重传', () async {
      final local = await queue.enqueue(
        _record(assetId: 'A', mode: UploadRecord.modeMultipart, partsTotal: 4),
      );
      await queue.markPartDone(local, partNumber: 1, etag: 'etag-1');

      final session = UploadRecord(
        assetId: 'A',
        variant: 'original',
        resourceRole: 'photo',
        bytes: 1024,
        uploadId: 'up-123',
        mode: UploadRecord.modeMultipart,
        partsTotal: 4,
        completedParts: {1, 2},
        partEtags: {1: 'etag-1-server', 2: 'etag-2'},
        state: UploadState.uploading,
      );
      await queue.resumeFrom([session]);

      final persisted = (await store.load()).single;
      expect((await store.load()).length, 1, reason: '合并不新增记录');
      expect(persisted.uploadId, 'up-123');
      expect(persisted.partsTotal, 4);
      final parts = persisted.completedParts.toList()..sort();
      expect(parts, [1, 2]);
      expect(persisted.partEtags[1], 'etag-1-server', reason: '冲突以服务端为准');
      expect(persisted.partEtags[2], 'etag-2');
      expect(persisted.state, UploadState.encrypted, reason: '合并后可继续上传');

      final batch = await queue.nextBatch(10);
      expect(batch.single.completedCount, 2, reason: '已传分片不再重传');
    });

    test('服务端有本地没有的素材时直接忽略', () async {
      await queue.resumeFrom([
        UploadRecord(
          assetId: 'OTHER',
          variant: 'thumb',
          resourceRole: 'photo',
          bytes: 10,
          uploadId: 'up-x',
          state: UploadState.uploading,
        ),
      ]);
      expect(await store.load(), isEmpty);
    });

    test('waitingUnlock 不会因为服务端会话而被误提升', () async {
      final local = await queue.enqueue(_record(assetId: 'A', state: UploadState.waitingUnlock));
      expect(local.state, UploadState.waitingUnlock);

      await queue.resumeFrom([
        UploadRecord(
          assetId: 'A',
          variant: 'original',
          resourceRole: 'photo',
          bytes: 1024,
          uploadId: 'up-9',
          state: UploadState.uploading,
        ),
      ]);

      final persisted = (await store.load()).single;
      expect(persisted.uploadId, 'up-9');
      expect(persisted.state, UploadState.waitingUnlock, reason: '缺的是本机密文，不是会话');
      expect(await queue.nextBatch(10), isEmpty);
    });
  });

  group('失败与指数退避（§5.3）', () {
    test('退避间隔 1s→2s→4s…上限 5 分钟', () {
      expect(UploadQueue.backoffFor(1), const Duration(seconds: 1));
      expect(UploadQueue.backoffFor(2), const Duration(seconds: 2));
      expect(UploadQueue.backoffFor(3), const Duration(seconds: 4));
      expect(UploadQueue.backoffFor(9), const Duration(seconds: 256));
      expect(UploadQueue.backoffFor(10), UploadQueue.maxBackoff);
      expect(UploadQueue.backoffFor(100), UploadQueue.maxBackoff);
      expect(UploadQueue.backoffFor(0), const Duration(seconds: 1));
    });

    test('markFailed 累加 attempts 并在到期前挡住取批', () async {
      final record = await queue.enqueue(_record(assetId: 'A'));
      await queue.nextBatch(10);
      await queue.markFailed(record, '网络中断');

      expect(record.attempts, 1);
      expect(record.state, UploadState.failed);
      expect(record.lastError, '网络中断');
      expect(record.nextAttemptAt, isNotNull);
      expect(record.nextAttemptAt!.isAfter(DateTime.now().toUtc()), isTrue);
      expect(await queue.nextBatch(10), isEmpty, reason: '退避期内的 failed 项不可取');

      // 把退避时间拨到过去，模拟到期后继续重试。
      record.nextAttemptAt = DateTime.now().toUtc().subtract(const Duration(seconds: 1));
      expect((await queue.nextBatch(10)).length, 1);

      await queue.markFailed(record, '再次失败');
      expect(record.attempts, 2);
      final span = record.nextAttemptAt!.difference(DateTime.now().toUtc());
      expect(span.inMilliseconds, greaterThan(0));
      expect(span.inMilliseconds, lessThanOrEqualTo(2000));
    });
  });

  group('持久化', () {
    test('toJson / fromJson 往返无损', () {
      final record = UploadRecord(
        assetId: 'A',
        variant: 'thumb',
        resourceRole: 'live_video',
        bytes: 123456,
        uploadId: 'up-9',
        mode: UploadRecord.modeMultipart,
        partsTotal: 3,
        completedParts: {1, 3},
        partEtags: {1: 'e1', 3: 'e3'},
        state: UploadState.failed,
        attempts: 2,
        lastError: '超时',
        nextAttemptAt: DateTime.utc(2026, 12, 22, 10, 30, 15, 123, 456),
      );

      final restored = UploadRecord.fromJson(record.toJson());
      expect(restored.toJson(), record.toJson());
      expect(restored.nextAttemptAt, record.nextAttemptAt);
      expect(restored.key, 'A|thumb|live_video');
      expect(restored.state, UploadState.failed);
    });

    test('一个素材的多个原始资源互不覆盖', () async {
      await queue.enqueue(_record(assetId: 'A', resourceRole: 'photo'));
      await queue.enqueue(_record(assetId: 'A', resourceRole: 'live_video'));

      final records = await store.load();
      expect(records.length, 2);
      expect(records.map((r) => r.key).toSet().length, 2);
    });

    test('未知状态名的存档必须报错', () {
      final json = _record(assetId: 'A').toJson()..['state'] = 'zombie';
      expect(() => UploadRecord.fromJson(json), throwsFormatException);
    });
  });
}
