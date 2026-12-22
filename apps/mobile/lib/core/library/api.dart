/// 云图库读侧的接口客户端（§7.3 #42 / #13 / #14 / #16）。
///
/// 只做三件事：拼查询、发请求、把 `{ok,data,error}` 外壳拆开。真正的业务状态机在
/// `controller.dart`，纯数据在 `models.dart`。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'models.dart';

/// 统一的 HTTP 传输抽象。
///
/// 抽象出来是为了让控制器与下载器能在**纯 Dart 单测**里跑：测试用假传输即可，
/// 不需要真网络，也不需要 Flutter 引擎。
abstract class ApiTransport {
  /// GET 一个业务路径，返回外壳里的 `data`（对象或数组）。
  Future<Object?> get(
    String path, {
    Map<String, String>? query,
    Map<String, String>? headers,
  });

  /// POST JSON，返回外壳里的 `data`。
  Future<Object?> post(
    String path, {
    required Object body,
    Map<String, String>? headers,
  });

  /// PATCH JSON，返回外壳里的 `data`（改权限等局部更新）。
  Future<Object?> patch(String path, {required Object body});

  /// PUT JSON，返回外壳里的 `data`（整体替换，例如设置相册口令）。
  Future<Object?> put(
    String path, {
    required Object body,
    Map<String, String>? headers,
  });

  /// DELETE，返回外壳里的 `data`（删故事等"解散分组"操作）。
  Future<Object?> delete(String path);
}

/// 服务端下发的错误（§7.5）：`code` 是稳定机器码，界面按码映射文案。
class ApiException implements Exception {
  const ApiException(
    this.code,
    this.message, {
    this.retryable = false,
    this.statusCode,
    this.details = const <String, Object?>{},
  });

  /// 契约错误码，例如 `QUOTA_EXCEEDED`。
  final String code;

  /// 服务端的排障简述，**不直接当界面文案**。
  final String message;

  /// 是否可以重试（服务端给出的 retryable）。
  final bool retryable;

  /// HTTP 状态码。
  final int? statusCode;

  /// 错误附加信息（例如口令限流的 `retryAfterSeconds`）。
  final Map<String, Object?> details;

  @override
  String toString() => 'ApiException($code, $message)';
}

/// 用 `dart:io` 的 HttpClient 实现传输。
///
/// 客户端只跑 iOS / Android（不设 web 目标），因此不额外引入 HTTP 依赖；
/// `baseUrl` 必须包含 `/v1/` 并以 `/` 结尾，路径参数用相对写法（`library/assets`）。
class IoApiTransport implements ApiTransport {
  IoApiTransport({
    required this.baseUrl,
    required this.tokens,
    HttpClient? client,
  }) : _client = client ?? HttpClient() {
    _client.connectionTimeout = const Duration(seconds: 15);
  }

  /// 形如 `https://api.well-time.com/v1/`。
  final String baseUrl;

  /// 取当前 access token；未登录返回 null（服务端会回 401）。
  final AccessTokenSource tokens;

  final HttpClient _client;

  @override
  Future<Object?> get(
    String path, {
    Map<String, String>? query,
    Map<String, String>? headers,
  }) => _send('GET', path, query: query, headers: headers);

  @override
  Future<Object?> post(
    String path, {
    required Object body,
    Map<String, String>? headers,
  }) => _send('POST', path, body: body, headers: headers);

  @override
  Future<Object?> patch(String path, {required Object body}) =>
      _send('PATCH', path, body: body);

  @override
  Future<Object?> put(
    String path, {
    required Object body,
    Map<String, String>? headers,
  }) => _send('PUT', path, body: body, headers: headers);

  @override
  Future<Object?> delete(String path) => _send('DELETE', path);

  Future<Object?> _send(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    Map<String, String>? headers,
  }) async {
    // 相对路径直接拼在 baseUrl 后面：resolve 会把 `/library/...` 当成根路径，丢掉 /v1。
    final raw = '$baseUrl$path';
    final uri = query == null || query.isEmpty
        ? Uri.parse(raw)
        : Uri.parse(raw).replace(queryParameters: query);

    final request = await _client.openUrl(method, uri);
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final token = await tokens.accessToken();
    if (token != null && token.isNotEmpty) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }
    if (headers != null) {
      headers.forEach((key, value) => request.headers.set(key, value));
    }
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.add(utf8.encode(jsonEncode(body)));
    }

    final response = await request.close();
    final text = await response.transform(utf8.decoder).join();
    final status = response.statusCode;

    Map<String, Object?> envelope;
    try {
      final decoded = text.isEmpty ? <String, Object?>{} : jsonDecode(text);
      envelope = decoded is Map<String, Object?>
          ? decoded
          : <String, Object?>{'data': decoded};
    } on FormatException {
      throw ApiException('INTERNAL', '响应不是合法 JSON', statusCode: status);
    }

    if (status >= 200 && status < 300 && envelope['ok'] == true) {
      return envelope['data'];
    }
    final error = envelope['error'];
    if (error is Map<String, Object?>) {
      final details = error['details'];
      throw ApiException(
        error['code'] is String ? error['code']! as String : 'INTERNAL',
        error['message'] is String ? error['message']! as String : '请求失败',
        retryable: error['retryable'] == true,
        statusCode: status,
        details: details is Map<String, Object?>
            ? details
            : const <String, Object?>{},
      );
    }
    throw ApiException('INTERNAL', '请求失败（HTTP $status）', statusCode: status);
  }
}

/// access token 来源：由账号会话提供（未登录返回 null）。
abstract class AccessTokenSource {
  Future<String?> accessToken();
}

/// 固定 token 来源，供联调与测试使用。
class StaticTokenSource implements AccessTokenSource {
  const StaticTokenSource(this.token);

  final String? token;

  @override
  Future<String?> accessToken() async => token;
}

/// 云图库读侧的能力集合。
///
/// 控制器与下载器只依赖这个接口，因此单测可以给一个内存假实现。
abstract class LibraryReadApi {
  /// 宫格一页。
  Future<LibraryPage> fetchAssets({
    String? cursor,
    int limit = 60,
    bool groupByDay = true,
    LibraryFilter filter = const LibraryFilter(),
  });

  /// 用量与配额。
  Future<LibraryUsage> fetchUsage();

  /// 增量同步一页。`since` 为 null 时服务端只返回水位（首屏对齐游标用）。
  Future<ChangeBatch> fetchChanges({int? since, int limit = 500});

  /// 批量取签名地址（≤50）。
  ///
  /// [albumId] 非空表示"从相册视图取图"：服务端会额外校验这本相册里的口令令牌，
  /// 并且允许取**不属于自己云图库**的成员素材（§8.16.2 P1-15）。
  Future<List<SignedSlot>> fetchSlots(
    List<SlotRequest> requests, {
    String? albumId,
    Map<String, String>? headers,
  });
}

/// 回收站能力（§8.10）：删除 / 恢复 / 清空 / 列表。
///
/// 与读接口分开，是因为"能不能删"和"能不能看"是两件事：只读页面（分享预览、
/// 半登录状态）只依赖 [LibraryReadApi]，不会因为拿到写接口就误删素材。
abstract class LibraryTrashApi {
  /// 移入回收站（一次最多 100 张，服务端会拒绝超量）。
  Future<MutateResult> trashAssets(List<String> assetIds);

  /// 从回收站恢复。
  Future<MutateResult> restoreAssets(List<String> assetIds);

  /// 清空回收站（立即彻底删除，只接受已在回收站的素材）。
  Future<MutateResult> purgeAssets(List<String> assetIds);

  /// 回收站列表。
  Future<TrashPage> fetchTrash({String? cursor, int limit = 60});
}

/// 基于 [ApiTransport] 的实现。
class LibraryApi implements LibraryReadApi, LibraryTrashApi {
  LibraryApi(this.transport);

  final ApiTransport transport;

  @override
  Future<LibraryPage> fetchAssets({
    String? cursor,
    int limit = 60,
    bool groupByDay = true,
    LibraryFilter filter = const LibraryFilter(),
  }) async {
    final data = await transport.get(
      'library/assets',
      query: <String, String>{
        'limit': '$limit',
        if (groupByDay) 'groupBy': 'day',
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
        ...filter.toQuery(),
      },
    );
    return LibraryPage.fromJson(_asMap(data));
  }

  @override
  Future<LibraryUsage> fetchUsage() async {
    final data = await transport.get('library/usage');
    return LibraryUsage.fromJson(_asMap(data));
  }

  @override
  Future<ChangeBatch> fetchChanges({int? since, int limit = 500}) async {
    final data = await transport.get(
      'sync/changes',
      query: <String, String>{
        if (since != null) 'since': '$since',
        'limit': '$limit',
      },
    );
    return ChangeBatch.fromJson(_asMap(data));
  }

  @override
  Future<List<SignedSlot>> fetchSlots(
    List<SlotRequest> requests, {
    String? albumId,
    Map<String, String>? headers,
  }) async {
    if (requests.isEmpty) return const <SignedSlot>[];
    if (requests.length > 50) {
      throw ArgumentError('一次最多请求 50 个槽位，实际 ${requests.length}');
    }
    final data = await transport.post(
      'assets:batch-urls',
      body: <String, Object?>{
        if (albumId != null && albumId.isNotEmpty) 'albumId': albumId,
        'items': requests.map((r) => r.toJson()).toList(growable: false),
      },
      headers: headers,
    );
    final raw = _asMap(data)['items'];
    if (raw is! List) return const <SignedSlot>[];
    return raw
        .whereType<Map<String, Object?>>()
        .map(SignedSlot.fromJson)
        .toList(growable: false);
  }

  @override
  Future<TrashPage> fetchTrash({String? cursor, int limit = 60}) async {
    final data = await transport.get(
      'library/trash',
      query: <String, String>{
        'limit': '$limit',
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      },
    );
    return TrashPage.fromJson(_asMap(data));
  }

  @override
  Future<MutateResult> trashAssets(List<String> assetIds) =>
      _mutate('library/assets:trash', assetIds);

  @override
  Future<MutateResult> restoreAssets(List<String> assetIds) =>
      _mutate('library/assets:restore', assetIds);

  @override
  Future<MutateResult> purgeAssets(List<String> assetIds) =>
      _mutate('library/assets:purge', assetIds);

  Future<MutateResult> _mutate(String path, List<String> assetIds) async {
    if (assetIds.isEmpty) {
      throw ArgumentError('assetIds 不能为空');
    }
    if (assetIds.length > 100) {
      throw ArgumentError('一次最多处理 100 张，实际 ${assetIds.length}');
    }
    final data = await transport.post(
      path,
      body: <String, Object?>{'assetIds': assetIds},
    );
    return MutateResult.fromJson(_asMap(data));
  }
}

/// 下载密文用的取字节抽象（与 API 客户端分开：URL 是预签名的，不带 Authorization）。
abstract class CiphertextFetcher {
  Future<Uint8List> fetch(String url);
}

/// `dart:io` 实现：跟随预签名地址直连对象存储。
class HttpClientCiphertextFetcher implements CiphertextFetcher {
  HttpClientCiphertextFetcher({HttpClient? client})
    : _client = client ?? HttpClient();

  final HttpClient _client;

  @override
  Future<Uint8List> fetch(String url) async {
    final request = await _client.getUrl(Uri.parse(url));
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      throw ApiException(
        'INTERNAL',
        '下载失败（HTTP ${response.statusCode}）',
        statusCode: response.statusCode,
      );
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
    }
    return builder.toBytes();
  }
}

Map<String, Object?> _asMap(Object? data) {
  if (data is Map<String, Object?>) return data;
  throw const ApiException('INTERNAL', '响应 data 不是对象');
}
