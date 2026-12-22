# 娓娓时光 Android 安装包（0.1.0）

本目录随仓库提供一个可直接侧载安装的 release APK，方便验收测试。它不是应用商店发布包。

## 文件

| 文件 | 大小 | 架构 |
| --- | --- | --- |
| `weiweishiguang-0.1.0-release-universal.apk` | 53,223,112 字节（50.8 MiB） | 通用包，含 arm64-v8a / armeabi-v7a / x86_64 |

## 基本信息

- 应用名：娓娓时光
- 包名：`com.welltime.weiweishiguang`
- 版本：versionName `0.1.0`，versionCode `1`
- 最低系统：Android 7.0（minSdk 24），targetSdk 36，compileSdk 36
- 构建类型：release（AOT 编译，已 tree-shake 图标字体）

## 校验值

```
MD5     ac032bd42d556a0b68ae4ad825aa1968
SHA-256 b9fdf91526691eb440b0e1cfc1ad9083c2b9a1805a14b58ebfb062f11f21d5d5
```

## 安装方式

1. 把 APK 传到手机（数据线、网盘或 `adb push` 均可）。
2. 在手机上点开安装；系统提示「未知来源」时，允许对应文件管理器/浏览器安装应用。
3. 或用 adb：

   ```bash
   adb install -r weiweishiguang-0.1.0-release-universal.apk
   ```

已安装过同包名的 debug 包时可直接覆盖升级，不会与已有数据冲突；反过来的降级安装需要先卸载。

## 重要说明：debug 签名、验收测试包

- 该包使用 **Android debug 证书**签名（`CN=Android Debug, O=Android, C=US`，仅 APK Signature Scheme v2），
  不是正式发布密钥，仅用于内测与验收，**不要用于对外分发或上架**。
- 后续若换成正式签名，包名相同但签名不同，需要先卸载旧包才能安装。
- 本包不含任何服务端密钥、用户数据或调试日志。

## 自己构建

仓库源码即可复现同一个包（需要 JDK 21，AGP 9.x 在 JDK 17 上会构建失败）：

```bash
cd apps/mobile
flutter pub get
flutter build apk --release            # 通用包，产物在 build/app/outputs/flutter-apk/app-release.apk
flutter build apk --release --split-per-abi   # 可选：按 ABI 拆成更小的包
```

`build/app/outputs/flutter-apk/` 下的产物不入库，只有本目录的通用包随仓库提供。
