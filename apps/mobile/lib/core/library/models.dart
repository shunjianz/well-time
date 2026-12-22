/// 云图库读侧的模型（ARCHITECTURE §7.3 #42 / #13 / #14 / #16）。
///
/// 这些类型是**纯 Dart**：不认识 Flutter，也不做任何密码学，只负责把服务端 JSON
/// 变成界面能直接用的数据。下载解密在 `core/download`，密钥与容器在 `core/crypto`。
library;

/// 一张素材的备份状态。界面文案固定为「已备份 / 待备份」（§8.0.2）。
///
/// 判定只来自服务端的 `verify_state`：**worker 复核通过才算已备份**，
/// 这也是"能不能删本机文件"的唯一准入口径（§8.15.3）。
enum BackupState {
  /// 服务端已校验通过（`verify_state = verified`）。
  backedUp,

  /// 已入账但尚未复核（`pending`）或复核不一致（`mismatch`）——都按待备份展示。
  pending,
}

/// 云图库里的一张素材（宫格的一格）。
class LibraryAsset {
  const LibraryAsset({
    required this.assetId,
    required this.mediaType,
    required this.source,
    required this.takenDay,
    required this.dedupeTag,
    required this.hashAlg,
    required this.verifyState,
    required this.ciphertextSize,
    required this.variants,
    required this.resourceRoles,
    this.deviceId,
    this.takenAt,
    this.verifiedAt,
    this.width,
    this.height,
    this.durationMs,
    this.isFavorite = false,
  });

  /// 客户端生成的素材 ID（§7.1），也是本地索引的主键。
  final String assetId;

  /// `photo` / `video`。
  final String mediaType;

  /// `camera` / `screenshot` / `imported` / `other`。
  final String source;

  /// 拍摄地当天（`YYYY-MM-DD`），按上传时的时区偏移快照算好，客户端不再自己换时区。
  final String takenDay;

  /// 素材稳定标识（32 字节十六进制）：`FK` 由 `(LK, dedupeTag)` 派生，
  /// 换机/重装/本地清理后靠它重算钥匙（P0-1、ADR-44）。
  final String dedupeTag;

  /// 哈希算法版本，当前恒为 `blake3-256-1`（R34：不回退）。
  final String hashAlg;

  /// `pending` / `verified` / `mismatch`。
  final String verifyState;

  /// 该素材全部密文对象的字节数合计（配额口径）。
  final int ciphertextSize;

  /// 已存在的派生变体（`thumb` / `preview` / `video_poster`）。
  final List<String> variants;

  /// 已存在的原始资源角色（Live Photo 会是 `photo` + `live_video`）。
  final List<String> resourceRoles;

  /// 拍摄/导入设备的本机安装标识（§6.6，不是硬件序列号）。
  final String? deviceId;

  /// 拍摄时间（UTC ISO-8601）；没有 EXIF 时为空。
  final String? takenAt;

  /// 服务端复核通过时间。
  final String? verifiedAt;

  final int? width;
  final int? height;
  final int? durationMs;

  /// 收藏：跨设备一致的「永不建议清理」标记（§8.15.4）。
  final bool isFavorite;

  /// 界面口径的备份状态。
  BackupState get backupState =>
      verifyState == 'verified' ? BackupState.backedUp : BackupState.pending;

  /// 是否已备份（供 `if` 直接使用）。
  bool get isBackedUp => backupState == BackupState.backedUp;

  /// 是否视频（宫格角标与时长展示用）。
  bool get isVideo => mediaType == 'video';

  /// 原始资源是否齐全（缺了就没法下载回原图）。
  bool get hasOriginal => resourceRoles.isNotEmpty;

  /// 合并服务端最新状态（增量同步时只更新易变字段，不重建整行）。
  LibraryAsset withVerifyState(String state, {String? verifiedAt}) =>
      LibraryAsset(
        assetId: assetId,
        mediaType: mediaType,
        source: source,
        takenDay: takenDay,
        dedupeTag: dedupeTag,
        hashAlg: hashAlg,
        verifyState: state,
        ciphertextSize: ciphertextSize,
        variants: variants,
        resourceRoles: resourceRoles,
        deviceId: deviceId,
        takenAt: takenAt,
        verifiedAt: verifiedAt ?? this.verifiedAt,
        width: width,
        height: height,
        durationMs: durationMs,
        isFavorite: isFavorite,
      );

  /// 解析服务端返回；缺关键字段直接抛 [FormatException]，不做静默默认值。
  factory LibraryAsset.fromJson(Map<String, Object?> json) {
    final assetId = _string(json, 'assetId');
    final dedupeTag = _string(json, 'dedupeTag');
    if (assetId.isEmpty) throw const FormatException('素材缺少 assetId');
    if (dedupeTag.isEmpty) {
      throw FormatException('素材 $assetId 缺少 dedupeTag，无法派生 FK');
    }
    return LibraryAsset(
      assetId: assetId,
      mediaType: _string(json, 'mediaType', fallback: 'photo'),
      source: _string(json, 'source', fallback: 'camera'),
      takenDay: _string(json, 'takenDay'),
      dedupeTag: dedupeTag,
      hashAlg: _string(json, 'hashAlg', fallback: 'blake3-256-1'),
      verifyState: _string(json, 'verifyState', fallback: 'pending'),
      ciphertextSize: _int(json, 'ciphertextSize') ?? 0,
      variants: _stringList(json, 'variants'),
      resourceRoles: _stringList(json, 'resourceRoles'),
      deviceId: _nullableString(json, 'deviceId'),
      takenAt: _nullableString(json, 'takenAt'),
      verifiedAt: _nullableString(json, 'verifiedAt'),
      width: _int(json, 'width'),
      height: _int(json, 'height'),
      durationMs: _int(json, 'durationMs'),
      isFavorite: json['isFavorite'] == true,
    );
  }
}

/// 一个日分桶（粘性日期头 + 每桶计数，§8.0.2）。
class DayGroup {
  const DayGroup({
    required this.day,
    required this.count,
    required this.backedUp,
    required this.pending,
  });

  /// `YYYY-MM-DD`。
  final String day;

  /// 该日**筛选后**的总张数（含尚未加载的页），不是本页条数。
  final int count;

  /// 其中已备份的张数。
  final int backedUp;

  /// 其中待备份的张数。
  final int pending;

  factory DayGroup.fromJson(Map<String, Object?> json) => DayGroup(
    day: _string(json, 'day'),
    count: _int(json, 'count') ?? 0,
    backedUp: _int(json, 'backedUp') ?? 0,
    pending: _int(json, 'pending') ?? 0,
  );

  DayGroup copyWith({int? count, int? backedUp, int? pending}) => DayGroup(
    day: day,
    count: count ?? this.count,
    backedUp: backedUp ?? this.backedUp,
    pending: pending ?? this.pending,
  );
}

/// 宫格的一页。
class LibraryPage {
  const LibraryPage({
    required this.items,
    required this.groups,
    required this.totalCount,
    required this.hasMore,
    this.nextCursor,
  });

  final List<LibraryAsset> items;
  final List<DayGroup> groups;

  /// 当前筛选条件下的总张数。
  final int totalCount;

  final bool hasMore;

  /// 下一页游标；`hasMore = false` 时为空。
  final String? nextCursor;

  factory LibraryPage.fromJson(Map<String, Object?> json) {
    final rawItems = json['items'];
    final items = <LibraryAsset>[];
    if (rawItems is List) {
      for (final raw in rawItems) {
        if (raw is Map<String, Object?>) items.add(LibraryAsset.fromJson(raw));
      }
    }
    final rawGroups = json['groups'];
    final groups = <DayGroup>[];
    if (rawGroups is List) {
      for (final raw in rawGroups) {
        if (raw is Map<String, Object?>) groups.add(DayGroup.fromJson(raw));
      }
    }
    return LibraryPage(
      items: items,
      groups: groups,
      totalCount: _int(json, 'totalCount') ?? items.length,
      hasMore: json['hasMore'] == true,
      nextCursor: _nullableString(json, 'nextCursor'),
    );
  }
}

/// 筛选条件：来源（多选）+ 设备（单选）。空集合表示"不过滤"。
class LibraryFilter {
  const LibraryFilter({this.sources = const <String>{}, this.deviceId});

  final Set<String> sources;
  final String? deviceId;

  /// 有任何一项生效。
  bool get isActive =>
      sources.isNotEmpty || (deviceId != null && deviceId!.isNotEmpty);

  /// 结果条数的展示文案（筛选页底部按钮用）。
  String describeCount(int count) => '查看 $count 张';

  LibraryFilter withSources(Set<String> next) =>
      LibraryFilter(sources: next, deviceId: deviceId);

  LibraryFilter withDevice(String? next) =>
      LibraryFilter(sources: sources, deviceId: next);

  LibraryFilter cleared() => const LibraryFilter();

  /// 拼进查询串；空值一律不带，避免把"不过滤"发成"筛选空值"。
  Map<String, String> toQuery() => <String, String>{
    if (sources.isNotEmpty) 'source': (sources.toList()..sort()).join(','),
    if (deviceId != null && deviceId!.isNotEmpty) 'deviceId': deviceId!,
  };

  @override
  bool operator ==(Object other) =>
      other is LibraryFilter &&
      other.sources.length == sources.length &&
      other.sources.containsAll(sources) &&
      other.deviceId == deviceId;

  @override
  int get hashCode => Object.hash(Object.hashAllUnordered(sources), deviceId);
}

/// 本机还没传完的一张（「待备份」的来源）。
class PendingUpload {
  const PendingUpload({
    required this.assetId,
    required this.variant,
    this.progress = 0,
    this.waitingUnlock = false,
  });

  final String assetId;
  final String variant;

  /// 0..1 的上传进度。
  final double progress;

  /// 需要解锁才能继续加密（§5.1.1：切后台即停加密）。
  final bool waitingUnlock;

  /// 界面文案：等待解锁的项**不显示「上传中」**，避免用户以为在传。
  String get label => waitingUnlock ? '等待解锁' : '待备份';
}

/// 请求一个槽位的签名地址。
class SlotRequest {
  const SlotRequest({
    required this.assetId,
    this.resourceRole = 'photo',
    this.variant = 'thumb',
  });

  final String assetId;
  final String resourceRole;
  final String variant;

  Map<String, Object?> toJson() => <String, Object?>{
    'assetId': assetId,
    'resourceRole': resourceRole,
    'variant': variant,
  };
}

/// 一个已签名的可下载对象。
class SignedSlot {
  const SignedSlot({
    required this.assetId,
    required this.resourceRole,
    required this.variant,
    required this.url,
    required this.ciphertextSize,
    required this.ciphertextSha256,
    required this.header,
    required this.chunkSize,
    required this.alg,
    this.plaintextSize,
    this.contentType,
    this.fallbackVariant,
  });

  final String assetId;
  final String resourceRole;
  final String variant;
  final String url;
  final int ciphertextSize;
  final String ciphertextSha256;

  /// secretstream 24 字节随机头部（base64）。
  final String header;

  final int chunkSize;
  final String alg;
  final int? plaintextSize;
  final String? contentType;

  /// 有值表示本条是替身槽位（缩略图缺席时退一档给 preview）。
  final String? fallbackVariant;

  factory SignedSlot.fromJson(Map<String, Object?> json) => SignedSlot(
    assetId: _string(json, 'assetId'),
    resourceRole: _string(json, 'resourceRole', fallback: 'photo'),
    variant: _string(json, 'variant', fallback: 'thumb'),
    url: _string(json, 'url'),
    ciphertextSize: _int(json, 'ciphertextSize') ?? 0,
    ciphertextSha256: _string(json, 'ciphertextSha256'),
    header: _string(json, 'header'),
    chunkSize: _int(json, 'chunkSize') ?? 0,
    alg: _string(json, 'alg', fallback: 'xchacha20p1305-1'),
    plaintextSize: _int(json, 'plaintextSize'),
    contentType: _nullableString(json, 'contentType'),
    fallbackVariant: _nullableString(json, 'fallbackVariant'),
  );
}

/// 批量操作（删除 / 恢复 / 清空）的幂等结果（§8.10）。
///
/// `skipped` 不是错误：重复点删除、或另一台设备已经处理过，都属于成功路径，
/// 界面据此把按钮置灰而不是弹错误。
class MutateResult {
  const MutateResult({
    this.updated = const <String>[],
    this.skipped = const <String>[],
    this.purgeAfter,
  });

  /// 真正生效的素材。
  final List<String> updated;

  /// 状态不满足而跳过的素材。
  final List<String> skipped;

  /// 仅删除返回：彻底删除的时间（素材回收站 60 天）。
  final String? purgeAfter;

  bool get isEmpty => updated.isEmpty;

  factory MutateResult.fromJson(Map<String, Object?> json) => MutateResult(
    updated: _stringList(json, 'updated'),
    skipped: _stringList(json, 'skipped'),
    purgeAfter: _nullableString(json, 'purgeAfter'),
  );
}

/// 回收站里的一条（§8.10：素材保留 60 天）。
class TrashedAsset {
  const TrashedAsset({
    required this.assetId,
    required this.mediaType,
    required this.source,
    required this.takenDay,
    required this.dedupeTag,
    required this.verifyState,
    required this.ciphertextSize,
    required this.trashedAt,
    required this.purgeAfter,
    required this.daysLeft,
    this.deviceId,
    this.variants = const <String>[],
    this.resourceRoles = const <String>[],
  });

  final String assetId;
  final String mediaType;
  final String source;
  final String takenDay;
  final String dedupeTag;
  final String verifyState;
  final int ciphertextSize;
  final String trashedAt;
  final String purgeAfter;

  /// 「还有 N 天清空」（服务端向上取整，不会提前显示 0）。
  final int daysLeft;
  final String? deviceId;
  final List<String> variants;
  final List<String> resourceRoles;

  bool get isBackedUp => verifyState == 'verified';

  /// 界面文案：`还有 60 天清空`。
  String get countdownLabel => daysLeft <= 0 ? '即将清空' : '还有 $daysLeft 天清空';

  factory TrashedAsset.fromJson(Map<String, Object?> json) => TrashedAsset(
    assetId: _string(json, 'assetId'),
    mediaType: _string(json, 'mediaType', fallback: 'photo'),
    source: _string(json, 'source', fallback: 'camera'),
    takenDay: _string(json, 'takenDay'),
    dedupeTag: _string(json, 'dedupeTag'),
    verifyState: _string(json, 'verifyState', fallback: 'pending'),
    ciphertextSize: _int(json, 'ciphertextSize') ?? 0,
    trashedAt: _string(json, 'trashedAt'),
    purgeAfter: _string(json, 'purgeAfter'),
    daysLeft: _int(json, 'daysLeft') ?? 0,
    deviceId: _nullableString(json, 'deviceId'),
    variants: _stringList(json, 'variants'),
    resourceRoles: _stringList(json, 'resourceRoles'),
  );
}

/// 回收站的一页。
class TrashPage {
  const TrashPage({
    this.items = const <TrashedAsset>[],
    this.totalCount = 0,
    this.nextCursor,
    this.hasMore = false,
  });

  final List<TrashedAsset> items;
  final int totalCount;
  final String? nextCursor;
  final bool hasMore;

  factory TrashPage.fromJson(Map<String, Object?> json) => TrashPage(
    items: (json['items'] as List<dynamic>? ?? const <dynamic>[])
        .whereType<Map<String, Object?>>()
        .map(TrashedAsset.fromJson)
        .toList(growable: false),
    totalCount: _int(json, 'totalCount') ?? 0,
    nextCursor: _nullableString(json, 'nextCursor'),
    hasMore: json['hasMore'] == true,
  );
}

/// 一段用量分布（媒体类型 / 来源 / 设备）。
class UsageSlice {
  const UsageSlice({
    required this.key,
    required this.assetCount,
    required this.bytes,
  });

  final String key;
  final int assetCount;
  final int bytes;

  factory UsageSlice.fromJson(Map<String, Object?> json) => UsageSlice(
    key: _string(json, 'key'),
    assetCount: _int(json, 'assetCount') ?? 0,
    bytes: _int(json, 'bytes') ?? 0,
  );
}

/// 筛选页"按设备"的一项。
class DeviceSummary {
  const DeviceSummary({
    required this.deviceId,
    required this.assetCount,
    required this.bytes,
    this.lastTakenAt,
  });

  final String deviceId;
  final int assetCount;
  final int bytes;
  final String? lastTakenAt;

  factory DeviceSummary.fromJson(Map<String, Object?> json) => DeviceSummary(
    deviceId: _string(json, 'deviceId'),
    assetCount: _int(json, 'assetCount') ?? 0,
    bytes: _int(json, 'bytes') ?? 0,
    lastTakenAt: _nullableString(json, 'lastTakenAt'),
  );
}

/// 库用量与配额（§8.10：配额跟库走，相册引用不占空间）。
class LibraryUsage {
  const LibraryUsage({
    required this.usedBytes,
    required this.quotaBytes,
    required this.quotaPlan,
    required this.freeBytes,
    required this.overQuota,
    required this.assetCount,
    required this.activeAssetCount,
    required this.backedUpCount,
    required this.trashedBytes,
    required this.trashedCount,
    required this.byMediaType,
    required this.bySource,
    required this.byDevice,
    required this.devices,
  });

  final int usedBytes;
  final int quotaBytes;
  final String quotaPlan;
  final int freeBytes;
  final bool overQuota;
  final int assetCount;

  /// `state='active'` 的素材数（宫格顶部的「共 M 张」）。
  final int activeAssetCount;

  /// 已加密备份完成的数量（`verify_state='verified'`），与总量同源。
  final int backedUpCount;
  final int trashedBytes;
  final int trashedCount;
  final List<UsageSlice> byMediaType;
  final List<UsageSlice> bySource;
  final List<UsageSlice> byDevice;
  final List<DeviceSummary> devices;

  /// 已用比例（0..1），容量条直接用。
  double get usedRatio {
    if (quotaBytes <= 0) return 0;
    final ratio = usedBytes / quotaBytes;
    return ratio > 1 ? 1 : ratio;
  }

  /// 还能放多少张照片的粗估：按 4 MB/张（§8.10 的展示口径，只在界面上当参考）。
  int get estimatedPhotosLeft =>
      freeBytes <= 0 ? 0 : freeBytes ~/ (4 * 1024 * 1024);

  factory LibraryUsage.fromJson(Map<String, Object?> json) => LibraryUsage(
    usedBytes: _int(json, 'usedBytes') ?? 0,
    quotaBytes: _int(json, 'quotaBytes') ?? 0,
    quotaPlan: _string(json, 'quotaPlan', fallback: 'free'),
    freeBytes: _int(json, 'freeBytes') ?? 0,
    overQuota: json['overQuota'] == true,
    assetCount: _int(json, 'assetCount') ?? 0,
    activeAssetCount: _int(json, 'activeAssetCount') ?? 0,
    backedUpCount: _int(json, 'backedUpCount') ?? 0,
    trashedBytes: _int(json, 'trashedBytes') ?? 0,
    trashedCount: _int(json, 'trashedCount') ?? 0,
    byMediaType: _slices(json['byMediaType']),
    bySource: _slices(json['bySource']),
    byDevice: _slices(json['byDevice']),
    devices: _devices(json['devices']),
  );
}

/// 一条变更（`changes` 单表，§7.3 #14）。
class ChangeEntry {
  const ChangeEntry({
    required this.seq,
    required this.entity,
    required this.entityId,
    required this.op,
    this.state,
    this.verifyState,
  });

  final int seq;
  final String entity;
  final String entityId;

  /// `upsert` / `delete`。
  final String op;

  /// 从 payload 提出来的状态：素材是 `active`，墓碑是 `trashed` / `purged`。
  final String? state;

  /// 复核结论（`pending` / `verified` / `mismatch`）：角标从「待备份」翻成「已备份」靠它。
  final String? verifyState;

  /// 墓碑：客户端应当把这张从本地索引与界面里移除。
  bool get isDelete => op == 'delete';

  bool get isAsset => entity == 'asset';

  factory ChangeEntry.fromJson(Map<String, Object?> json) => ChangeEntry(
    seq: _int(json, 'seq') ?? 0,
    entity: _string(json, 'entity'),
    entityId: _string(json, 'entityId'),
    op: _string(json, 'op', fallback: 'upsert'),
    state: _nullableString(json, 'state'),
    verifyState: _nullableString(json, 'verifyState'),
  );
}

/// 一轮增量同步的结果。
class ChangeBatch {
  const ChangeBatch({
    required this.changes,
    required this.nextSeq,
    required this.hasMore,
  });

  final List<ChangeEntry> changes;

  /// 下一轮的 `since`；没有新变更时与传入值相同。
  final int nextSeq;
  final bool hasMore;

  factory ChangeBatch.fromJson(Map<String, Object?> json) {
    final raw = json['changes'];
    final changes = <ChangeEntry>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map<String, Object?>) {
          changes.add(ChangeEntry.fromJson(item));
        }
      }
    }
    return ChangeBatch(
      changes: changes,
      nextSeq: _int(json, 'nextSeq') ?? 0,
      hasMore: json['hasMore'] == true,
    );
  }
}

// ---------- JSON 取值helper（统一在这里兜住类型差异，避免每处都写 as cast） ----------

String _string(Map<String, Object?> json, String key, {String fallback = ''}) {
  final value = json[key];
  return value is String ? value : fallback;
}

String? _nullableString(Map<String, Object?> json, String key) {
  final value = json[key];
  return value is String && value.isNotEmpty ? value : null;
}

int? _int(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is int) return value;
  if (value is num) return value.toInt();
  return null;
}

List<String> _stringList(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! List) return const <String>[];
  return value.whereType<String>().toList(growable: false);
}

List<UsageSlice> _slices(Object? raw) {
  if (raw is! List) return const <UsageSlice>[];
  return raw
      .whereType<Map<String, Object?>>()
      .map(UsageSlice.fromJson)
      .toList(growable: false);
}

List<DeviceSummary> _devices(Object? raw) {
  if (raw is! List) return const <DeviceSummary>[];
  return raw
      .whereType<Map<String, Object?>>()
      .map(DeviceSummary.fromJson)
      .toList(growable: false);
}
