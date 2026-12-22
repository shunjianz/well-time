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

  Album copyWith({
    String? nameCt,
    int? itemCount,
    String? state,
    int? daysLeft,
  }) => Album(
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

  factory AlbumDayGroup.fromJson(Map<String, Object?> json) =>
      AlbumDayGroup(day: _str(json, 'day'), count: _int(json, 'count') ?? 0);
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

/// 相册成员（含待接受的邀请，§8.4.2）。
///
/// `ukPub` 是成员公开的 X25519 公钥：任一位在线成员用它把当前 `AK` 封成对方的信封，
/// 这正是"邀请者离线也不卡住新成员"的关键。
class AlbumMember {
  const AlbumMember({
    required this.userId,
    required this.role,
    required this.state,
    required this.joinedEpoch,
    this.ukPub = '',
    this.isSelf = false,
    this.isOwner = false,
    this.keyPending = false,
    this.joinedAt,
    this.invitedAt,
  });

  final String userId;
  final String role;
  final String state;
  final int joinedEpoch;
  final String ukPub;
  final bool isSelf;
  final bool isOwner;

  /// 还缺信封：等任一在线成员代补（或等所有者换代）。
  final bool keyPending;
  final String? joinedAt;
  final String? invitedAt;

  bool get isInvited => state == 'invited';
  bool get canUpload => role == 'upload';
  bool get isViewOnly => role == 'view';

  factory AlbumMember.fromJson(Map<String, Object?> json) => AlbumMember(
    userId: _str(json, 'userId'),
    role: _str(json, 'role', fallback: 'view'),
    state: _str(json, 'state', fallback: 'active'),
    joinedEpoch: _int(json, 'joinedEpoch') ?? 1,
    ukPub: _strOrNull(json, 'ukPub') ?? '',
    isSelf: json['isSelf'] == true,
    isOwner: json['isOwner'] == true || json['role'] == 'owner',
    keyPending: json['keyPending'] == true,
    joinedAt: _strOrNull(json, 'joinedAt'),
    invitedAt: _strOrNull(json, 'invitedAt'),
  );
}

/// 一条 AK 信封（密文，服务端不可解）。
class AlbumKeyEnvelope {
  const AlbumKeyEnvelope({
    required this.userId,
    required this.epoch,
    required this.wrappedAk,
    this.alg = 'ecies-x25519-hkdf-1',
  });

  final String userId;
  final int epoch;
  final String wrappedAk;
  final String alg;

  Map<String, Object?> toJson() => <String, Object?>{
    'userId': userId,
    'epoch': epoch,
    'wrappedAk': wrappedAk,
    'alg': alg,
  };

  factory AlbumKeyEnvelope.fromJson(Map<String, Object?> json) =>
      AlbumKeyEnvelope(
        userId: _strOrNull(json, 'userId') ?? '',
        epoch: _int(json, 'epoch') ?? 1,
        wrappedAk: _str(json, 'wrappedAk'),
        alg: _str(json, 'alg', fallback: 'ecies-x25519-hkdf-1'),
      );
}

/// 待补信封的待办（任一在线成员可代劳）。
class AlbumKeyRequest {
  const AlbumKeyRequest({
    required this.userId,
    required this.epoch,
    required this.reason,
  });

  final String userId;
  final int epoch;

  /// `member_accepted`：补齐即可；`epoch_advanced`：要先换代（仅所有者能做）。
  final String reason;

  bool get needsRotation => reason == 'epoch_advanced';

  factory AlbumKeyRequest.fromJson(Map<String, Object?> json) =>
      AlbumKeyRequest(
        userId: _str(json, 'userId'),
        epoch: _int(json, 'epoch') ?? 1,
        reason: _str(json, 'reason', fallback: 'member_accepted'),
      );
}

/// 一次轮换的结果。
class AlbumRekeyResult {
  const AlbumRekeyResult({
    required this.album,
    required this.keyEpoch,
    required this.rotated,
    required this.removed,
    required this.envelopes,
  });

  final Album album;
  final int keyEpoch;
  final bool rotated;
  final int removed;
  final int envelopes;

  factory AlbumRekeyResult.fromJson(Map<String, Object?> json) {
    final album = json['album'];
    return AlbumRekeyResult(
      album: album is Map<String, Object?>
          ? Album.fromJson(album)
          : Album.fromJson(json),
      keyEpoch: _int(json, 'keyEpoch') ?? 0,
      rotated: json['rotated'] == true,
      removed: _int(json, 'removed') ?? 0,
      envelopes: _int(json, 'envelopes') ?? 0,
    );
  }
}

/// 一个故事（相册时间线的分组，§8.0.2）。
///
/// 只有日期与可选标题：没有地点、没有结束时间、没有"上传封面"
/// （封面永远是最近归入的一张，由服务端给）。
class AlbumStory {
  const AlbumStory({
    required this.storyId,
    required this.albumId,
    required this.storyDate,
    required this.keyEpoch,
    required this.createdBy,
    required this.isMine,
    required this.canEdit,
    required this.itemCount,
    this.titleCt = '',
    this.coverAssetId,
    this.createdAt,
    this.updatedAt,
  });

  final String storyId;
  final String albumId;

  /// `YYYY-MM-DD`。
  final String storyDate;

  /// 加密标题所用的 AK epoch（老故事在换代后仍用旧 epoch 解）。
  final int keyEpoch;
  final String createdBy;
  final bool isMine;

  /// 服务端算好的可编辑性：owner 恒真；upload 仅本人创建；view 恒假。
  final bool canEdit;
  final int itemCount;

  /// 标题密文；为空表示"没起名"，界面按日期显示。
  final String titleCt;
  final String? coverAssetId;
  final String? createdAt;
  final String? updatedAt;

  bool get hasTitle => titleCt.isNotEmpty;

  /// 跨年分组用：`2024`。
  String get yearLabel =>
      storyDate.length >= 4 ? storyDate.substring(0, 4) : storyDate;

  /// 没起名时的标题：`6月1日`（同年）或 `2024年6月1日`（跨年）。
  String get fallbackTitle {
    final parts = storyDate.split('-');
    if (parts.length != 3) return storyDate;
    final month = int.tryParse(parts[1]) ?? 0;
    final day = int.tryParse(parts[2]) ?? 0;
    if (month == 0 || day == 0) return storyDate;
    return '$month月$day日';
  }

  factory AlbumStory.fromJson(Map<String, Object?> json) => AlbumStory(
    storyId: _str(json, 'storyId'),
    albumId: _str(json, 'albumId'),
    storyDate: _str(json, 'storyDate', fallback: '1970-01-01'),
    keyEpoch: _int(json, 'keyEpoch') ?? 1,
    createdBy: _str(json, 'createdBy'),
    isMine: json['isMine'] == true,
    canEdit: json['canEdit'] == true,
    itemCount: _int(json, 'itemCount') ?? 0,
    titleCt: _strOrNull(json, 'titleCt') ?? '',
    coverAssetId: _strOrNull(json, 'coverAssetId'),
    createdAt: _strOrNull(json, 'createdAt'),
    updatedAt: _strOrNull(json, 'updatedAt'),
  );
}

/// 故事时间线的一页（20 个/页）。
class AlbumStoriesPage {
  const AlbumStoriesPage({
    this.stories = const <AlbumStory>[],
    this.totalCount = 0,
    this.nextCursor,
    this.hasMore = false,
  });

  final List<AlbumStory> stories;
  final int totalCount;
  final String? nextCursor;
  final bool hasMore;

  factory AlbumStoriesPage.fromJson(Map<String, Object?> json) =>
      AlbumStoriesPage(
        stories: (json['stories'] as List<dynamic>? ?? const <dynamic>[])
            .whereType<Map<String, Object?>>()
            .map(AlbumStory.fromJson)
            .toList(growable: false),
        totalCount: _int(json, 'totalCount') ?? 0,
        nextCursor: _strOrNull(json, 'nextCursor'),
        hasMore: json['hasMore'] == true,
      );
}

/// 故事详情：故事卡 + 该故事的条目页（60 张/页，游标与散片区独立）。
class AlbumStoryView {
  const AlbumStoryView({
    required this.story,
    this.items = const AlbumItemsPage(),
  });

  final AlbumStory story;
  final AlbumItemsPage items;

  factory AlbumStoryView.fromJson(Map<String, Object?> json) {
    final story = json['story'];
    final items = json['items'];
    return AlbumStoryView(
      story: story is Map<String, Object?>
          ? AlbumStory.fromJson(story)
          : AlbumStory.fromJson(json),
      items: items is Map<String, Object?>
          ? AlbumItemsPage.fromJson(items)
          : const AlbumItemsPage(),
    );
  }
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
