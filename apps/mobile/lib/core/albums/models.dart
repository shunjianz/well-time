/// 相册的读模型（§8.0、§8.0.3）。
///
/// 相册不持有素材所有权：`itemCount` 是**引用条目数**，与配额无关（§8.10）。
/// 名字是密文，只有拿到 `AK` 的设备才能解（`akWrapped` 是"我自己"的信封）。
library;

/// 相册（列表与详情共用）。
class Album {
  const Album({
    required this.albumId,
    required this.nameCt,
    required this.nameAlg,
    required this.keyEpoch,
    required this.role,
    required this.itemCount,
    required this.memberCount,
    required this.state,
    this.akWrapped,
    this.akAlg,
    this.coverAssetId,
    this.historyPolicy = 'full',
    this.accessMode = 'members',
    this.trashedAt,
    this.purgeAfter,
    this.daysLeft = 0,
    this.createdAt,
    this.updatedAt,
  });

  final String albumId;

  /// 相册名密文（base64）。
  final String nameCt;
  final String nameAlg;
  final int keyEpoch;

  /// 我在本册的角色：owner / upload / view。
  final String role;

  /// 引用条目数（不是素材数，也不占配额）。
  final int itemCount;
  final int memberCount;

  /// active / trashed。
  final String state;

  /// 我自己在这个 epoch 的 AK 信封（base64）。
  final String? akWrapped;
  final String? akAlg;
  final String? coverAssetId;
  final String historyPolicy;
  final String accessMode;
  final String? trashedAt;
  final String? purgeAfter;

  /// 回收站剩余天数（相册 30 天）。
  final int daysLeft;
  final String? createdAt;
  final String? updatedAt;

  bool get isOwner => role == 'owner';
  bool get isTrashed => state == 'trashed';

  /// 界面文案：`还有 30 天清空`。
  String get countdownLabel => daysLeft <= 0 ? '即将清空' : '还有 $daysLeft 天清空';

  Album copyWith({String? nameCt, int? itemCount, String? state, int? daysLeft}) => Album(
    albumId: albumId,
    nameCt: nameCt ?? this.nameCt,
    nameAlg: nameAlg,
    keyEpoch: keyEpoch,
    role: role,
    itemCount: itemCount ?? this.itemCount,
    memberCount: memberCount,
    state: state ?? this.state,
    akWrapped: akWrapped,
    akAlg: akAlg,
    coverAssetId: coverAssetId,
    historyPolicy: historyPolicy,
    accessMode: accessMode,
    trashedAt: trashedAt,
    purgeAfter: purgeAfter,
    daysLeft: daysLeft ?? this.daysLeft,
    createdAt: createdAt,
    updatedAt: updatedAt,
  );

  factory Album.fromJson(Map<String, Object?> json) => Album(
    albumId: _str(json, 'albumId'),
    nameCt: _str(json, 'nameCt'),
    nameAlg: _str(json, 'nameAlg', fallback: 'xchacha20p1305-1'),
    keyEpoch: _int(json, 'keyEpoch') ?? 1,
    role: _str(json, 'role', fallback: 'view'),
    itemCount: _int(json, 'itemCount') ?? 0,
    memberCount: _int(json, 'memberCount') ?? 1,
    state: _str(json, 'state', fallback: 'active'),
    akWrapped: _strOrNull(json, 'akWrapped'),
    akAlg: _strOrNull(json, 'akAlg'),
    coverAssetId: _strOrNull(json, 'coverAssetId'),
    historyPolicy: _str(json, 'historyPolicy', fallback: 'full'),
    accessMode: _str(json, 'accessMode', fallback: 'members'),
    trashedAt: _strOrNull(json, 'trashedAt'),
    purgeAfter: _strOrNull(json, 'purgeAfter'),
    daysLeft: _int(json, 'daysLeft') ?? 0,
    createdAt: _strOrNull(json, 'createdAt'),
    updatedAt: _strOrNull(json, 'updatedAt'),
  );
}

/// 相册内的一条（引用 + 读字段）。
class AlbumEntry {
  const AlbumEntry({
    required this.assetId,
    required this.addedAt,
    required this.keyEpoch,
    required this.wrappedFk,
    required this.mediaType,
    required this.takenDay,
    required this.dedupeTag,
    required this.verifyState,
    required this.ciphertextSize,
    this.takenAt,
    this.source = 'camera',
    this.variants = const <String>[],
    this.resourceRoles = const <String>[],
  });

  final String assetId;
  final String addedAt;
  final int keyEpoch;

  /// 用该条目 epoch 的 AK 包裹的 FK（base64）。
  final String wrappedFk;
  final String mediaType;
  final String takenDay;
  final String dedupeTag;
  final String verifyState;
  final int ciphertextSize;
  final String? takenAt;
  final String source;
  final List<String> variants;
  final List<String> resourceRoles;

  bool get isBackedUp => verifyState == 'verified';
  bool get isVideo => mediaType == 'video';

  factory AlbumEntry.fromJson(Map<String, Object?> json) => AlbumEntry(
    assetId: _str(json, 'assetId'),
    addedAt: _str(json, 'addedAt'),
    keyEpoch: _int(json, 'keyEpoch') ?? 1,
    wrappedFk: _str(json, 'wrappedFk'),
    mediaType: _str(json, 'mediaType', fallback: 'photo'),
    takenDay: _str(json, 'takenDay'),
    dedupeTag: _str(json, 'dedupeTag'),
    verifyState: _str(json, 'verifyState', fallback: 'pending'),
    ciphertextSize: _int(json, 'ciphertextSize') ?? 0,
    takenAt: _strOrNull(json, 'takenAt'),
    source: _str(json, 'source', fallback: 'camera'),
    variants: _strList(json, 'variants'),
    resourceRoles: _strList(json, 'resourceRoles'),
  );
}

/// 相册内的日分桶（口径与云图库一致）。
class AlbumDayGroup {
  const AlbumDayGroup({required this.day, required this.count});

  final String day;
  final int count;

  factory AlbumDayGroup.fromJson(Map<String, Object?> json) => AlbumDayGroup(
    day: _str(json, 'day'),
    count: _int(json, 'count') ?? 0,
  );
}

/// 相册内时间线的一页。
class AlbumItemsPage {
  const AlbumItemsPage({
    this.items = const <AlbumEntry>[],
    this.groups = const <AlbumDayGroup>[],
    this.totalCount = 0,
    this.nextCursor,
    this.hasMore = false,
  });

  final List<AlbumEntry> items;
  final List<AlbumDayGroup> groups;
  final int totalCount;
  final String? nextCursor;
  final bool hasMore;

  factory AlbumItemsPage.fromJson(Map<String, Object?> json) => AlbumItemsPage(
    items: (json['items'] as List<dynamic>? ?? const <dynamic>[])
        .whereType<Map<String, Object?>>()
        .map(AlbumEntry.fromJson)
        .toList(growable: false),
    groups: (json['groups'] as List<dynamic>? ?? const <dynamic>[])
        .whereType<Map<String, Object?>>()
        .map(AlbumDayGroup.fromJson)
        .toList(growable: false),
    totalCount: _int(json, 'totalCount') ?? 0,
    nextCursor: _strOrNull(json, 'nextCursor'),
    hasMore: json['hasMore'] == true,
  );
}

/// 加入相册的一条：素材 ID + 用当前 AK 包裹的 FK（base64）。
class AlbumItemRequest {
  const AlbumItemRequest({required this.assetId, required this.wrappedFk});

  final String assetId;
  final String wrappedFk;

  Map<String, Object?> toJson() => <String, Object?>{
    'assetId': assetId,
    'wrappedFk': wrappedFk,
  };
}

String _str(Map<String, Object?> json, String key, {String fallback = ''}) {
  final value = json[key];
  if (value is String && value.isNotEmpty) return value;
  if (fallback.isNotEmpty) return fallback;
  throw FormatException('缺少字段 $key');
}

String? _strOrNull(Map<String, Object?> json, String key) {
  final value = json[key];
  return value is String && value.isNotEmpty ? value : null;
}

int? _int(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is int) return value;
  if (value is num) return value.toInt();
  return null;
}

List<String> _strList(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! List) return const <String>[];
  return value.whereType<String>().toList(growable: false);
}
