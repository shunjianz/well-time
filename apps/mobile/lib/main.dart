import 'package:flutter/material.dart';
import 'package:sodium_libs/sodium_libs_sumo.dart';

import 'core/albums/album_crypto.dart';
import 'core/albums/api.dart';
import 'core/albums/controller.dart';
import 'core/brand.dart';
import 'core/crypto/crockford_base32.dart';
import 'core/crypto/mk_unseal.dart';
import 'core/download/downloader.dart';
import 'core/download/media_service.dart';
import 'core/download/sodium_decrypter.dart';
import 'core/library/api.dart';
import 'core/library/controller.dart';
import 'core/lock/app_lock.dart';
import 'core/unlock/keys_api.dart';
import 'core/unlock/unlock_session.dart';
import 'platform/privacy_gate.dart';
import 'ui/albums/albums_page.dart';
import 'ui/gallery/gallery_page.dart';
import 'ui/lock/app_lock_gate.dart';
import 'ui/me/me_page.dart';
import 'ui/shell/home_shell.dart';
import 'ui/theme.dart';
import 'ui/unlock/unlock_page.dart';

/// 客户端入口（Phase 1-4）：云图库 + 回收站 + 相册 + 成员 + 故事 + 隐私门。
///
/// 启动顺序：`SodiumSumoInit.init()`（相册信封要 X25519 标量乘，属于 sumo API）→ 建传输与接口
/// → 建解锁会话（初始锁定）→ 过应用锁（PIN）→ 进云图库。未解锁时宫格画占位块，
/// 点任意一张都会引导去「解锁」。
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final sodium = await SodiumSumoInit.init();
  // 全 App 只初始化一次 libsodium，并把实例绑定给纯 Dart 的加解密模块。
  bindSodium(sodium);
  runApp(WeiWeiShiGuangApp(sodium: sodium));
}

class WeiWeiShiGuangApp extends StatefulWidget {
  const WeiWeiShiGuangApp({super.key, required this.sodium});

  final SodiumSumo sodium;

  @override
  State<WeiWeiShiGuangApp> createState() => _WeiWeiShiGuangAppState();
}

class _WeiWeiShiGuangAppState extends State<WeiWeiShiGuangApp> {
  late final ApiTransport _transport = IoApiTransport(
    baseUrl: const String.fromEnvironment(
      'WT_API_BASE_URL',
      defaultValue: 'http://127.0.0.1:8080/v1/',
    ),
    // 登录流程（Phase 0-3）把 access token 写进这里；未登录时为空，服务端回 401。
    tokens: const StaticTokenSource(String.fromEnvironment('WT_ACCESS_TOKEN')),
  );

  late final LibraryApi _api = LibraryApi(_transport);
  late final KeysApi _keysApi = KeysApi(_transport);

  late final UnlockSession _session = UnlockSession(
    sodium: widget.sodium,
    // §8.13.2：解锁后 5 分钟内可用，超时自动锁上。
    autoLockAfter: const Duration(minutes: 5),
  );

  late final AssetDownloader _downloader = AssetDownloader(
    api: _api,
    fetcher: HttpClientCiphertextFetcher(),
    decrypter: SodiumSlotDecrypter(widget.sodium),
    // 相册视图取别人的素材时，签名 URL 要带相册口令令牌（§8.16.2 P1-15）。
    grantToken: (albumId) => _albumsApi.grantToken(albumId),
  );

  late final LibraryController _controller = LibraryController(
    api: _api,
    mutations: _api,
  );

  late final HttpAlbumsApi _albumsApi = HttpAlbumsApi(_transport);

  /// 相册钥匙：AK 信封用成员 `UK` 公钥做 ECIES（§8.4.2），因此还要一把 X25519 标量乘。
  late final AlbumCrypto _albumCrypto = AlbumCrypto(
    sodium: widget.sodium,
    session: _session,
    scalarmult: widget.sodium.crypto.scalarmult,
  );

  late final AlbumsController _albums = AlbumsController(
    api: _albumsApi,
    crypto: _albumCrypto,
    // §7.1：资源 ID 由客户端生成，16 字符 Crockford Base32（10 字节随机）。
    albumIdFactory: () =>
        CrockfordBase32.encode(widget.sodium.randombytes.buf(10)),
  );

  /// 应用锁：封装落 Keychain / EncryptedSharedPreferences，外层再被硬件密钥包一层
  /// （Secure Enclave / Keystore，StrongBox 优先）。启动、回前台、闲置 1 分钟都要 PIN。
  late final AppLock _appLock = AppLock(
    sodium: widget.sodium,
    guard: const NativeHardwareKeyGuard(),
    store: const NativeAppLockStore(),
    autoLockAfter: const Duration(minutes: 1),
  );

  /// 解锁后才建立：缩略图缓存与原图下载都要用 `LK`。
  LibraryMediaService? _media;

  /// 解锁后知道的账号标识（只用于「我的」页展示，不展示手机号）。
  String? _userId;

  @override
  void initState() {
    super.initState();
    _controller.loadFirst();
  }

  @override
  void dispose() {
    // 进程退出前把 LDK 从内存里丢干净（锁状态本身已持久化在封装里）。
    _appLock.lock();
    _session.lock();
    _media?.clear();
    _albumCrypto.clearKeyCache();
    super.dispose();
  }

  /// 打开相册列表（未解锁时列表仍可看张数，名字显示「已加密的相册」）。
  void _openAlbums() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AlbumsPage(controller: _albums, media: _media),
      ),
    );
  }

  Future<void> _openUnlock() async {
    final unlocked = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => UnlockPage(
          keysApi: _keysApi,
          session: _session,
          onUnlocked: (envelope) async {
            // 登录/解锁后才知道是谁：应用锁按账号换槽位（AAD 也绑 userId）。
            await _appLock.bindUser(envelope.userId);
            if (!mounted) return;
            setState(() {
              _userId = envelope.userId;
              _media = LibraryMediaService(
                downloader: _downloader,
                session: _session,
              );
            });
          },
        ),
      ),
    );
    if (unlocked != true || !mounted) return;
    // 解锁后重新拉一次：缩略图与角标都要按真实状态重画。
    await _controller.refresh();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: Brand.name,
      debugShowCheckedModeBanner: false,
      theme: buildWtTheme(),
      home: AppLockGate(
        lock: _appLock,
        builder: (_) => HomeShell(
          gallery: GalleryPage(
            controller: _controller,
            media: _media,
            trashApi: _api,
            onUnlock: _openUnlock,
            albums: _albums,
            onOpenAlbums: _openAlbums,
          ),
          albums: AlbumsPage(
            controller: _albums,
            media: _media,
            embedded: true,
          ),
          me: MePage(
            controller: _controller,
            lock: _appLock,
            trashApi: _api,
            unlocked: _media != null,
            userId: _userId,
            onUnlock: _openUnlock,
          ),
        ),
      ),
    );
  }
}
