/// 上传队列（ARCHITECTURE §5.1、§5.1.1、§5.2、§5.3）。
///
/// 队列只认识「已经加密好的密文文件」，**不持有任何密钥**：整理（加密）只在前台做，
/// 传输阶段可以后台继续且不需要 `LK`（§5.1.1 两阶段语义）。因此本文件是纯 Dart，
/// 不依赖 Flutter，状态机必须能从磁盘恢复（§5.2：进程被杀/重启后按记录续传）。
library;

/// 上传项状态。
enum UploadState {
  /// 密文已落盘，可以上传。
  encrypted,

  /// 还没有密文（需要 `LK` 在前台加密），**不参与上传**，UI 显示「等待解锁后继续」（§5.1.1）。
  waitingUnlock,

  /// 正在上传。进程被杀后重启时会重新视为 [encrypted]，否则这些项永远取不出来。
  uploading,

  /// 已完成（密文文件在上传成功后立即删除，记录保留给 UI 展示）。
  done,

  /// 失败待重试，`nextAttemptAt` 之前不参与上传（§5.3 指数退避 1s→2s→4s…上限 5min）。
  failed,
}

/// 单条上传记录：本地状态机的持久化单元（§5.2 的 `(assetId, variant, uploadId, 已完成分片号, etag)`）。
class UploadRecord {
  UploadRecord({
    required this.assetId,
    required this.variant,
    required this.resourceRole,
    required this.bytes,
    this.uploadId = '',
    this.mode = modeSingle,
    this.partsTotal = 1,
    Set<int>? completedParts,
    Map<int, String>? partEtags,
    this.state = UploadState.encrypted,
    this.attempts = 0,
    this.lastError,
    this.nextAttemptAt,
  })  : completedParts = completedParts ?? <int>{},
        partEtags = partEtags ?? <int, String>{};

  /// 小文件一律单 PUT（§5.5：< 1 MB 不走 multipart）。
  static const String modeSingle = 'single';

  /// 大文件走 S3 分片上传（§5.2，分片 ≥5 MB，末片除外）。
  static const String modeMultipart = 'multipart';

  /// 客户端生成的素材 ID（§7.1），幂等重放依赖它（§5.2）。
  final String assetId;

  /// 变体名：thumb / preview / original / video_poster（§4.4）。
  final String variant;

  /// 原始资源角色：photo / live_video / raw / adjustment / depth / other（P0-6）。
  final String resourceRole;

  /// 密文总字节数（服务端 HEAD 校验大小用，§5.1 ⑥）。
  int bytes;

  /// 服务端签发的 `uploadId`；空串表示还没申请会话。保留 24 小时（§5.2）。
  String uploadId;

  /// 单 PUT 还是分片上传，取值 [modeSingle] / [modeMultipart]。
  String mode;

  /// 分片总数（单 PUT 时为 1）。
  int partsTotal;

  /// 已完成的分片号（从 1 开始，与 `complete` 的 `parts[].n` 一致）。
  final Set<int> completedParts;

  /// 已完成分片的 etag，`complete` 时要原样回传（§5.1 ⑥）。
  final Map<int, String> partEtags;

  /// 当前状态。
  UploadState state;

  /// 失败次数，驱动指数退避。
  int attempts;

  /// 最近一次失败原因，只用于 UI 与日志，**不得包含密钥材料**。
  String? lastError;

  /// 退避到期时间（UTC）；在此之前该记录不参与上传。
  DateTime? nextAttemptAt;

  /// 本地唯一键：一个素材可含多个原始资源（P0-6），所以必须带 `resourceRole`，
  /// 否则同一素材的 photo 与 live_video 会互相覆盖。
  String get key => '$assetId|$variant|$resourceRole';

  /// 已完成分片数，用于进度展示。
  int get completedCount => completedParts.length;

  /// 把服务端会话（`uploadId` / 已完成分片）合并进本地记录，避免重传（§5.2）。
  ///
  /// 冲突时以服务端为准：对象存储里到底有哪些分片，只有服务端说了算。
  /// `waitingUnlock` 的项不做状态提升——它缺的是本机密文，不是服务端会话。
  void mergeFrom(UploadRecord session) {
    if (session.uploadId.isNotEmpty) uploadId = session.uploadId;
    if (session.mode.isNotEmpty) mode = session.mode;
    if (session.partsTotal > 0) partsTotal = session.partsTotal;
    if (session.bytes > 0) bytes = session.bytes;
    completedParts.addAll(session.completedParts);
    partEtags.addAll(session.partEtags);

    if (session.state == UploadState.done) {
      state = UploadState.done;
    } else if (state == UploadState.uploading || state == UploadState.failed) {
      // 已有可用会话：回到「可继续上传」，并清掉上一次的退避。
      state = UploadState.encrypted;
      lastError = null;
      nextAttemptAt = null;
    }
  }

  /// 序列化：字段一一对应，[fromJson] 可无损还原（含退避时间，用 UTC 微秒整数存）。
  Map<String, dynamic> toJson() {
    final parts = completedParts.toList(growable: false)..sort();
    return <String, dynamic>{
      'assetId': assetId,
      'variant': variant,
      'resourceRole': resourceRole,
      'bytes': bytes,
      'uploadId': uploadId,
      'mode': mode,
      'partsTotal': partsTotal,
      'completedParts': parts,
      'partEtags': partEtags.map((k, v) => MapEntry(k.toString(), v)),
      'state': state.name,
      'attempts': attempts,
      'lastError': lastError,
      'nextAttemptAt': nextAttemptAt?.toUtc().microsecondsSinceEpoch,
    };
  }

  factory UploadRecord.fromJson(Map<String, dynamic> json) {
    final stateName = json['state'] as String;
    final state = UploadState.values.firstWhere(
      (s) => s.name == stateName,
      orElse: () => throw FormatException('未知的上传状态: $stateName'),
    );
    final nextMicros = json['nextAttemptAt'] as int?;
    return UploadRecord(
      assetId: json['assetId'] as String,
      variant: json['variant'] as String,
      resourceRole: json['resourceRole'] as String,
      bytes: json['bytes'] as int,
      uploadId: json['uploadId'] as String? ?? '',
      mode: json['mode'] as String? ?? modeSingle,
      partsTotal: json['partsTotal'] as int? ?? 1,
      completedParts: (json['completedParts'] as List<dynamic>? ?? const <dynamic>[])
          .map((e) => e as int)
          .toSet(),
      partEtags: (json['partEtags'] as Map<String, dynamic>? ?? const <String, dynamic>{})
          .map((k, v) => MapEntry(int.parse(k), v as String)),
      state: state,
      attempts: json['attempts'] as int? ?? 0,
      lastError: json['lastError'] as String?,
      nextAttemptAt: nextMicros == null
          ? null
          : DateTime.fromMicrosecondsSinceEpoch(nextMicros, isUtc: true),
    );
  }

  @override
  String toString() => 'UploadRecord($key, ${state.name}, $completedCount/$partsTotal)';
}

/// 队列的持久化接口：实现方（SQLite、文件、内存）只需保证 `save` 后 `load` 拿到同样内容。
abstract class UploadRecordStore {
  Future<List<UploadRecord>> load();

  Future<void> save(List<UploadRecord> records);
}

/// 内存实现，供单元测试与首帧前的临时状态使用。
class InMemoryUploadRecordStore implements UploadRecordStore {
  InMemoryUploadRecordStore([List<UploadRecord> initial = const <UploadRecord>[]])
      : _records = List<UploadRecord>.of(initial);

  List<UploadRecord> _records;

  @override
  Future<List<UploadRecord>> load() async => List<UploadRecord>.of(_records);

  @override
  Future<void> save(List<UploadRecord> records) async {
    _records = List<UploadRecord>.of(records);
  }
}

/// 加密门（§5.1.1）：「进后台即停加密、只续传已加密队列」。
///
/// 只有「前台，或充电 + 空闲且 App 在前台」时才允许加密；锁屏/切后台时
/// `canEncryptNow()` 返回 false，栈里**没有密文**的项应置为 [UploadState.waitingUnlock]，
/// 上传中心把它显示成「等待解锁后继续」，**不显示「上传中」**（避免用户以为在传）。
abstract class EncryptionGate {
  Future<bool> canEncryptNow();
}

/// 上传队列状态机。
///
/// 深度默认 500 项（§5.1.1-2），超出后拒绝新入队、靠前台会话继续；只统计未完成项，
/// [UploadState.done] 的记录保留给 UI 但不占队列容量。
class UploadQueue {
  UploadQueue({
    required this.store,
    this.depth = 500,
    this.gate,
  });

  /// 队列深度上限（只统计未完成项）。
  final int depth;

  /// 持久化实现；进程重启后状态从这里恢复（§5.2）。
  final UploadRecordStore store;

  /// 加密门；为空表示不做门控（例如由调用方自行决定初始状态）。
  final EncryptionGate? gate;

  /// 退避上限：5 分钟（§5.3）。
  static const Duration maxBackoff = Duration(minutes: 5);

  final List<UploadRecord> _records = <UploadRecord>[];
  Future<void>? _loading;

  /// 首次访问时从磁盘恢复一次；磁盘上的 [UploadState.uploading] 已经没有活的传输任务，
  /// 重新视为「密文可传」（§5.2 要求重启后按记录续传，而不是丢掉这些项）。
  Future<void> _ensureLoaded() => _loading ??= _load();

  Future<void> _load() async {
    final loaded = await store.load();
    _records
      ..clear()
      ..addAll(loaded);
    for (final record in _records) {
      if (record.state == UploadState.uploading) {
        record.state = UploadState.encrypted;
      }
    }
  }

  /// 当前队列（按入队顺序），供 UI 展示。
  Future<List<UploadRecord>> records() async {
    await _ensureLoaded();
    return List<UploadRecord>.of(_records);
  }

  /// 入队。重复入队（`key` 相同）是幂等的：保留已有进度并返回已有记录。
  ///
  /// 若 [gate] 判定此刻不能加密，则把「声称已加密」的项降级为 [UploadState.waitingUnlock]：
  /// 队列里没有密文的项不得进入上传（§5.1.1）。
  Future<UploadRecord> enqueue(UploadRecord record) async {
    await _ensureLoaded();
    final existing = _find(record.key);
    if (existing != null) return existing;

    if (record.state == UploadState.encrypted && gate != null) {
      final canEncrypt = await gate!.canEncryptNow();
      if (!canEncrypt) {
        record.state = UploadState.waitingUnlock;
      }
    }

    if (_outstanding >= depth) {
      throw StateError('加密队列已满（上限 $depth 项），请等已加密的传完再继续');
    }
    _records.add(record);
    await _persist();
    return record;
  }

  /// 取最多 [max] 条可上传项，并把它们置为 [UploadState.uploading]。
  ///
  /// 可取的条件：
  /// - [UploadState.encrypted]；
  /// - [UploadState.failed] 且退避已到期（`nextAttemptAt` 为空或已过去）；
  /// - [UploadState.waitingUnlock] 永不参与（没有密文）；
  /// - [UploadState.done] 永不参与。
  ///
  /// 取出即置 [UploadState.uploading]，因此同一项不会被两个调用重复取走。
  Future<List<UploadRecord>> nextBatch(int max) async {
    await _ensureLoaded();
    if (max <= 0) return <UploadRecord>[];

    final now = DateTime.now().toUtc();
    final batch = <UploadRecord>[];
    for (final record in _records) {
      if (batch.length >= max) break;
      if (!_isUploadable(record, now)) continue;
      record.state = UploadState.uploading;
      batch.add(record);
    }
    if (batch.isNotEmpty) await _persist();
    return batch;
  }

  /// 记下一片完成（分片号从 1 开始），etag 留着给 `complete` 用（§5.1 ⑥）。
  Future<void> markPartDone(
    UploadRecord record, {
    required int partNumber,
    required String etag,
  }) async {
    await _ensureLoaded();
    final target = _require(record);
    target.completedParts.add(partNumber);
    target.partEtags[partNumber] = etag;
    target.state = UploadState.uploading;
    target.lastError = null;
    target.nextAttemptAt = null;
    await _persist();
  }

  /// 标记完成。密文本体由调用方在上传成功后立即删除（§5.1.1-2），记录本身保留。
  Future<void> markDone(UploadRecord record) async {
    await _ensureLoaded();
    final target = _require(record);
    target.state = UploadState.done;
    target.lastError = null;
    target.nextAttemptAt = null;
    await _persist();
  }

  /// 标记失败：`attempts + 1` 并按指数退避算出 `nextAttemptAt`（§5.3，上限 5 分钟）。
  Future<void> markFailed(UploadRecord record, String error) async {
    await _ensureLoaded();
    final target = _require(record);
    target.attempts += 1;
    target.state = UploadState.failed;
    target.lastError = error;
    target.nextAttemptAt = DateTime.now().toUtc().add(backoffFor(target.attempts));
    await _persist();
  }

  /// 合入服务端返回的会话（例如重启后 `GET /v1/uploads` 的结果），避免重传已完成分片。
  ///
  /// 本地没有对应素材（`key` 不匹配，例如别的设备上传的）的会话直接忽略；
  /// 这里不新建记录——素材该不该备份由扫描/加密环节决定，不由服务端列表决定。
  Future<void> resumeFrom(List<UploadRecord> serverSessions) async {
    await _ensureLoaded();
    var merged = false;
    for (final session in serverSessions) {
      final local = _find(session.key);
      if (local == null) continue;
      local.mergeFrom(session);
      merged = true;
    }
    if (merged) await _persist();
  }

  /// 第 `attempts` 次失败后的等待时长：1s → 2s → 4s … 上限 [maxBackoff]。
  static Duration backoffFor(int attempts) {
    // 位移上限钳到 16 位：attempts 异常大时也不会溢出，且远早于 5 分钟就封顶。
    final raw = attempts - 1;
    final shift = raw < 0 ? 0 : (raw > 16 ? 16 : raw);
    final seconds = 1 << shift;
    return seconds >= maxBackoff.inSeconds ? maxBackoff : Duration(seconds: seconds);
  }

  bool _isUploadable(UploadRecord record, DateTime now) {
    switch (record.state) {
      case UploadState.encrypted:
        return true;
      case UploadState.failed:
        final due = record.nextAttemptAt;
        return due == null || !due.isAfter(now);
      case UploadState.waitingUnlock:
      case UploadState.uploading:
      case UploadState.done:
        return false;
    }
  }

  int get _outstanding => _records.where((r) => r.state != UploadState.done).length;

  UploadRecord? _find(String key) {
    for (final record in _records) {
      if (record.key == key) return record;
    }
    return null;
  }

  /// 按 `key` 把传入的（可能已过期的）记录映射回队列里的同一条记录。
  UploadRecord _require(UploadRecord record) {
    final target = _find(record.key);
    if (target == null) {
      throw StateError('上传队列中不存在该记录: ${record.key}');
    }
    return target;
  }

  Future<void> _persist() => store.save(List<UploadRecord>.of(_records));
}
