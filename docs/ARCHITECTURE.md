# WellTime 私人影像管理工具 · 架构设计方案

| 项目 | 内容 |
| --- | --- |
| 版本 | v1.0（MVP 定稿基线） |
| 日期 | 2026-12-22 |
| 作者 | 架构师 |
| 适用范围 | 从零到首个可上线版本，含后续演进预留 |
| 状态 | 待评审 → 评审通过后作为唯一事实来源（Single Source of Truth） |
| 关联仓库 | `well-time`（Apache-2.0） |

---

## 0. 一页读懂

**产品一句话**：把手机里的原图原视频搬到一个「连我们都打不开」的地方，随时能拿回来，手机因此腾出空间。

**三个不可让步的约束**（其余都可以谈）：

1. **平台看不到用户的照片内容** —— 端到端加密（E2EE）不是可选项，是架构的第一性前提。
2. **原图必须一个字节不少地拿得回来** —— 备份工具丢失原图等于事故，不做有损压缩、不做"自动优化原图"。
3. **删除必须是真删除** —— 30 天回收站到期后，对象、密钥封装、元数据同时消失，且不可从备份"复活"。

**由此推出的关键取舍**（详见对应章节）：

| 决策 | 选择 | 一句话理由 |
| --- | --- | --- |
| 产品容器 | **相册是第一等容器**：素材必属于某个相册；不存在"个人库 + 附属共享相册" | 用户心智就是"相册"，成员、权限、密码、密钥全部挂在相册上（§8.2） |
| 产品形态 | 仅 iOS + Android，不做 Web 主库、MVP 不做桌面 | 素材产生在手机；浏览器无法安全长期持有密钥，Web 主库与 E2EE 天然冲突（§2） |
| 客户端技术 | Flutter + 原生通道模块 | 双端一套 UI，重活（相册、后台上传、加密、解码）下沉原生（§2.2） |
| 缩略图/预览 | **客户端生成并加密**，服务端只存不透明密文 | 服务端能生成缩略图 = 服务端能看照片（§4.4、§6.3） |
| 密钥层级 | `MK → UK（身份密钥对）→ AK_e（相册密钥，按 epoch 轮换）→ FK` | 三级即可支撑成员、密码、轮换，服务端全程不可解（§6.3.2、§8.4） |
| 相册密码 | 口令 → Argon2id → `KEK_pw` → 包裹 `AK`；**服务端不校验密码** | 密码只参与客户端解锁，平台拿不到可用于开门的材料（§8.5） |
| 成员权限 | 两级：可看 / 可上传（可上传 ⊃ 可看） | 差异只在 ACL 层，两者都持 `AK`；"只传不看"没有密钥方案也不成立（§8.3） |
| 密码访客 | 只读；要上传必须成为成员 | 只读由服务端 ACL 强制；但密码无法按人撤销（§8.5 已标注假设边界） |
| 去重 | 相册域内确定性派生（`HMAC(AK_e, hash)`）→ 同 epoch 同图秒传 | 跨相册不可比；轮换只影响轮换后新增内容（§5.4） |
| 后端形态 | Go 模块化单体（api / worker / admin 三进程）+ PostgreSQL + S3 兼容对象存储 | 团队规模下微服务是负债；模块边界先画在代码里（§4.1） |
| 消息队列 | MVP 用 PG outbox 表 + 轮询，不引入 MQ | 峰值 < 50 msg/s，多一个中间件多一类故障（§4.3） |
| 资源 ID | 客户端生成 80 bit 随机 + Crockford Base32 = **16 字符** | 够短、够唯一、无自增、可离线生成（§7.1） |
| 兼容策略 | 无兼容层，单向进阶，最低版本强升 | 产品未上线，兼容分支是纯负债（§7.6） |

---

## 1. 仓库现状与本方案的前提

### 1.1 现状核查结论

对关联仓库 `well-time` 做了实际核查：

- 文件清单：`LICENSE`（Apache License 2.0 全文）、`README.md`（仅 2 行，内容为 `# well-time` 与 `私人影像管理工具`）。
- Git 历史：仅 1 个提交 `a5944b6 Initial commit`，无其他分支内容。
- **结论：仓库不含任何与本产品相关的代码、目录结构、CI 配置或工程约定。**

### 1.2 因此本方案的处理方式

1. 按**从零搭建**设计，不受历史包袱约束，也就不需要任何兼容层。
2. 本文档第 11 章「工程约定与评审红线」是团队第一次把约定写下来，**它就是基线**；后续代码与本文件冲突时，改代码或提 PR 改本文件，不允许"代码自成一套"。
3. 文档落盘在仓库内 `docs/ARCHITECTURE.md`，与代码同仓同评审流程。

### 1.3 方案假设（不成立时需要回到架构层重评，而不是打补丁）

| 编号 | 假设 | 不成立的影响 |
| --- | --- | --- |
| A1 | 目标用户在境内，数据存储于境内单区域 | 若做海外，需要按归属区域分片部署（§11.3） |
| A2 | 团队规模 3–6 人（1 移动、1 后端、1 全栈、1 设计/产品） | 人手更少需进一步砍 MVP（§9） |
| A3 | MVP 阶段 DAU < 5 万，单用户库容 < 100 GB | 超过后需重新评估对象存储分层与出口带宽（§11.2） |
| A4 | 不承接内容社区/公开分享；密码相册是"知情者可达"，不是公开分享 | 一旦做公开分享/搜索发现，"平台不可见内容"这条卖点要重新定义（§10.3） |
| A5 | **相册是唯一容器**：素材必属于一个相册，不做"未归档收件箱" | 注册时自动创建一个默认相册"我的相册"（owner 独占、无密码），作为首个素材的落点（§8.2） |
| A6 | 密码访问要求访问者**已登录任意账号**（不必是成员） | 若要求匿名可访问，则失去限流、审计与滥用追责的抓手（§8.5.3） |

---

## 2. 产品形态与技术选型

### 2.1 形态取舍：为什么是"只做手机"

用户的原话是"解放手机存储空间"。素材的**产生地**是手机（相机胶卷），**删除动作**也只能在手机上完成（释放本地空间）。因此：

| 形态 | MVP | 理由 |
| --- | --- | --- |
| iOS App | ✅ 必做 | 相机胶卷是核心数据源，PhotoKit 提供增量变更与后台传输能力 |
| Android App | ✅ 必做 | 同上；MediaStore + WorkManager 保障后台上传 |
| Web 主库（浏览/管理自己的库） | ❌ 不做 | **与 E2EE 根本冲突**：浏览器无法提供等效的硬件密钥保护，私钥要么每次从口令重算（等于把 Argon2id 每次登录跑一遍，且 JS 内存里长期存在明文主密钥），要么放 IndexedDB（等同明文落盘）。为 Web 开一个"服务端持有会话密钥"的口子，等于整体安全性回落到"平台可解密"。 |
| 桌面客户端 | ❌ MVP 不做，Phase 2 再评估 | 真实需求是"批量导入老照片 + 大屏整理"，不是"日常使用"。等移动端跑通后再做只读/导入型桌面端，成本可控。 |
| 分享页（Web） | ❌ MVP 不做，Phase 3 | 分享需要独立的"每条分享一把内容密钥"的能力网关；**相册密码访问也只在 App 内完成**，不做"输入密码就能看的网页"——浏览器无法安全承载 `AK` 解密（§8.5） |

**被排除的替代方案**：

- *"Web 端只放缩略图、点开原图才要口令"* —— 缩略图本身即隐私（人脸、证件、病历），降级泄露不接受。
- *"服务端托管密钥，靠合规承诺不看"* —— 这是"我们不看你"而不是"我们看不了你"，属于营销话术而非架构，直接排除（§6.2 有完整论证）。

**对团队的执行含义**：MVP 的验收口径只有两个 App，没有"网页版先上"的退路。

### 2.2 客户端技术选型

| 方案 | 结论 | 理由 |
| --- | --- | --- |
| **Flutter（选定）** | ✅ | 一套 Dart 代码覆盖双端 UI；自绘引擎在"万级缩略图瀑布流"上滚动稳定性好；`ffi` 可直接调 libsodium/BLAKE3；相册、后台传输、加密落盘这类重活通过 MethodChannel/FFI 下沉原生，不牺牲能力 |
| React Native | ❌ | 新架构迁移期的不确定性；大列表 + 手势密集的相册 UI 需要大量原生补齐，收益低于 Flutter |
| 纯原生双端 | ❌ | 能力上限最高，但人力 ×2。团队只有 1 名移动端，等于砍掉一半功能 |
| Kotlin Multiplatform + Compose | ❌ | iOS 侧图像/相册生态与稳定性不足以支撑"唯一形态是手机"的产品 |

**Flutter 里的固定搭配**（避免团队各写一套）：

- 状态管理：Riverpod（编译期安全的依赖注入，禁止全局单例散落）
- 本地库：Drift（SQLite，类型安全 + 可迁移），单写队列
- 密码学：`flutter_sodium`（libsodium）—— XChaCha20-Poly1305 secretstream、Argon2id、HKDF
- 哈希：BLAKE3（FFI），不可用时回退 SHA-256
- 原生通道：iOS `PhotoKit` + `URLSession(background)` + `CryptoKit` 兜底；Android `MediaStore` + `WorkManager` + `ForegroundService`

### 2.3 服务端技术选型

| 层 | 选型 | 理由 | 排除的方案 |
| --- | --- | --- | --- |
| 语言 | Go 1.22+ | 上传会话是长连接 + 高并发小请求；单二进制部署；团队学习成本低 | Node（CPU 密集校验与流式处理偏弱，依赖体积大）、Java（部署与内存开销重） |
| HTTP | `chi` + 手写 DTO | 路由简单，DTO 手写反而比代码生成更可控 | gRPC（移动端弱网下 HTTP/2 语义与调试工具链反而更麻烦） |
| 数据访问 | `pgx` + `sqlc` | SQL 显式可见，性能可预测 | ORM（隐藏 N+1 与隐式事务，评审不可见） |
| 数据库 | PostgreSQL 16 | 元数据关系清晰；`jsonb` 存可变 EXIF；行级安全可做租户隔离兜底 | MySQL（JSON 与索引表达力弱）、MongoDB（事务与约束能力不足） |
| 对象存储 | S3 兼容（云厂商 OSS/COS 或 MinIO） | 只存不透明密文，可用最便宜的存储层；密文可直接走 CDN | 自研存储（可靠性成本远超收益） |
| 缓存/限流 | Redis | 令牌桶、presign 计数、幂等键 | 内存缓存（多副本不一致） |
| 队列 | **MVP：PG outbox 表 + worker 轮询** | 峰值极低，少一个中间件少一类故障 | Kafka（过重）、RabbitMQ（运维成本 > 收益）；Phase 2 若 > 200 msg/s 再迁 NATS JetStream |

---

## 3. 用户视角：这套设计对你意味着什么

> 这一节是可以直接搬进产品页/帮助中心的表述，用于校验"技术决策是否翻译成了用户能感知的承诺"。

1. **"我们看不到你相册里的照片"。** 照片在你手机上加密再上传，密钥只在你和成员的设备上。服务器存的是乱码，我们的工程师拿到的也是乱码。
2. **"相册密码是我们也打不开的锁"。** 密码不上传、不校验，只在你手机上把相册密钥解出来。所以你换手机、换网络，密码都只在你手里；同样，密码丢了我们也帮不了你猜。
3. **"但密码不是唯一钥匙"。** 你自己的账号（口令 + 恢复码）永远能打开自己创建的相册——忘记相册密码可以直接重设，不会丢数据。密码是"给别人的额外入口"，不是"你唯一的路"。
4. **"把密码给出去，等于让'拿到密码的任何人'都能只读看"。** 我们无法知道是张三还是李四在用这个密码，也无法只收回其中一个人——要收，只能改密码，而且改之前他已经下载的照片收不回来。
5. **"成员有两种：能看、能看+能传"。** 移出成员后他看不到之后新增的内容，已经看过的收不回来。
6. **"删相册 = 删里面所有照片"。** 相册是容器，删相册会连同素材一起进回收站。这一步我们会让你再确认一次。
7. **"换手机能拿回来 / 手机丢了也有边界"。** 新手机登录 + 口令即可恢复；恢复码是忘记口令时的后路。手机丢了，我们能让它再也拿不到新内容，但已经存到它里面的照片收不回来。
8. **"删除是真删除"。** 回收站保留 30 天，之后原图、预览图、密钥记录一起消失，我们不会偷偷留一份。
9. **"出问题时不问你要照片"。** 客服只需要一个资源编号（16 位），永远不需要你上传照片或截图；相册里的内容我们本来也看不到。

---

## 4. 系统总体架构

### 4.1 逻辑分层

```
┌──────────────────────────── 客户端（iOS / Android） ────────────────────────────┐
│  UI 层        时间轴 / 浏览 / 回收站 / 上传中心 / 设置                            │
│  领域层       资产(Asset) · 变体(Variant) · 上传事务 · 删除/恢复 · 配额           │
│  同步引擎     扫描 → 指纹 → 加密 → 分片上传 → 提交 → 对账（§5）                  │
│  加密层       MK 解封 · UK/AK 解封 · FK 派生 · secretstream 流式加解密（§6.3）      │
│  本地存储     Drift(SQLite) 元数据 · 缩略图缓存 · 待传队列 · 断点记录              │
│  密钥存储     Keychain / Keystore（设备KEK，硬件保护）                            │
│  原生通道     PhotoKit / MediaStore · URLSession(background) / WorkManager        │
└───────────────────────────────────┬──────────────────────────────────────────────┘
                                    │ HTTPS(TLS1.3 + Pinning) / 直传(预签名)
┌───────────────────────────────────▼──────────────────────────────────────────────┐
│ 数据面 Data Plane                                                                 │
│  API 网关/限流  →  Auth │ Upload │ Asset/Sync │ Album │ Account │ Delivery(签名)  │
│                     │        │           │              │            │             │
│  Worker（同仓独立进程）: 校验 · 回收站到期清理 · 去重引用计数 · 导出打包 · 审计落盘 │
└──────────┬──────────────────────┬─────────────────────┬──────────────────────────┘
           │                      │                     │
   ┌───────▼────────┐    ┌────────▼────────┐   ┌────────▼─────────┐
   │ PostgreSQL 16  │    │ Redis           │   │ 对象存储 S3兼容   │
   │ 元数据/密钥封装 │    │ 令牌桶/幂等/缓存 │   │ 密文对象（不透明）│
   │ 审计（append）  │    │                 │   │ + CDN 边缘缓存    │
   └────────────────┘    └─────────────────┘   └──────────────────┘

┌──────────────────────── 控制面 Control Plane（网络隔离） ───────────────────────┐
│  Admin API（无内容视图能力，仅元数据）· 工单/审批 · 审计查询 · 功能开关 · 指标    │
└─────────────────────────────────────────────────────────────────────────────────┘
```

**关键点**：对象存储里**没有任何可被平台解读的内容**。因此"存储面"可以被当成一个不可信的黑盒来运维——它泄露 = 密文泄露，不 = 照片泄露。这是整个架构最重要的性质：**信任边界被压缩到"客户端 + 用户口令"两处**。

### 4.2 模块职责与边界

| 模块 | 职责 | 明确不做 |
| --- | --- | --- |
| `api/auth` | 注册、登录、刷新、设备注册/吊销、恢复流程、KDF 参数下发 | 不做口令重置（做不到，见 §6.3.4） |
| `api/album` | 相册 CRUD、成员生命周期与权限、AK 信封与密码信封中转、epoch 轮换的原子提交、ACL 与访问审计 | 不持有任何 `AK`、不校验密码、不代做信封、不判断内容 |
| `api/keys` | 存取**密文**密钥封装（MK 的 pw/recovery 封装、设备封装） | 不做任何解密，不做密钥派生 |
| `api/upload` | 创建上传事务、签发预签名 URL、完成/中止、秒传判定 | 不接收明文，不落盘中转（客户端直传对象存储） |
| `api/asset` | 批量提交元数据、查询、软删/恢复/彻底删除、增量同步游标 | 不做缩略图生成（无密钥） |
| `api/account` | 配额、导出任务、注销 | 不做"平台代管数据" |
| `worker` | 上传完整性校验、回收站到期清除、引用计数回收、导出打包、审计归档 | 不做内容处理（无密钥） |
| `admin` | 元数据查询、封禁、工单、审计检索 | 不看内容、不导出内容、不代持密钥 |
| `client/sync` | 扫描差异、加密、分片、重试、对账、本地空间管理 | 不做静默删除本地文件 |
| `client/crypto` | MK 解封/FK 派生/流式加解密/恢复码处理 | 不把明文密钥写入日志、剪贴板、崩溃上报 |

### 4.3 为什么是模块化单体

- 一次上传涉及 `upload`→`asset`→`worker` 三段状态机，拆成微服务意味着三处分布式事务与补偿逻辑；当前团队规模无法承担这份运维税。
- **模块边界用代码结构表达**：`internal/auth`、`internal/upload` 等包之间只允许通过 `internal/port` 定义的接口调用，禁止跨包直接读对方表。这条在评审时是可检查的（见 §12.3 红线 R4）。
- 演进路径：当某个模块的 QPS 或发布节奏显著独立时（先会是 `upload` 或 `delivery`），按包边界原样拆进程即可，不需要重写。

### 4.4 缩略图/预览模块的特殊位置（E2EE 的直接后果）

这是本架构中最容易被忽略、也最容易做错的地方：

```
传统云相册：客户端上传原图 → 服务端解码 → 生成缩略图/预览 → 存三份 → 服务端可看全部内容
本方案    ：客户端解码 → 生成 缩略图/预览 → 各自独立加密 → 上传三份密文 → 服务端全程不可见
```

| 变体 Variant | 生成方 | 规格（MVP 建议） | 典型密文大小 | 用途 |
| --- | --- | --- | --- | --- |
| `thumb` | 客户端 | 长边 320px，WebP/AVIF q≈70 | 10–20 KB | 时间轴网格（滚动主用） |
| `preview` | 客户端 | 长边 1600px，WebP q≈80 | 120–350 KB | 点开大图先显示、快速滑动 |
| `original` | — | 原始字节，不做任何转码 | 原大小 | 下载/导出/原图查看 |
| `video_poster` | 客户端 | 视频首帧 1600px | 100–300 KB | 视频封面（MVP 视频只此一档） |

**代价与取舍（如实记录）**：

- 客户端 CPU/电量成本上升：生成三档图 + 三次加密，中端机单张约 80–200 ms；用批处理 + 限流（充电/Wi-Fi/空闲时加密）缓解。
- 服务端失去"后台重算缩略图"的能力：规格一旦上线就不能改，改动只能靠客户端本地重生成再上传（Phase 2 提供"重建派生图"任务，密钥在手才能做）。
- **收益是不需要信任任何服务端代码就能保证隐私**，这是产品的立身之本，值得付这个代价。

**被排除的方案**：服务端持有"派生密钥"以便生成缩略图 —— 一旦持有，就等于持有内容访问权，E2EE 名存实亡，排除。

### 4.5 读路径数据流

```
用户滑动时间轴
  └─ 本地 SQLite 查元数据（按 taken_at 倒序，分页）
       └─ 本地缩略图缓存命中？ ──是──> 直接渲染
                 │否
                 └─ 批量请求 GET /v1/assets:batch-urls（一次最多 50 个 thumb）
                      └─ 服务端返回短时预签名 GET URL（≤10 分钟，绑定单个对象）
                           └─ 可从 CDN 边缘直接取密文（CDN 只缓存密文，安全）
                                └─ 客户端解密 → 落本地加密缓存(按需) → 渲染
点开大图
  └─ 先渲染 preview（已有缓存则秒开）
       └─ 并行申请 original 的预签名 URL，流式下载 + 流式解密
            └─ 边下边显示（decrypt-stream），不落整份明文临时文件
```

**注意**：预签名 URL 只授予**单个对象、单次方法、短时效**。CDN 缓存的是密文，即使 URL 泄露，攻击者拿到的也是无法解密的字节；但仍用短时效把"元数据关联"风险压到最低。

---

## 5. 上传与同步链路

### 5.1 端到端流程

```
① 定位相册  素材必属一个相册（新拍摄落在当前相册，或用户指定的相册；首装默认"我的相册"）
② 指纹      读取文件流 → BLAKE3 明文哈希
③ 派生      dedupeTag = HMAC(HKDF(AK_e,"dedupe"), hash)；FK = HKDF(AK_e,"fk"||hash)
            → secretstream 流式加密到临时文件（8KB→64KB 分块）→ ciphertextSize/ciphertextSha256
            ※明文哈希与明文都不出设备
④ 申请      POST /v1/uploads:batch {albumId, keyEpoch, items[]}（最多 50 个）
            ├─ 同相册同 epoch 已有同 ciphertextSha256 → reused=true（秒传，跳到 ⑥）
            └─ 否则返回 uploadId + 每片预签名 PUT URL（或单 PUT）
⑤ 直传      客户端 PUT 到对象存储（不经过业务服务器，零中转带宽）
⑥ 完成      POST /v1/uploads/{id}/complete {parts:[{n,etag}]}
            ├─ 服务端 CompleteMultipartUpload + HEAD 校验大小
            └─ 校验 x-amz-checksum-sha256 与声明一致（不一致 → 删除对象，返回失败）
⑦ 提交      POST /v1/assets:batch {albumId, keyEpoch, assets:[{assetId, meta, files:[{variant,
            storageKey, wrappedFk}]}]}（幂等，可重放）
            ├─ 校验调用者是该相册 active 成员且 role ∈ {owner, upload}
            ├─ 校验 keyEpoch == albums.key_epoch，否则 ALBUM_EPOCH_STALE（只重封 FK，不重传）
            └─ 写资产 + 每个变体一条 FK 信封（用 AK_epoch 包裹）
⑧ 对账      客户端把本地状态置为 backed_up；周期任务比对服务端 sync 游标补齐漏网
```

**为什么"直传对象存储"是硬要求**：中转会让 API 层成为带宽瓶颈与成本中心（同一份字节要进出两次），并且多一跳就多一个可读取明文的位置（虽然是密文，但少一处暴露面）。

**为什么没有"个人域信封"**：素材从出生就属于相册，上传者本人也是该相册的成员（owner 或 upload），读权限由 `AK` 提供，不需要再包一份"我自己的"信封。**把素材移动到另一个相册不在 MVP**：技术上只需用目标相册的 `AK` 重封一遍 `FK`（不重传字节），但它会引入"资产归属变更 + 两端配额结算"的语义，与"相册即容器"的简单心智冲突，留到 Phase 2 再评估（§10.2）。

### 5.2 断点续传

| 层 | 机制 |
| --- | --- |
| 对象存储 | S3 Multipart Upload：分片 ≥5 MB（末片除外），服务端保存 `s3_upload_id`；未完成分片由生命周期规则 7 天自动清理，避免垃圾计费 |
| 客户端 | 本地记录 `(assetId, variant, uploadId, 已完成分片号, etag)`，进程被杀/重启后按记录续传，不重传已完成分片 |
| 会话过期 | 预签名 URL 15 分钟有效；`uploadId` 保留 24 小时，过期后客户端重新申请（分片已传的仍然保留，只需重签 URL） |
| 幂等 | `assetId` 由客户端生成，重复 `complete`/`assets:batch` 均返回相同结果，不产生重复资产 |

**iOS 特殊的坑**（必须在设计期写清楚，否则会在联调期爆炸）：

- 后台传输必须用 `URLSession` 的 background configuration，且**请求体必须是文件**（不能是内存流）。因此分片加密产物先落盘到 App 的临时目录。
- App 被系统终止后，后台会话由系统进程继续执行；回调在 App 下次启动时投递（`handleEventsForBackgroundURLSession`），**所以状态机必须能从磁盘恢复，不能依赖内存状态**。
- 系统不保证何时执行；"上传完成"只能承诺"在系统允许的窗口内尽力推进"，产品文案不能说"关掉 App 也会传完"。

**Android**：`WorkManager` + `ForegroundService`（`dataSync` 类型，带常驻通知）。厂商 ROM 的省电策略会杀后台，需要引导用户加入"允许后台运行"白名单；这是运营层面的必要动作，不是技术能完全解决的。

### 5.3 弱网策略

| 参数 | 策略 |
| --- | --- |
| 分片大小 | 自适应 5 / 8 / 16 MB：按最近 10 片吞吐 EWMA 调整；吞吐 < 500 KB/s 固定 5 MB |
| 并发 | 1–3 个分片并发（默认 2），蜂窝网络降为 1 |
| 重试 | 指数退避 1s → 2s → 4s … 上限 5 min，带 ±20% 抖动；单片最多 6 次，超出则整单标记"待重试"，不阻塞队列 |
| 协议 | HTTP/2 多路复用；开启 `Expect: 100-continue` 避免无效请求体 |
| 断网感知 | 网络状态变化即暂停/恢复；不做"猜" |
| 用户控制 | "仅 Wi-Fi 上传"（默认开）、"仅充电时上传"、单任务暂停/取消、通知栏真实进度（含已完成/总数/字节） |
| 优先级 | 新拍摄（最近 7 天）> 历史批量 > 派生图重建；小文件（缩略图）优先于大视频，保证用户尽快看到"已备份"标记 |

### 5.4 去重（这是隐私敏感区，需要精确设计）

**问题的本质**：去重依赖"识别两个文件相同"，而"相同"这件事本身就是信息。经典的服务端全量哈希（convergent encryption）会被"确认攻击"利用——攻击者持有某张图，就能问服务端"你有这张图吗"。放在私人影像场景，这可能暴露"某人是否拥有某张照片"。

**本方案（相册域 + epoch 域双重隔离）**：

```
dedupeTag  = HMAC-SHA256(k_dedupe_e, BLAKE3(明文))   // k_dedupe_e = HKDF(AK_e, "dedupe")
FK         = HKDF(AK_e, "fk" || BLAKE3(明文))        // 确定性文件密钥（同一 epoch 内稳定）
nonce      = HKDF(AK_e, "nonce" || BLAKE3(明文))     // 确定性 nonce
```

- **为什么是相册域而不是用户域**：素材必属相册，"用户域"已经没有实体承载；而且相册域更严格——同一用户的两个相册之间也互相不可比。
- **同相册、同 epoch 内秒传**：两名成员上传同一张图，或同一成员多设备重复备份，得到完全相同密文 → 服务端按 `(album_id, dedupe_tag)` 命中 → 不上传字节。
- **跨相册不可比**：`AK` 不同 → tag 不同 → 服务端无法关联"两个相册里有同一张图"。这是比用户域更强的隐私性质。
- **跨 epoch 不可比**：rekey 后新上传的同图不会被秒传（tag 随 `AK` 变了）。代价是少量重复对象；收益是**轮换永远不需要重加密内容**。
- **明文哈希不出设备**：服务端只见 HMAC 后的 tag。
- **确定性加密的安全边界**：让"同明文 → 同密钥 → 同 nonce → 同密文"。nonce 复用只发生在"同一密钥 + 同一明文"，密文完全相同，不构成 AEAD 的 nonce 复用漏洞；影像文件熵高，也不存在低熵明文可枚举的问题。
- **`FK` 与 `AK` 的关系**：`FK` 是一个**固定值**（由 epoch 密钥派生），信封是对这个值的密封。所以轮换或 epoch 冲突时，重新封装同一个 `FK` 即可，**内容密文一行都不用动**（§8.4.3）。
- **限制**：`AK` 轮换后去重索引自然按 epoch 分段，无需重建；旧 epoch 的 tag 与对象继续可用。

### 5.5 大量小文件场景（真实用户首次备份 2 万张照片）

这是最容易把系统打挂的场景，逐条应对：

| 问题 | 措施 |
| --- | --- |
| HTTP 请求数爆炸（每图 3 个变体 × 4 次请求 = 24 万次） | ① 批量签发：`uploads:batch` 一次 50 个；② 批量提交：`assets:batch` 一次 100 个；③ 小文件（< 1 MB）一律单 PUT，不走 multipart |
| 服务端 presign 成为 CPU 热点 | presign 无 IO，但需限流：每用户 20 req/s，令牌桶；超限直接 429 + `Retry-After`，客户端退避 |
| SQLite 写放大 | 单写队列 + 事务批提交（每 50 条或 200 ms 一次）；WAL 模式 |
| 内存溢出 | 扫描/加密全程流式，任何单文件不整份读入内存；缩略图解码用采样解码（`inSampleSize` / `CGImageSourceCreateThumbnailAtIndex`） |
| 对象存储热分区 | 对象 key 前缀按 `a/{aid前2位}/{aid}/{yyyymm}/` 打散，避免同一前缀高并发写 |
| 电量和发热 | 加密与解码任务在"充电 + 空闲"时提高并发，否则降到 1 并发；单次批处理上限 500 张后主动休眠 |
| 首次备份体验 | 不阻塞 UI；提供"整体进度 + 预计剩余项数"；先传 thumb（用户先看到"已备份"），再补原图 |

---

## 6. 隐私与安全设计（核心）

> 这一章不是"附加的安全章节"，第 4、5、7 章的每一个结构选择都由本章的威胁模型推导出来。阅读顺序建议：先看 6.1 威胁模型，再看 6.2 的 E2EE 决策，其余各项都是它的推论。

### 6.1 威胁模型

| # | 威胁 | 现实场景 | 缓解手段 | 残留风险（如实记录） |
| --- | --- | --- | --- | --- |
| T1 | 平台运维"顺手看一眼" | 值班工程师查数据 | 服务端只有密文，**技术上无法解密** | 无（这是架构强制，不依赖制度） |
| T2 | 数据库/对象存储整体泄露 | 配置失误、漏洞、内鬼 | 内容 E2EE；元数据最小化；对象桶一律私有 + 禁止公共读 | 元数据泄露（何时拍了多少张、设备型号、粗粒度地点） |
| T3 | 云厂商内部访问 | 存储介质被拷走 | E2EE + 服务端静态加密（SSE）双层 | 无内容风险 |
| T4 | 传输劫持 | 公共 Wi-Fi 中间人 | TLS 1.3 + 证书 Pinning + 预签名 URL 短时效 | 降级攻击（Pinning 已覆盖） |
| T5 | 设备丢失 | 手机被捡到 | 设备 KEK 存 Keychain/Keystore（硬件保护）；远程吊销；下次联网本地擦除 | 已离线的丢失设备上的已缓存明文，无法远程销毁 |
| T6 | 账号被盗（口令泄露） | 撞库、钓鱼 | Argon2id 强 KDF + 短时 token + 刷新令牌旋转 + 异地登录二次验证 + 一键全设备下线 | 口令泄露 = 该账号可见的相册全部泄露（口令即密钥模型的必然，已明示） |
| T7 | 服务端被入侵后持久化 | 拿到 DB + 存储 | 无 MK、无 UK 私钥、无 AK、无 FK、无明文；拿到的是密文与封装 | 可删除数据（可用性攻击），不能读取 |
| T8 | 内部人员批量导出 | 离职前拖库 | 控制面网络隔离 + 无内容导出能力 + 导出操作双人审批 + 审计 | 元数据可导出（受审计约束） |
| T9 | 供应链投毒（SDK/依赖） | 第三方分析 SDK 上传相册 | 零第三方分析 SDK；依赖锁定 + 校验和；崩溃上报自建且脱敏 | 客户端本身被攻破则无解（终端信任是边界） |
| T10 | 监管/司法调取 | 收到协查函 | 只能提供元数据；无法提供内容（客观不能） | 需法务提前沟通"技术不可行"这一事实 |
| T11 | 相册密码被转发给非预期的人 | 密码在群里传开、截图外流 | 密码只包裹 `AK`，不绑定身份；服务端只记录"哪个账号解锁过" | **无法识别是谁、无法按人撤销**；只能整体改密码，且改之前已下载的内容收不回（§8.5.4） |
| T12 | 离线暴力破解相册密码 | 合法账号拉一次信封，之后本地无限穷举 | Argon2id 高成本（128 MiB / t=4，中端机约 1.5 s/次）+ 口令强度下限 + 信封下发限流与审计 | 拿到信封后离线猜测不可阻止：安全性**完全取决于口令熵**（§8.5.3） |
| T13 | 弱口令被猜中 | 用生日、手机号、"123456" 当密码 | 本地强度校验（zxcvbn ≥ 3）+ 一键生成 6 词口令 + 常见口令表拒绝 | 用户执意设弱口令时无解，只能阻断 + 提示风险 |
| T14 | 密码访客批量抓取并外传 | 解锁后逐张下载转存 | 只读 ACL + 访问审计 + 单账号对该相册的签名 URL 限流 | **只读 ≠ 防复制**：内容被看到就可能被转存 |
| T15 | 删除相册被误解为"只是退出" | 手滑删掉整册素材 | 删除二次确认 + 回收站 30 天 + 文案明确"相册是容器" | 30 天后不可恢复（这是设计意图，不是缺陷） |

**明确不在威胁模型内**：具备 root/越狱权限且已安装恶意软件的设备、用户主动把恢复码发给他人、用户自己截图外泄。这些无法通过架构解决，在隐私政策中说明边界。

### 6.2 是否采用 E2EE：决策与完整论证

**决策：采用，且作为不可协商的架构前提。**

| 方案 | 平台能否看内容 | 缩略图/预览 | 口碑风险 | 结论 |
| --- | --- | --- | --- | --- |
| A. 服务端加密存储（SSE + KMS 托管密钥） | 能 | 服务端生成，体验最好 | "承诺不看"型，一旦出内鬼事件即毁灭 | ❌ |
| B. 客户端加密，但密钥托管在服务端（HSM） | 能（HSM 可解） | 服务端可生成 | 同上，且更容易被误解为 E2EE（更危险） | ❌ |
| **C. 真 E2EE：密钥仅存于客户端与用户口令/恢复码** | **不能** | **客户端生成** | 必须接受"忘记口令不可恢复"，需产品教育 | ✅ |
| D. 混合：原图 E2EE，缩略图服务端可解（便于分享/搜索） | 部分能 | 服务端生成 | 缩略图即隐私，等于 A | ❌ |

**为什么排除 B 的理由要写清楚**：B 在技术上是"平台有能力但不看"，这类架构的失败模式不是"被入侵"，而是"内部人员"和"合规调取"。对私人影像（含证件、病历、亲密照）而言，一旦发生就是不可挽回的品牌死亡。C 把"我们不看"升级为"我们看不了"，这是唯一能对外验证的承诺（可开源客户端加密库、可第三方审计协议）。

**E2EE 对功能的真实代价**（不粉饰）：

| 功能 | 影响 | 本方案处理 |
| --- | --- | --- |
| 缩略图/预览 | 服务端不能生成 | 客户端生成（§4.4），代价是首次备份耗电与 CPU |
| 服务端转码（视频） | 不能做 | MVP 只上传原视频 + 客户端生成封面；不提供在线转码/多码率 |
| 以图搜图 / 人脸聚类 / OCR | 不能服务端做 | MVP 不做；Phase 2 用**端侧**模型算特征，只把加密索引上传（服务端仍是盲的） |
| 回收站 | 服务端无法"预览回收站内容" | 不需要——回收站列表本身就由客户端解密展示，服务端只需保留对象与封装 30 天 |
| 相册成员与权限 | 需组密钥 + 成员生命周期 | 组密钥 `AK`（按 epoch 轮换）+ 身份密钥 `UK` 分发，服务端仍无解密能力（§8.4） |
| 相册密码（非成员只读） | **服务端无法校验密码**，只能把密文信封交出去 | 密码仅参与客户端解锁（§8.5）；代价是平台做不了在线口令风控、也无法按人撤销 |
| 内容审核 | **平台无法扫描内容** | 明确不在平台能力范围内，写入用户协议；但平台可按 assetId 定向删除对象（无需解密），满足"删除特定内容"类要求 |
| 客服排障 | 不能看用户照片 | 只用 assetId + 客户端诊断日志（不含内容、不含路径） |
| 口令找回 | 不能重置 | 恢复码机制 + 明确的不可恢复声明 |

**最后一个代价必须上会讨论**：平台不具备内容审核能力，在部分司法辖区可能带来合规争议。这是选择 C 的固有风险，需法务在 MVP 上线前给出书面意见；技术上无法既"平台不可见"又"平台可审核"，二者只能选一。我们的选择是前者，并接受由此产生的监管沟通成本。

### 6.3 加密体系（算法与密钥层级）

#### 6.3.1 算法选型

| 用途 | 算法 | 参数 | 说明 |
| --- | --- | --- | --- |
| 内容加密 | XChaCha20-Poly1305（libsodium `secretstream`） | 分块 64 KB（弱设备 8 KB） | 24 字节随机 nonce 前缀，抗 nonce 复用；支持流式，边下边解 |
| 口令派生（认证） | Argon2id | m=64 MiB, t=3, p=1 | 与 MK 派生用**不同 salt 与不同 info**，域分离 |
| 口令派生（主密钥） | Argon2id | m=128 MiB, t=4, p=1 | 只在登录/解锁时算一次，结果留在内存（secure memory） |
| 口令派生（相册密码） | Argon2id | m=128 MiB, t=4, p=1 | 每相册独立 salt；**一次派生可解开该相册全部 epoch 的信封** |
| 相册密钥 AK | 32B CSPRNG 随机 | 按 epoch 轮换 | 包裹 FK、加密相册名，并被密码 `KEK_pw` 包裹（可选） |
| 密钥派生 | HKDF-SHA256 | 每次带不同 `info` 标签 | 所有子密钥来源唯一 |
| 内容指纹 | BLAKE3（回退 SHA-256） | 256 bit | 只在本机使用，不上传原值 |
| 去重标签 | HMAC-SHA256 | key = `k_dedupe_e`（相册 epoch 域） | 跨相册不可比 |
| 身份密钥对 | X25519（UK） | — | 用于接收相册密钥信封，不做签名 |
| 传输 | TLS 1.3 + 证书 Pinning（叶子或中间 CA） | — | 拒绝降级到 1.2 |

**国密合规预留**：`alg` 字段（见 §7.2 `asset_files.alg`）用于标识算法套件（`xchacha20p1305-1` / `sm4gcm-1`）。若后续需要满足商用密码合规要求，可新增 SM4-GCM + SM3 + SM2 套件，客户端按套件标识处理；**架构上不做双套件并行兼容逻辑**（新装用户直接用新套件，历史数据在密钥轮换任务中迁移）。

#### 6.3.2 密钥层级

```
        用户口令 P                                  恢复码 R（24 词 / 32 字节）
            │                                              │
   Argon2id(salt_auth)                            HKDF("recovery")
            │                                              │
        AuthKey  ──► 服务端存 HMAC(pepper, AuthKey)      KEK_rec
            │            （服务端永不见 P）                  │
            │                                              │
   Argon2id(salt_mk)                                       │
            │                                              │
        KEK_pw ────┐                          ┌─────── KEK_rec
                   ▼                          ▼
            ┌──────────────────────────────────────────────┐
            │  MK（32B 随机，用户层根密钥）                    │  ← 服务端只见两个封装密文
            └──────────────────────────────────────────────┘
                   │ 包裹 UK_priv
                   ▼
            ┌──────────────────────────────────────────────┐
            │  UK（用户身份密钥对 X25519）                    │  ← 公钥公开，私钥只存密文
            └──────────────────────────────────────────────┘
                   │ 用成员 UK 公钥做 ECIES 包裹
                   ▼
       ┌────────────────────────────────────────────────────┐
       │  AK_e（相册密钥，32B 随机，按 epoch 轮换）             │  ← 每成员每 epoch 一条信封
       └────────────────────────────────────────────────────┘
            │                     │                        │
   包裹 FK（每变体）        加密相册名 name_ct      被 KEK_pw_album 包裹（可选）
            │                     │                        ▼
            ▼                     ▼              album_password_envelopes
   FK = HKDF(AK_e,"fk"||hash)  （服务端看不到名字）   （非成员只读入口）
            │
   XChaCha20-Poly1305
            ▼
   thumb / preview / original 三份密文（对象存储）
```

**关键性质**：

- 服务端持有的只有：`MK` 的两个密文封装、`UK` 私钥封装、每个成员每 epoch 的 `AK` 信封、每个变体的 `FK` 信封、可选的相册密码信封。**没有用户口令（或恢复码）与相册密码，任何一条都解不开。**
- `MK` 是用户层根密钥：解锁一次即可解出 `UK`，再用 `UK` 解各相册历次 `AK`；超过 5 分钟无操作自动清除并要求重新解锁。
- `AK` 是相册层根密钥：**成员走 `UK`，密码访客走 `KEK_pw_album`，两条路径互不依赖**（一条断不影响另一条）。
- **关键不变式：相册密码永远不是数据的唯一钥匙。** owner 必然持有一份 `UK` 信封，所以忘记相册密码只会失去"那条密码路径"，不会丢数据（§8.5.2）。
- 服务端**不存** `AuthKey` 原文，只存加 pepper 的 HMAC，即使 DB 泄露也无法直接重放登录。

#### 6.3.3 新设备如何拿到 MK（自举流程）

```
新设备：输入邮箱 + 口令
  ├─ GET /v1/auth/kdf-params?email=… → {salt_auth, salt_mk, argon2 参数}（salt 非秘密；对不存在邮箱返回随机值，防枚举）
  ├─ 本机算 AuthKey → 登录 → 拿到 accessToken
  ├─ GET /v1/keys/me → {mkEnvelopePw, mkEnvelopeRecovery, ukPub, ukPrivWrapped}
  ├─ 本机算 KEK_pw → 解封 mkEnvelopePw → MK（内存）
  ├─ 用 MK 解封 ukPrivWrapped → UK 私钥（内存）
  ├─ 写"本机解锁材料"（设备 KEK 保护，见 §6.4），此后走生物识别免密进入
  └─ 逐相册 GET /albums/{id}/keys → 用 UK 解各 epoch 的 AK 信封 → 缓存
```

**设备不再持有独立的密钥信封**：设备身份只用于 token 绑定与吊销。这样"换机/多设备"不涉及任何密钥重封装，只涉及一次 UK 解封；设备丢失的处置也因此简化为"吊销 + 改口令"，而不是"逐设备补信封"。

#### 6.3.4 设备丢失后的恢复方案

| 场景 | 处置 | 用户可感知的结果 |
| --- | --- | --- |
| 手机丢失，仍记得口令 | 新设备登录（口令即可，无需旧设备）→ 在"设备管理"吊销丢失设备 | 丢失设备下次联网时 token 失效，客户端**主动清除本地密钥与缓存**（远程擦除指令） |
| 手机丢失 + 忘记口令 | 用 24 词恢复码登录 → 设新口令（重新封装 MK）→ 吊销旧设备 | 数据全在，口令已换 |
| 口令与恢复码都丢失 | **无法恢复** | 产品必须在多处置入该警告：注册时、设置恢复码时、导出时 |
| 怀疑口令已泄露 | 改口令（重新封装 MK，`UK` 不变）+ 一键全设备下线 | 攻击者失去未来登录能力；**已下载到其设备的明文无法收回**（如实告知） |
| 忘记某个相册的密码 | **不是"恢复"问题**：owner 用自己的账号身份直接重设密码（§8.5.2） | 相册内容完好，旧密码立即失效；这不是后门，因为 owner 本来就有 `UK` 信封 |
| 手机丢失且本人是若干相册的成员 | 吊销设备 → 改口令 → 怀疑身份密钥泄露时轮换 `UK` → 建议各相册 owner rekey | 旧设备读不到**新**内容；已缓存内容无法远程销毁。**单纯轮换相册密钥对"当前成员的失窃设备"无效**（§8.7.1） |

**恢复码设计**：32 字节 CSPRNG → Crockford Base32（52 字符，分 8 组）或 24 词 BIP39 中文词表（更易抄写，推荐后者）。只在生成时显示一次，可随时重新生成（重新生成会使旧恢复码失效）。服务端存 `mkEnvelopeRecovery` 密文，**安全性等价于恢复码本身的保管**，这是刻意接受的设计：它把"忘记口令"从"必然丢数据"变成"依赖一张纸"。

### 6.4 传输与存储加密

| 层 | 措施 | 说明 |
| --- | --- | --- |
| 传输 | TLS 1.3 强制；HSTS；证书 Pinning（SPKI pin，保留 2 个备用 pin 以便轮换）；禁用弱套件与重协商 | 预签名 URL 的域名同样要求 HTTPS |
| 预签名 URL | 有效期 ≤15 min（上传）/ ≤10 min（下载）；绑定单对象 + 单方法；不携带用户身份信息 | 泄露窗口极小 |
| 服务端静态加密 | 对象存储 SSE（云 KMS 或 MinIO SSE-S3）；数据库磁盘加密；备份加密 | **这是第二层，不是替代**：它防"介质被偷"，不防"运维有权限"。E2EE 才防后者 |
| 密钥管理（服务端侧） | KMS 管 SSE 密钥与 JWT 签名密钥；应用通过实例角色短期凭证访问，禁止静态 AK | 密钥与数据权限分离 |
| 客户端本地 | 缩略图缓存加密（设备 KEK 包裹的本地数据密钥）；待传明文临时文件在使用后立即 `unlink` 并覆写 | iOS Data Protection `NSFileProtectionComplete` |

### 6.5 账号鉴权

| 项 | 设计 | 理由 |
| --- | --- | --- |
| 注册 | 邮箱（或手机号）+ 口令；客户端算 `AuthKey` 上传 | 服务端不见口令原文 |
| 口令策略 | 长度 ≥ 10，禁止常见口令表（本地校验，不上传口令做服务端校验以免泄露长度特征）| 强 KDF 已承担主要防护 |
| Access Token | JWT（EdDSA 签名），TTL 15 min，含 `uid`、`deviceId`、`scope` | 短时效降低泄露影响 |
| Refresh Token | 不透明随机串，TTL 30 天，**旋转式**（每次刷新即失效旧的），哈希后存库，绑定 deviceId | 盗用即触发"重放检测"→ 全设备下线 |
| 设备绑定 | 每个 token 绑定 deviceId；设备被吊销即全部失效 | 支撑"丢失设备远程失效" |
| 敏感操作 | 修改口令、吊销设备、注销、导出：需重新验证口令（一次性 proof）+ 二次确认 | 防"手机被短暂拿到" |
| 防爆破 | 每账号 5 次/15 min，IP + 账号双维度；失败延迟（恒定时间返回） | 配合 Argon2id 成本已足够 |
| 会话上限 | 10 台设备，超出需用户选择吊销 | 防止无限扩散 |

### 6.6 数据最小化

| 数据 | 是否收集 | 说明 |
| --- | --- | --- |
| 照片/视频内容 | 仅收集**密文** | 平台永不可读 |
| 原始文件名 | ❌ 不上传 | 文件名常含"身份证""体检报告"等信息，泄漏面大且对功能无用 |
| 明文哈希 / 明文大小 | ❌ 不上传（只上传 HMAC 去重标签 + 密文大小） | 密文大小 ≈ 明文大小 + 固定开销，用于配额与校验 |
| EXIF 全部字段 | ❌ 不整体上传 | 只提取白名单：`takenAt`（拍摄时间）、`orientation`、`width/height`、`durationMs`、`mediaType` |
| GPS 精确坐标 | ⚠️ 用户可选，默认**不上传** | 提供开关："记录拍摄地点（城市级）"。若开启，只上传 geohash 精度 ≤ 5（约 ±2.4 km），精确坐标留在本地 |
| 相册名 | 仅上传**密文**（`name_ct`，用 `AK` 加密） | 相册名往往比单张照片更敏感（"离婚材料""体检"） |
| 相册密码 | ❌ **绝不上传**，也不上传其哈希/验证器 | 服务端只拿到"密码派生后包裹的 AK"，无法反推密码（§8.5） |
| 成员名单 / 邀请关系 | 必然可见（服务端要据此授权） | E2EE 下无法消除的元数据：平台知道"谁和谁在同一个相册"，但不知道里面是什么 |
| 密码解锁记录 | 记录"某账号何时解锁过某相册"，保留 30 天 | 限流与滥用追责所需；副作用是平台知道"某账号看过某相册" |
| 设备型号 | 粗粒度（`iOS` / `Android` + 系统大版本） | 用于兼容性排障 |
| 通讯录/日历/剪贴板 | ❌ 绝不 | 无任何业务需求 |
| 行为埋点 | 仅本地，用户可选匿名上报聚合计数 | 不上报页面路径细节与资产 ID |
| 崩溃日志 | 自建收集，脱敏（去路径、去内存片段、去 assetId） | 禁止接入第三方 SDK |
| IP 地址 | 仅短期（安全审计 30 天），不做画像 | 合规要求与风控需要 |

### 6.7 运维访问控制

| 控制 | 做法 |
| --- | --- |
| 平面隔离 | 数据面（api）与控制面（admin）不同 VPC/子网、不同凭证体系、不同入口；admin 只走内网 + 堡垒机 + 硬件密钥 2FA |
| 无内容能力 | admin 服务**没有**调用对象存储读取内容的代码路径（这是架构约束，不是权限配置）；代码评审红线 R1 |
| 元数据访问 | 需工单 + 双人审批（break-glass），会话录屏，审计留存 ≥ 180 天 |
| 数据库 | 生产无日常超级用户；应用账号最小权限（无 DDL）；DDL 仅 IaC 流水线；行级安全（RLS）以 `uid` 兜底越权查询 |
| 批量导出 | 平台侧不存在"导出用户内容"的功能（因为没有密钥）；元数据导出需审批且限 1000 行 |
| 日志 | 结构化日志**白名单字段**输出；请求体不落日志；预签名 URL 记录时截断签名部分 |
| 供应商 | 不使用第三方分析/广告 SDK；对象存储与 CDN 供应商签 DPA；不跨境传输 |
| 客服 | 工单系统不接收图片附件；仅通过 assetId 排查 |

### 6.8 注销与彻底删除

**删除分三级，用户文案必须区分清楚**：

| 动作 | 服务端行为 | 用户可见 |
| --- | --- | --- |
| 移入回收站 | `state='trashed'`，`purge_after=now+30d`；对象与密钥封装**保留** | "已移入回收站，30 天内可恢复" |
| 恢复 | `state='active'` | 立即恢复 |
| 彻底删除（提前） | 立即投递删除任务：删对象 → 删封装 → 删元数据 → 写墓碑 | "已彻底删除，无法恢复" |
| 回收站到期 | Worker 每小时扫描 `purge_after < now` 执行上述流程 | 无通知（或邮件汇总） |
| 注销账号 | 立即停用 → 7 天冷静期（可撤销）→ 硬删全部资产 + 密钥封装 + 元数据 → 账号行只保留法律要求的最小审计痕迹（哈希后的 uid + 时间） | "账号已注销，数据已删除" |
| 删除相册（容器） | 整册资产进回收站 30 天 → 到期硬删资产、对象、全部 `AK`/`FK`/密码信封、成员行、相册行；**他人上传的素材也一并删除**（相册是容器） | "相册及其中 N 张照片将在 30 天后彻底删除"（删除前二次确认） |
| 退出成员（非 owner） | 只删自己的成员行与信封，**不影响相册内容** | "你已退出，相册里的内容仍归相册" |

**删除的实现细节（这里最容易留后门）**：

1. 对象存储**关闭版本控制**（否则"删除"只是加了个 delete marker，数据还在）。审计桶单独开启 Object Lock（WORM），但审计桶不含内容。
2. 对象删除后，S3 分片残留由生命周期规则 7 天清理；跨区复制若开启，需同步删除（或对备份桶设置独立的 30 天生命周期，并如实披露"备份中数据最迟 30 天自然消亡"）。
3. **密钥销毁作为兜底**：删除资产时同时删除其 `FK` 封装。即使对象因某种原因残留（备份、快照、误操作），没有 FK 也无法解密——这是"密码学擦除"，比"删除文件"更可靠。
4. 数据库备份：每日全量 + WAL 归档，保留 30 天；注销请求记录为"删除工单"，在恢复演练中强制回放（即"恢复备份后必须重新执行待删除队列"），避免"从备份复活"。
5. 注销后的 uid 不保留可关联信息：`audit_log` 中只留 HMAC(pepper, uid)。

### 6.9 隐私合规

| 维度 | 要求 | 本架构的对应 |
| --- | --- | --- |
| 告知同意（PIPL 第 13/14 条） | 相册访问、敏感个人信息需**单独同意** | 首次进入相册页弹独立同意书（不与用户协议捆绑）；拒绝后仍可手动选图上传 |
| 最小必要 | 只收集实现功能所必需 | §6.6 白名单；无通讯录/定位/剪贴板 |
| 境内存储 | 境内用户数据境内存储 | 单区域境内部署；不跨境；CDN 也限境内节点 |
| 个人信息可携带 | 提供导出 | `account/export` 生成加密包（客户端可解），含元数据 JSON + 原图密文 |
| 删除权 | 及时删除 | §6.8；承诺 30 天内完成（含备份自然过期） |
| 密码相册的"准公开"告知 | 设置密码属高风险动作，需**单独确认** | 弹窗明确："任何拿到这个密码的人都能只读查看本相册全部内容；我们无法知道是谁、也无法只收回其中一个人"（§8.5.4） |
| 未成年人 | 需监护人同意 | 注册页年龄声明；不主动收集年龄（最小化） |
| 等保 | 三级目标 | 网络分区、审计 180 天、堡垒机、漏洞管理、应急预案 |
| 密码合规 | 商用密码应用安全性评估（如适用） | `alg` 套件预留（§6.3.1），必要时切换 SM 系列 |
| DPIA | 处理敏感个人信息需风险评估 | 上线前完成 PIA 报告（由法务 + 架构联合签署） |
| 内容审核 | 平台无扫描能力 | 用户协议明确；监管删除请求按 assetId 定向删除对象（无需解密） |

---

## 7. 核心数据模型与接口契约

### 7.1 资源 ID 规则（客户端生成）

**规则**：所有业务实体 ID 由客户端用 CSPRNG 生成 **80 bit（10 字节）**，以 **Crockford Base32** 编码，固定 **16 字符**，全局唯一，不含类型前缀。

```
ID = base32_crockford(random_bytes(10))      // 16 chars，字母表 0123456789ABCDEFGHJKMNPQRSTVWXYZ
示例：9H4M2KXQ7T3ZP8VA
```

**唯一性论证**：80 bit 随机空间。设入库资产数 n，碰撞概率 ≈ n²/2^81：

| n | 碰撞概率 |
| --- | --- |
| 10⁶（100 万） | 4×10⁻¹³ |
| 10⁹（10 亿） | 4×10⁻⁷ |
| 10¹²（1 万亿） | 4×10⁻⁴ |

远低于"存储介质位翻转导致数据错误"的概率，不需要中心化发号器。碰撞兜底：主键冲突时服务端返回 `ASSET_CONFLICT`，客户端换一个随机数重试（一次即可，实际几乎不会触发）。

**为什么是 16 字符而不是更短/更长**：

| 方案 | 长度 | 排除理由 |
| --- | --- | --- |
| UUIDv4 字符串 | 36 | 太长，URL/日志/客服口述都难受 |
| UUIDv7 base32 | 26 | 时间有序但隐私差（暴露创建时间），且仍偏长 |
| Snowflake（64 bit） | 13 | 需要中心化发号或机器 ID 分配，**违背"客户端离线生成"**；且 ID 可枚举（顺序递增）→ 可被用于探测他人资源数量 |
| 64 bit 随机 | 13 | n=10⁹ 时碰撞概率 2.7×10⁻²，太高 |
| **80 bit 随机** | **16** | **选定**：够短、离线可生成、不可枚举、碰撞可忽略 |
| 96 bit 随机 | 20 | 更安全但多 4 字符，收益不值 |

**强制约定**：

1. **禁止服务端自增主键对外暴露**。数据库内部可用 `bigserial` 做聚簇优化，但**任何 API、URL、日志、客服工单里出现的标识只能是 16 字符 ID**。
2. **禁止顺序 ID**（会泄露业务量与创建顺序）。
3. 类型由 API 路径表达（`/v1/assets/{id}`、`/v1/uploads/{id}`），不加类型前缀，保持最短。
4. 客户端生成时即确定，**先本地落库再上传**，因此离线可用、重试幂等。

### 7.2 数据模型

> 只列关键字段与约束；`bytea` 字段一律存**密文或非可逆值**。

```sql
-- 账号（含用户层密钥材料：MK 双封装 + 身份密钥对 UK）
CREATE TABLE users (
  id                  char(16) PRIMARY KEY,          -- 客户端生成
  email               citext UNIQUE NOT NULL,
  auth_salt           bytea NOT NULL,                -- 公开，用于 AuthKey 派生
  mk_salt             bytea NOT NULL,                -- 公开，用于 KEK_pw 派生
  argon2_params       jsonb NOT NULL,                -- {m,t,p}，便于未来升级参数
  auth_hash           bytea NOT NULL,                -- HMAC(pepper, AuthKey)，不可逆
  mk_envelope_pw      bytea NOT NULL,                -- MK 被 KEK_pw 包裹
  mk_envelope_rc      bytea NOT NULL,                -- MK 被 KEK_rec 包裹
  uk_pub              bytea NOT NULL,                -- UK 公钥（X25519），公开
  uk_priv_wrapped     bytea NOT NULL,                -- UK 私钥被 MK 包裹
  state               text  NOT NULL DEFAULT 'active',  -- active | pending_deletion | disabled
  deletion_due_at     timestamptz,                   -- 注销冷静期
  quota_bytes         bigint NOT NULL DEFAULT 107374182400,  -- 100 GiB
  used_bytes          bigint NOT NULL DEFAULT 0,
  created_at          timestamptz NOT NULL DEFAULT now()
);

-- 设备：只承担"凭证绑定与吊销"，不再持有任何密钥信封
CREATE TABLE devices (
  id                  char(16) PRIMARY KEY,
  user_id             char(16) NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name                text NOT NULL,
  platform            text NOT NULL,                 -- ios | android
  refresh_token_hash  bytea,                         -- 旋转后只留存哈希
  last_seen_at        timestamptz,
  revoked_at          timestamptz
);

-- 相册：产品核心容器（所有素材必属一个相册；详见 §8）
CREATE TABLE albums (
  id                  char(16) PRIMARY KEY,            -- 客户端生成
  owner_user_id       char(16) NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name_ct             bytea NOT NULL,                  -- 相册名明文不上传；用当前 AK 加密
  name_alg            text  NOT NULL DEFAULT 'xchacha20p1305-1',
  key_epoch           int   NOT NULL DEFAULT 1,        -- 当前 epoch；每次 rekey +1
  history_policy      text  NOT NULL DEFAULT 'full',   -- full | from_join
  access_mode         text  NOT NULL DEFAULT 'members',-- members | members_and_password
  pwd_salt            bytea,                           -- 密码 KDF 盐（32B；改密码即换盐）
  pwd_kdf             jsonb,                           -- {alg:'argon2id', m, t, p}
  pwd_set_at          timestamptz,
  pwd_epoch_count     int   NOT NULL DEFAULT 0,        -- 密码信封已覆盖的 epoch 数
  cover_asset_id      char(16),
  member_count        int   NOT NULL DEFAULT 1,
  asset_count         int   NOT NULL DEFAULT 0,
  state               text  NOT NULL DEFAULT 'active', -- active | frozen | deleted
  frozen_reason       text,                            -- 举报处置等
  seq                 bigint NOT NULL,                 -- 同步游标
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now(),
  CHECK (access_mode IN ('members','members_and_password'))
);

-- 成员：两级权限（view ⊂ upload），不存在"仅上传不可看"
CREATE TABLE album_members (
  album_id            char(16) NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
  user_id             char(16) NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  role                text NOT NULL,                   -- owner | upload | view
  state               text NOT NULL,                   -- invited | active | removed | left
  joined_epoch        int  NOT NULL,                   -- 从哪个 epoch 起可见（from_join 过滤依据）
  invited_by          char(16),
  joined_at           timestamptz,
  left_at             timestamptz,
  seq                 bigint NOT NULL,
  PRIMARY KEY (album_id, user_id),
  CHECK (role IN ('owner','upload','view'))
);
CREATE INDEX ON album_members (user_id, state);        -- "我在哪些相册里"

-- 成员信封：每个成员 × 每个 epoch 一条（~80B），服务端只中转
CREATE TABLE album_key_envelopes (
  album_id            char(16) NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
  user_id             char(16) NOT NULL,
  epoch               int  NOT NULL,
  wrapped_ak          bytea NOT NULL,                  -- AK_epoch 用该用户 UK 公钥包裹
  alg                 text NOT NULL DEFAULT 'ecies-x25519-hkdf-1',
  created_by          char(16) NOT NULL,
  created_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (album_id, user_id, epoch)
);

-- 密码信封：每个 epoch 一条，用 KEK_pw_album 包裹（非成员只读入口）
CREATE TABLE album_password_envelopes (
  album_id            char(16) NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
  epoch               int  NOT NULL,
  wrapped_ak          bytea NOT NULL,
  alg                 text NOT NULL DEFAULT 'xchacha20p1305-1',
  created_by          char(16) NOT NULL,
  created_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (album_id, epoch)
);

-- 待补信封的待办（邀请者离线时可由其他在线成员代劳）
CREATE TABLE album_key_requests (
  album_id            char(16) NOT NULL,
  user_id             char(16) NOT NULL,
  epoch               int  NOT NULL,
  reason              text NOT NULL,                   -- member_accepted | epoch_advanced
  state               text NOT NULL DEFAULT 'pending', -- pending | done
  created_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (album_id, user_id, epoch)
);

-- 资产：必属一个相册（相册即容器，删除相册即删除其中素材）
CREATE TABLE assets (
  id                  char(16) PRIMARY KEY,
  album_id            char(16) NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
  uploader_user_id    char(16) NOT NULL REFERENCES users(id),  -- 配额归属（谁传谁付）
  state               text NOT NULL DEFAULT 'active',  -- active | trashed | purged
  key_epoch           int  NOT NULL,                   -- 加密时使用的相册 epoch
  media_type          text NOT NULL,                   -- photo | video
  taken_at            timestamptz,                     -- 客户端解析 EXIF 后上传（空则用上传时间）
  width               int,
  height              int,
  duration_ms         int,
  dedupe_tag          bytea NOT NULL,                  -- HMAC(k_dedupe_e, 明文哈希)
  ciphertext_size     bigint NOT NULL,                 -- 三档变体合计
  seq                 bigint NOT NULL,                 -- 同步游标（全局序列）
  trashed_at          timestamptz,
  purge_after         timestamptz,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now(),
  UNIQUE (album_id, dedupe_tag)                        -- 去重只在相册（同 epoch）内生效
);
CREATE INDEX ON assets (album_id, state, taken_at DESC, id DESC);  -- 相册时间轴主查询
CREATE INDEX ON assets (album_id, seq);                            -- 增量同步
CREATE INDEX ON assets (uploader_user_id);                         -- 配额重算
CREATE INDEX ON assets (purge_after) WHERE state = 'trashed';      -- 到期清理扫描

-- 变体（一个资产 1~3 个变体，各自独立加密对象）
-- 注意：FK 信封不在此表，统一放 asset_key_envelopes
CREATE TABLE asset_files (
  asset_id            char(16) NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
  variant             text NOT NULL,                   -- thumb | preview | original | video_poster
  storage_key         text NOT NULL,                   -- 对象 key
  ciphertext_size     bigint NOT NULL,
  ciphertext_sha256   bytea NOT NULL,                  -- 密文校验（服务端可验证）
  alg                 text NOT NULL DEFAULT 'xchacha20p1305-1',  -- 算法套件标识
  PRIMARY KEY (asset_id, variant)
);

-- FK 信封：一条 = 某变体的 FK 被"该相册某 epoch 的 AK"包裹
-- 只有相册一个访问域（素材从出生就属于相册，不存在"个人域"信封）
CREATE TABLE asset_key_envelopes (
  asset_id            char(16) NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
  variant             text NOT NULL,
  epoch               int  NOT NULL,                   -- 加密时的相册 epoch（写入后不再变更）
  wrapped_fk          bytea NOT NULL,                  -- FK 值的密封信封
  alg                 text NOT NULL DEFAULT 'xchacha20p1305-1',
  created_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (asset_id, variant)
);

-- 上传事务
CREATE TABLE upload_sessions (
  id                  char(16) PRIMARY KEY,            -- 上传会话 ID（客户端或服务端生成，同样 16 字符）
  user_id             char(16) NOT NULL,
  asset_id            char(16) NOT NULL,
  variant             text NOT NULL,
  s3_upload_id        text,                            -- multipart 时为 S3 uploadId；单 PUT 为 NULL
  mode                text NOT NULL,                   -- single | multipart
  chunk_size          int,
  expected_size       bigint NOT NULL,                 -- 密文大小
  expected_sha256     bytea NOT NULL,                  -- 密文哈希
  state               text NOT NULL DEFAULT 'open',    -- open | completed | aborted
  expires_at          timestamptz NOT NULL,
  created_at          timestamptz NOT NULL DEFAULT now()
);

-- 物理对象（同相册同 epoch 去重后，一个对象可被多个资产引用）
CREATE TABLE storage_objects (
  storage_key         text PRIMARY KEY,
  user_id             char(16) NOT NULL,
  ciphertext_size     bigint NOT NULL,
  refcount            int NOT NULL DEFAULT 0,          -- 归零即物理删除
  created_at          timestamptz NOT NULL DEFAULT now()
);

-- 墓碑：按相册维度记录；服务端按"调用者所在相册"过滤后下发
CREATE TABLE tombstones (
  album_id            char(16) NOT NULL,
  asset_id            char(16) NOT NULL,
  seq                 bigint NOT NULL,
  deleted_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (album_id, asset_id)
);
CREATE INDEX ON tombstones (album_id, seq);

-- 审计（append-only；不含内容）
CREATE TABLE audit_log (
  id                  bigserial PRIMARY KEY,           -- 内部用，不对外
  actor_hash          bytea NOT NULL,                  -- HMAC(pepper, admin_uid)
  action              text NOT NULL,
  target_uid_hash     bytea,
  ip                  inet,
  detail              jsonb,                           -- 白名单字段，禁含内容与密钥
  at                  timestamptz NOT NULL DEFAULT now()
);

-- Outbox（MVP 用它代替 MQ）
CREATE TABLE jobs (
  id                  bigserial PRIMARY KEY,
  kind                text NOT NULL,                   -- purge_asset | recount_refs | export_pack | rebuild_tags
  payload             jsonb NOT NULL,
  run_after           timestamptz NOT NULL DEFAULT now(),
  attempts            int NOT NULL DEFAULT 0,
  state               text NOT NULL DEFAULT 'pending',  -- pending | running | done | failed
  locked_by           text,
  locked_until        timestamptz
);
CREATE INDEX ON jobs (state, run_after) WHERE state IN ('pending','running');
```

**对象存储 Key 规划**：

```
s3://wt-originals/a/{aid[0:2]}/{aid}/{yyyymm}/{assetId}/{variant}.bin
s3://wt-audit/...            # WORM，仅审计，无内容
# 生命周期：未完成分片 7 天清理；staging 前缀 24 小时清理；无版本控制
```

### 7.3 接口总览与约定

**统一约定**：

- Base：`https://api.welltime.app/v1`
- 认证：`Authorization: Bearer <accessToken>`（除注册/登录/KDF 参数）
- 响应：`{"ok":true,"data":…}` 或 `{"ok":false,"error":{"code":"…","message":"…","retryable":bool}}`
- 幂等：所有写接口以客户端生成的 ID 作为幂等键；重复请求返回首次结果（`200` 而非 `409`）
- 时间：ISO-8601 UTC
- 分页：游标分页（`cursor`/`nextCursor`），禁止 `offset`
- 版本：路径版本 `/v1`，不兼容变更开 `/v2`；服务端下发 `minSupportedBuild`，低于即强制升级（**不做兼容分支**）

| # | 方法 路径 | 用途 |
| --- | --- | --- |
| 1 | `GET /auth/kdf-params?email=` | 取盐与 Argon2 参数（防枚举） |
| 2 | `POST /auth/register` | 注册（含 MK 双封装） |
| 3 | `POST /auth/login` | 登录（返回 token + 设备注册） |
| 4 | `POST /auth/refresh` | 旋转刷新令牌 |
| 5 | `POST /auth/recover` | 用恢复码重建访问 |
| 6 | `GET /keys/me` | 取 MK 封装与设备列表 |
| 7 | `POST /devices/{id}/revoke` | 吊销设备 |
| 8 | `POST /uploads:batch` | 批量申请上传目标（含秒传判定；携带 `albumId` + `keyEpoch`） |
| 9 | `POST /uploads/{id}/complete` | 完成分片上传并校验 |
| 10 | `DELETE /uploads/{id}` | 中止 |
| 11 | `POST /assets:batch` | 批量提交资产（携带 `albumId`/`keyEpoch`；校验成员权限与 epoch） |
| 12 | `GET /assets/{id}` | 单个资产详情 + 变体下载 URL |
| 13 | `POST /assets:batch-urls` | 批量取缩略图/预览 URL（≤50） |
| 14 | `GET /sync/changes?since=&limit=` | 增量同步（含墓碑） |
| 15 | `POST /assets:trash` / `restore` / `purge` | 删除三级操作 |
| 16 | `GET /storage/usage` | 配额与用量 |
| 17 | `POST /account/export` | 申请导出（异步任务） |
| 18 | `POST /account/delete` | 注销（需口令 proof） |
| 19 | `POST /albums` | 创建相册（含 owner 的 AK_1 信封、加密相册名、可选密码信封） |
| 20 | `GET /albums` / `GET /albums/{id}` | 我的相册列表 / 详情（成员、权限、epoch、访问模式） |
| 21 | `PATCH /albums/{id}` | 改名（随附新 `name_ct`）；改历史策略需走 rekey |
| 22 | `POST /albums/{id}/members:invite` | 邀请成员并指定权限（`view` / `upload`） |
| 23 | `POST /albums/{id}/members:accept` | 被邀请者接受（置 active + 生成待补信封待办） |
| 24 | `POST /albums/{id}/rekey` | **原子轮换**：成员变更 + epoch+1 + 全部 AK 信封 + 相册名重加密（§8.4.3） |
| 25 | `PATCH /albums/{id}/members/{uid}` | 改权限（`view` ↔ `upload`），**不换密钥**（§8.3） |
| 26 | `POST /albums/{id}/leave` | 成员主动退出（立即失权，owner 需随后 rekey） |
| 27 | `GET /albums/{id}/keys` | 拉取"我"在该相册的全部 epoch 信封 |
| 28 | `GET /albums/{id}/key-requests` | 待补信封的待办（供任一在线成员代劳） |
| 29 | `POST /albums/{id}/password` | 设置/修改密码：随附全 epoch 密码信封 + 推进 epoch（§8.5.2） |
| 30 | `DELETE /albums/{id}/password` | 关闭密码访问（只断未来；已解锁者仍持有旧 `AK`） |
| 31 | `POST /albums/{id}/password:unlock` | 领取全部 epoch 的密码信封（限流 + 审计，§8.5.3） |
| 32 | `DELETE /albums/{id}` | 删除相册（整册入回收站，30 天后硬删） |
| 33 | `GET /albums/{id}/assets` | 相册内资产列表（服务端按成员身份 + `joined_epoch` 过滤） |
| 34 | `POST /reports` | 举报相册/资产（冻结或整册删除，不提供内容取证） |

### 7.4 关键接口示例

**① 批量申请上传（含秒传）**

```http
POST /v1/uploads:batch
{
  "albumId": "M2KXQ7T3ZP8VA9H4",
  "keyEpoch": 3,
  "items": [
    {
      "assetId": "9H4M2KXQ7T3ZP8VA",
      "variant": "original",
      "ciphertextSize": 4194304,
      "ciphertextSha256": "b1946ac92492d2347c6235b4d2611184...",
      "chunkSize": 8388608
    }
  ]
}
```

```json
{
  "ok": true,
  "data": [
    {
      "assetId": "9H4M2KXQ7T3ZP8VA",
      "variant": "original",
      "reused": false,
      "uploadId": "K7Q2M9XZ4T8V1PNB",
      "mode": "multipart",
      "partSize": 8388608,
      "parts": [
        { "n": 1, "url": "https://oss…&partNumber=1", "expiresAt": "2026-12-22T10:15:00Z" }
      ],
      "expiresAt": "2026-12-22T10:15:00Z"
    }
  ]
}
```

> 命中去重时返回 `{"reused": true, "storageKey": "u/9H/…/original.bin"}`，客户端跳过上传，直接进入 `assets:batch`。

**② 完成上传**

```http
POST /v1/uploads/K7Q2M9XZ4T8V1PNB/complete
{ "parts": [ { "n": 1, "etag": "\"d41d8cd98f00b204e9800998ecf8427e\"" } ] }
```

```json
{ "ok": true, "data": { "storageKey": "u/9H/9H4M2KXQ7T3ZP8VA/202612/9H4M2KXQ7T3ZP8VA/original.bin", "verified": true } }
```

**③ 批量提交资产**

```http
POST /v1/assets:batch
{
  "albumId": "M2KXQ7T3ZP8VA9H4",
  "keyEpoch": 3,
  "assets": [
    {
      "assetId": "9H4M2KXQ7T3ZP8VA",
      "mediaType": "photo",
      "takenAt": "2026-11-02T08:31:12Z",
      "width": 4032,
      "height": 3024,
      "dedupeTag": "6f3a…（32B hex）",
      "files": [
        { "variant": "thumb",    "storageKey": "…/thumb.bin",    "ciphertextSize": 14321,  "ciphertextSha256": "…", "wrappedFk": "…", "alg": "xchacha20p1305-1" },
        { "variant": "preview",  "storageKey": "…/preview.bin",  "ciphertextSize": 214883, "ciphertextSha256": "…", "wrappedFk": "…", "alg": "xchacha20p1305-1" },
        { "variant": "original", "storageKey": "…/original.bin", "ciphertextSize": 4194304,"ciphertextSha256": "…", "wrappedFk": "…", "alg": "xchacha20p1305-1" }
      ]
    }
  ]
}
```

```json
{ "ok": true, "data": { "accepted": 1, "seq": 1048577, "usageBytes": 4203508 } }
```

**④ 设置相册密码（owner）**

```http
POST /v1/albums/M2KXQ7T3ZP8VA9H4/password
{
  "expectedEpoch": 3,
  "pwdSalt": "base64…（32B）",
  "pwdKdf": { "alg": "argon2id", "m": 131072, "t": 4, "p": 1 },
  "nameCt": "base64…",
  "passwordEnvelopes": [
    { "epoch": 1, "wrappedAk": "base64…" },
    { "epoch": 3, "wrappedAk": "base64…" }
  ],
  "memberEnvelopes": [
    { "userId": "K7Q2M9XZ4T8V1PNB", "epoch": 4, "wrappedAk": "base64…" }
  ],
  "reason": "password_set"
}
```

> 一次请求同时完成：换 salt → 用新 `KEK_pw` 重新包裹**全部历史 epoch** 的 `AK` → 推进 epoch 到 4 → 给成员补 epoch 4 的 `UK` 信封 → 重加密相册名。`access_mode` 置为 `members_and_password`。**服务端只校验结构（epoch 覆盖数、信封数量），无法校验密码本身。**

**⑤ 密码访客解锁（任意已登录账号，非成员）**

```http
POST /v1/albums/M2KXQ7T3ZP8VA9H4/password:unlock
```

```json
{
  "ok": true,
  "data": {
    "pwdSalt": "base64…",
    "pwdKdf": { "alg": "argon2id", "m": 131072, "t": 4, "p": 1 },
    "envelopes": [
      { "epoch": 1, "wrappedAk": "base64…" },
      { "epoch": 3, "wrappedAk": "base64…" },
      { "epoch": 4, "wrappedAk": "base64…" }
    ],
    "grantTtlSeconds": 1800
  }
}
```

> 客户端用口令 + `pwdSalt` 算 `KEK_pw`，逐个 AEAD 解封 `AK_e`。**密码错了会解封失败，服务端无从知晓**——它只按限流发放信封。`grant` 仅用于后续签名 URL 的限流与审计，不构成安全边界（§8.5.3）。

**④ 增量同步**

```http
GET /v1/sync/changes?since=1048000&limit=500
```

```json
{
  "ok": true,
  "data": {
    "changes": [
      { "assetId": "9H4M2KXQ7T3ZP8VA", "state": "active", "seq": 1048577, "mediaType": "photo",
        "takenAt": "2026-11-02T08:31:12Z", "variants": ["thumb","preview","original"] },
      { "assetId": "3PQ8VZ1XK4M2T9HA", "state": "purged", "seq": 1048578 }
    ],
    "nextSeq": 1048578,
    "hasMore": false
  }
}
```

> `changes` 是**多实体混合流**（`entity` = `asset` | `album` | `album_member`），共用全局 `seq`，客户端按 `entity` 分派；相册变更同样走墓碑语义（被移出成员会收到 `album_member.state='removed'`，客户端据此**立即清除该相册的 AK 与本地解密缓存**）。

### 7.5 错误码

| code | HTTP | retryable | 含义 / 客户端动作 |
| --- | --- | --- | --- |
| `AUTH_INVALID` | 401 | 否 | 凭证无效，清 token 回登录 |
| `DEVICE_REVOKED` | 401 | 否 | 设备被吊销，清除本地密钥与缓存后回登录 |
| `RATE_LIMITED` | 429 | 是 | 按 `Retry-After` 退避 |
| `QUOTA_EXCEEDED` | 402 | 否 | 引导扩容/清理 |
| `VERSION_UNSUPPORTED` | 426 | 否 | 强制升级 |
| `UPLOAD_EXPIRED` | 410 | 是 | 重新申请上传目标（已完成分片仍有效） |
| `CHECKSUM_MISMATCH` | 409 | 是 | 整片重传该变体（服务端已删除对象） |
| `ASSET_CONFLICT` | 409 | 是 | ID 碰撞（极罕见），换新 ID 重试 |
| `PRECONDITION_FAILED` | 412 | 否 | 状态不允许该操作（如 purge 已 purged 的资产） |
| `INTERNAL` | 500 | 是 | 指数退避，超限后展示"稍后重试" |
| `ALBUM_EPOCH_CONFLICT` | 409 | 是 | 并发 rekey，重新拉状态后重做（§8.4.3） |
| `ALBUM_EPOCH_STALE` | 409 | 是 | 上传/加入资产用的 epoch 已过期，拉新信封后**只重封 FK** 再重提 |
| `ALBUM_KEY_PENDING` | 409 | 是 | 我的 epoch 信封尚未就绪（等待任一成员完成封装） |
| `ALBUM_FORBIDDEN` | 403 | 否 | 非 active 成员，或非 owner 执行管理动作 |
| `ALBUM_FROZEN` | 423 | 否 | 相册因举报被冻结，禁止新增内容与成员 |
| `ALBUM_MEMBER_LIMIT` | 409 | 否 | 成员超过 20 |
| `ALBUM_ASSET_LIMIT` | 409 | 否 | 相册资产超过 5000 |
| `ALBUM_PASSWORD_REQUIRED` | 401 | 否 | 该相册开启密码访问，先 `password:unlock` |
| `ALBUM_PASSWORD_WRONG` | 422 | 否 | **客户端本地判定**（AEAD 解封失败），服务端不会返回此码 |
| `ALBUM_PASSWORD_LOCKED` | 429 | 是 | 信封领取过于频繁，按 `Retry-After` 退避（§8.5.3） |
| `ALBUM_ROLE_INSUFFICIENT` | 403 | 否 | `view` 成员请求写操作；提示"需要上传权限" |
| `ALBUM_ASSET_LIMIT` | 409 | 否 | 相册资产超过 5000 |

### 7.6 版本与兼容策略（明确不做兼容层）

- 产品未上线，**不存在历史客户端**，因此第一条规则就是：**不写任何兼容分支**。
- 接口只在 `/v1` 上向前演进：新增字段（客户端忽略未知字段）、新增可选参数、放宽校验；**破坏性改动（改语义、删字段、改必填）一律开 `/v2`** 并给 90 天双版本并行期。
- 服务端通过 `GET /app/config`（未鉴权）下发 `minSupportedBuild`；低于门槛的客户端进入强制升级页，**不做功能降级分支**。
- 加密算法升级通过 `alg` 字段演进，不做"双算法解码猜测"：读时按 `alg` 精确分派，未知 `alg` 直接提示升级客户端。

---

## 8. 相册：容器、成员、权限与密码访问

> **定位**：**相册是产品的第一等容器**——素材从出生就属于某个相册，没有"个人图库"这一层。成员与密码是相册的两个**访问扩展**，不是独立功能。本章定义容器语义（8.3）、权限模型（8.3）、密钥层级（8.2）、密码访问（8.5）、成员轮换（8.4）与审核边界（8.8）。它是 MVP 的核心组成部分（8.11）。

### 8.1 与端到端加密是否冲突：结论与拆解

**结论：与"加密"不冲突，与三件"能力"冲突。** 组密钥是 E2EE 的成熟范式（Signal 群组、MLS、WhatsApp 群聊都靠它），真正被打破的不是密码学，而是"服务端能强行撤权/能审内容/能代人操作"这三件传统能力。

| 冲突点 | 传统服务端 ACL | E2EE 下能做到 | 必须改写的话术 |
| --- | --- | --- | --- |
| 撤权 | 移出成员 → 立即无访问权 | 只能"断未来"：新内容不可读；**已下载的明文无法收回** | "移出后他看不到之后新增的内容；已经看过或保存的照片，任何技术都收不回来" |
| 内容审核 | 可扫描、可定点下架 | 平台无解密能力，只能冻结或整体删除 | "共享相册里的内容我们不扫描；举报后我们只能冻结相册或整册删除" |
| 代为操作 | 管理员可重置成员密钥 | 不存在"重置"，密钥只在成员设备上 | "没有客服能替你打开相册" |

因此"是否采用 E2EE"的答案不变（采用，见 §6.2），但**"只有你能看"必须升级为"只有你和你指定的人能看"**，且"移出 ≠ 收回"要写进产品文案与用户协议。

**相册密码再加一条冲突**：在"密码只由客户端校验"的模型下，**平台失去了在线口令风控的能力**——它不知道用户输的密码是对是错，因此既不能拦"弱口令"，也不能拦"暴力尝试"。这条由 §8.5 的三层防护与明确的风险边界来兜，不再有第四条路可走（PAKE 是唯一能同时拿到"在线可限流"与"离线不可暴破"的方案，但客户端缺少可用的经审计实现，见 §8.5.3）。

**被排除的方案**：

| 方案 | 排除理由 |
| --- | --- |
| 共享相册改为服务端可解（平台托管 AK） | 一旦相册可解，平台就拥有了对照片的解密能力，整体承诺崩塌；且用户无法区分"成员相册"与"密码相册"的安全级别 → 全盘降级为"承诺不看" |
| 每条资产给每个成员单独包裹 FK（无组密钥） | 信封数 O(资产 × 成员)：18 人 × 5000 张 = 9 万条，成员增减要全量重发 |
| 不加密共享内容，靠服务端 ACL | 等于放弃 E2EE |
| 公开链接 + URL 片段带密钥 | 那是"分享链接"，没有成员概念、无撤权、无加入前/后策略；仍留在 Phase 3（§10.3） |

### 8.2 密钥层级：相册域的两级扩展

```
MK（用户层根密钥，§6.3.2）
 └── UK（用户身份密钥对 X25519；私钥被 MK 包裹后存服务端）   ← 用来"接收"相册密钥

AK_e（相册密钥，32B 随机，按 epoch 版本化 e = 1,2,3…）
 ├── 用每个成员的 UK 公钥包裹（ECIES）        → album_key_envelopes
 ├── 包裹相册内各资产的 FK                    → asset_key_envelopes
 ├── 加密相册名（name_ct，服务端看不到名字）
 └── 用 KEK_pw_album 包裹（相册密码，可选）    → album_password_envelopes
```

**用户层只有 MK → UK 两级，相册域从 AK 起步**——没有"个人域 FK"这一支，因为素材从出生就属于相册（§8.3）。

四条关键性质，后面所有设计都由它们推出：

1. **为什么要 UK**：邀请者必须能给"不在线、不在场"的成员加密一把密钥，而 MK 是对称的、不能交给别人。所以需要一个**可公开的接收公钥**。`UK` 私钥被 MK 包裹存放于服务端，任何能解 MK 的设备（新手机、恢复码恢复后的设备）都能取到 → **新设备拿相册密钥不需要旧设备在线**（与 §6.3.3 一致）。
2. **AK 为什么版本化**：访问集合一变就换一把新 AK（epoch+1），旧 AK 只留在历史信封里。轮换成本是"每人一条 ~80 字节"，与相册里有多少张照片无关。
3. **内容与 AK 解耦**：内容用 `FK` 加密，只有 `FK` 被 `AK` 包裹。因此**轮换、重试、epoch 冲突都只需重新封装信封，不需要重传一个字节**。这是本方案最重要的工程性质，直接决定了弱网与大相册下的可用性。
4. **两条独立入口**：成员走 `UK`，密码访客走 `KEK_pw_album`，**互不依赖**——成员全部退出、密码仍可工作；密码关闭、成员仍可工作。

### 8.3 相册即容器：归属、权限与成员生命周期

**归属规则**（产品模型的地基，改它等于改产品）：

| 规则 | 定义 | 理由 |
| --- | --- | --- |
| 素材必属一个相册 | `assets.album_id NOT NULL`，1:1 归属；MVP 不支持"一图多册"与"未归档素材" | 没有相册就没有密钥上下文；一图多册要给每册各包一份 `FK`，删除与配额语义立刻变复杂 |
| 默认相册 | 注册时自动创建"我的相册"（owner 独占、无密码、无成员），作为首个素材的落点 | 不能让用户在第一次拍照前先"建相册"，那是流失点 |
| 删除相册 = 删除其中素材 | 整册入回收站 30 天，到期硬删（**含他人上传的素材**） | 容器语义必须一致，否则会出现"相册没了、照片还在某处"的幽灵数据 |
| 配额按上传者计 | `uploader_user_id` 承担配额，相册不设容量池 | 谁传谁付；避免"一人炸掉全家配额"的纠纷 |
| 退出/被移除不带走素材 | 成员退出后，其上传的素材留在相册内（归相册） | 否则"有人退出"会让相册缺页；这是共享相册的通行语义 |

**三级身份、两个权限位**（`owner` 是管理身份，不是第三种内容权限）：

| 身份 | 看 | 上传 | 管理成员 / 轮换 / 密码 / 删册 |
| --- | --- | --- | --- |
| `owner` | ✅ | ✅ | ✅ |
| `upload` | ✅ | ✅ | ❌ |
| `view` | ✅ | ❌ | ❌ |
| 密码访客（非成员） | ✅（只读） | ❌ | ❌ |

- **没有"仅上传不可看"**：上传必须用 `AK` 包裹 `FK`，而能加密就能解密——硬造这种角色只会得到"以为不能看、其实能看"的假安全。所以权限就是需求里的两档：可看、可上传。
- **`view` 与 `upload` 的差异是 ACL 级的**：两者都持 `AK`，服务端拒绝对 `view` 成员的写接口（`ALBUM_ROLE_INSUFFICIENT`）。这不是密码学隔离，评审时必须写明以免误判。
- **改权限不换密钥**：`view ↔ upload` 只更新 `album_members.role`，不推进 epoch、不重封信封（他本来就有 `AK`）。只有"进出访问集合"才轮换。

```
invited ──accept──> active ──remove(owner)──> removed
                       └────leave(self)────> left
```

- **邀请必须对方接受**（双向同意）。不做"静默添加"：未经同意把他人影像推送到对方设备，是隐私事故而不只是体验问题。
- **双层撤权，尽量合并为一步**：
  - **owner 移除成员**：在**同一个 rekey 请求**里完成"移出 + 换锁"（§8.4.3），ACL 与密码学同时生效，没有"人已移出但还没换锁"的窗口。
  - **成员主动退出**：服务端立即撤销其 ACL（他自己退出，不涉及他人安全），但"断未来"需要 owner 随后 rekey；超过 24 小时未处理则后台告警。
  - 残留风险仅剩"已经签发的预签名 URL"（≤10 分钟）。
- **rekey 权限分工**：`member_added`（只补信封）允许任一 active 成员提交；`member_removed` / `owner_request` / 任何推进 epoch 的动作仅 owner。
- **相册一旦设置密码，所有推进 epoch 的动作都锁定为 owner**：因为必须同步重写密码信封，而密码只在 owner 手里（§8.5.1）。这是"密码模式"换来的一条硬约束，产品必须在邀请页说明。

### 8.4 密钥的生成、分发与轮换

#### 8.4.1 创建相册

1. 创建者客户端生成 `albumId`（§7.1）、`AK_1`（32B 随机）、`name_ct = AEAD(AK_1, 相册名)`。
2. 用自己的 `UK` 公钥包裹 `AK_1`。
3. 一次请求提交（`POST /albums`）：服务端写 `albums(key_epoch=1)` + `album_members(owner, joined_epoch=1)` + `album_key_envelopes`。
4. 客户端把 `AK_1` 放内存并把密文缓存到本地（设备 KEK 包裹）。

#### 8.4.2 邀请与分发（异步、可代劳）

```
owner 邀请成员（指定账号 + 是否可见历史）
  → 服务端建 album_members(state='invited')，不含任何密钥材料
  → 推送文案只能写"有人邀请你加入一个共享相册"（服务端解不开相册名）
被邀请者 接受 → state='active' + 生成 album_key_requests(reason='member_accepted')
任一在线成员客户端 → 拉待办 → 用当前 AK 给新成员 UK 封装 → POST rekey 原子提交
  → 成员正式可见；若 policy=from_join 则同时推进 epoch
```

- **为什么允许"任一成员代劳"**：邀请者可能立刻离线或卸载，若只能由邀请者补信封，新成员会永久卡在"等待密钥"。组密钥的范式本就是"任一持有者都能扩张访问集合"。
- 服务端只中转密文信封，无法自己生成信封（没有 AK）。

#### 8.4.3 轮换（rekey）：一个原子请求，两类语义

**唯一入口是 `POST /albums/{id}/rekey`。** 按"是否改变访问集合"分成两类，避免无谓换锁：

| 类型 | 触发 | 是否 epoch+1 | 谁可提交 | 成本 |
| --- | --- | --- | --- | --- |
| **A. 只补信封** | 新成员接受（策略 `full`） | ❌ 不变 | 任一 active 成员 | 1 条信封 |
| **B. 换锁** | 移除成员、`from_join` 加入、设置/修改密码、身份密钥轮换、owner 手动 | ✅ +1 | 仅 owner | 成员数条信封 + 1 条密码信封 |

```json
POST /v1/albums/9H4M2KXQ7T3ZP8VA/rekey
{
  "expectedEpoch": 3,
  "reason": "member_removed",
  "remove": ["3PQ8VX1XK4M2T9HA"],
  "nameCt": "base64…",
  "envelopes": [
    { "userId": "K7Q2M9XZ4T8V1PNB", "epoch": 4, "wrappedAk": "base64…", "alg": "ecies-x25519-hkdf-1" }
  ],
  "passwordEnvelopes": [
    { "epoch": 4, "wrappedAk": "base64…" }
  ]
}
```

服务端：`UPDATE albums SET key_epoch=4 WHERE id=$1 AND key_epoch=3`，不匹配即 `ALBUM_EPOCH_CONFLICT`；同一事务内写成员变更、信封、`name_ct`、`seq`。`passwordEnvelopes` 只有在 `access_mode='members_and_password'` 时必填，缺一条即拒（`PRECONDITION_FAILED`），防止"换了锁却没给密码访客配新钥匙"的半死状态。

| 设计点 | 理由 |
| --- | --- |
| 必须一次请求原子提交 | 若"先改 epoch、再补信封"，中间必然出现"新内容已产生、其他成员还没有新 AK"的不可读窗口。原子提交把该中间态压到零 |
| 移除成员必须走 rekey，**不提供 DELETE member 接口** | 把"踢人"和"换锁"绑成不可分割的动作，杜绝"人已移出、锁没换、新内容还在用旧 AK"的长期漏洞 |
| A 类不推进 epoch | 扩大访问集合不会让任何**现有**读者失去能力，换锁纯属浪费；不改 epoch 也意味着密码访客完全不受影响 |
| A 类允许任一成员提交 | 邀请者可能立刻离线，否则新成员永久卡在"等待密钥"；这也是组密钥的通行范式 |
| B 类仅 owner | 收缩权限、改密码、换身份密钥都是所有者决策 |
| 乐观并发（expectedEpoch） | 成员 ≤20，冲突重做成本可忽略；比分布式锁简单可靠 |
| 相册名随 epoch 重加密 | 新成员必须能解密名字；旧名字泄露给被移出者的风险与内容同级，没必要再设计一把元数据密钥 |

#### 8.4.4 轮换不回收历史（取舍）

| 方案 | 效果 | 成本 | 结论 |
| --- | --- | --- | --- |
| **A. 只换未来（选定）** | 被移出者读不到 epoch+1 之后的内容；已下载内容无法收回 | O(成员数) 条信封，几 KB | ✅ |
| B. 全量重加密历史 | 表面"收回"，但对方早已下载的副本依然存在 → 安全收益 ≈ 0 | 2 万张 × 下载 + 重加密 + 重传 ≈ 40 GB 上行，破坏配额与电量预算 | ❌ 成本极高、收益虚假 |
| C. 仅对"高敏感相册"手动触发全量重加密 | 与 B 同样问题 | 与 B 相同 | ❌ |

对外表述固定为：**"移出成员后，他看不到相册之后新增的内容。已经看过的照片，技术上无法收回——请在邀请前确认对方可信。"**

### 8.5 相册密码（可选）

**定位**：密码是"给非成员的只读入口"，不是"更强的成员权限"。没设密码的相册仅成员可访问；设了密码，**任何已登录账号只要知道密码就能只读查看**（为什么要求登录见 §8.5.3 与 §1.3 A6）。

#### 8.5.1 设置密码

1. owner 客户端生成 32B `pwd_salt`，用口令做 Argon2id(m=128 MiB, t=4, p=1) → `KEK_pw_album`。
2. 用 `KEK_pw_album` 逐个包裹该相册**所有历史 epoch 的 AK**（AK_1…AK_e）→ `album_password_envelopes`。
3. 推进 epoch（e+1）：给在册成员补 `UK` 信封、用 `AK_{e+1}` 重加密相册名、并为 e+1 生成一条密码信封。
4. 一次 `POST /albums/{id}/password` 原子提交，`access_mode='members_and_password'`。
5. 客户端展示一次生成式口令建议（6 词）+ 强制二次确认（文案见 §6.9）。

**为什么密码信封要覆盖全部历史 epoch**：密码访客的语义是"可只读查看相册"，只能看新照片却看不到老照片，功能就是残废的。一次 Argon2 派生 + N 次 AEAD 解封（N = epoch 数，通常个位数），成本可忽略。

**为什么"设置密码"也要推进 epoch**：密码一旦存在，"知道密码的人"就进入了潜在读者集合——这本身就是访问集合的扩大，按 §8.4 的 N+1 规则应当换锁。它同时保证"设密码之前泄露的 AK 不会顺带打开设密码之后的新内容"。

#### 8.5.2 修改、关闭与"忘记"

| 场景 | 操作 | 结果 |
| --- | --- | --- |
| 改密码 | 新 salt + 新 `KEK_pw` → 重封**全部 epoch** 的 AK → 推进 epoch → 重封成员信封 | 旧密码立即失效；**旧密码持有者仍能解密其已下载的旧内容**（如实告知） |
| 关闭密码访问 | 删除全部 `album_password_envelopes`，`access_mode='members'` | 只断未来：已解锁者的 `AK` 仍在缓存里，旧内容照样能解 |
| owner 忘记相册密码 | **无需旧密码即可重设**：账号 → MK → UK → 现有 AK → 重新包裹 | 这是设计使然，不是后门：owner 本就持有 `UK` 信封，密码只是"另一条路" |
| 密码访客忘记密码 | 无处可恢复 | 只能向 owner 要新密码；平台不知道、也不该知道 |

**关键不变式（要写进帮助中心）**：**相册密码永远不是相册数据的唯一钥匙**。owner 的 `UK` 信封始终独立存在，所以"忘记相册密码"永远不会丢数据——这是本方案敢于让密码完全离线校验的前提。

#### 8.5.3 离线暴力破解防护（本模型最硬的约束）

**问题的本质**：密码信封一旦下发到客户端，攻击者就能本地无限次尝试，服务端拦不住。防护只能从三处下手：

| 层 | 措施 | 效果 | 局限 |
| --- | --- | --- | --- |
| ① KDF 成本 | Argon2id m=128 MiB / t=4 / p=1（中端机约 1.2–2.0 s/次），32B 盐每册独立 | 单设备约 3–5 万次/天上限，且吃满内存 | 专用硬件会摊薄常数项 |
| ② 口令强度 | 本地 zxcvbn 评分 ≥ 3 才允许保存；一键生成 6 词口令（≈77 bit）；拒绝常见口令表、拒绝与相册名/邮箱相似 | 让暴力空间大到无意义 | 只能拦在本产品内，拦不住用户在别处设弱口令 |
| ③ 下发管控 | 必须登录；`password:unlock` 每账号每相册 5 次/15 min、每相册全局 30 次/小时；超限 `ALBUM_PASSWORD_LOCKED`；全部尝试写审计并告警 | 抬高"拿到信封"的门槛，把大规模扫号变成可发现行为 | **拿到一次信封即可离线无限猜**，这层不改变离线局面 |

**量化结论（让产品与法务看同一组数）**：

| 密码形态 | 熵 | 离线破解可行性（按 3 万次/天/设备） | 结论 |
| --- | --- | --- | --- |
| 6 词生成式口令 | ≈77 bit | 不可行 | ✅ 默认推荐 |
| 12 位随机大小写+数字 | ≈71 bit | 不可行 | ✅ |
| 10 位小写+数字（用户自拟） | ≈40 bit 且实际常更低 | 数天到数月，多机并行更快 | ⚠️ 提示风险 |
| "family2024"、生日、手机号 | < 25 bit | 分钟级 | ❌ 强度校验直接拦下 |

**被排除的方案：PAKE（OPAQUE / SPAKE2）**。它能同时拿到"在线可限流"与"离线不可暴破"：双方做一次口令认证，服务端能计数失败，成功后只下发由会话密钥加密的信封，攻击者拿不到可离线攻击的材料。**排除理由是实现风险**：Flutter 侧没有经过审计的 OPAQUE/SPAKE2 实现，Android/iOS 系统库也不提供，自研直接触碰红线 R7（禁止自造密码学）。因此 MVP 采用"高成本 KDF + 强口令 + 下发管控"三层，PAKE 记为 Phase 2 候选优化；若届时出现可信实现，以 `access_mode='members_and_password_pake'` **整体替换**，不做新旧并存的兼容分支。

#### 8.5.4 撤销边界（要对用户说清的三个"做不到"）

1. **不能只收回一个人**：密码是共享秘密，平台只知道"某账号解锁过"，不知道"谁把密码转给了谁"。要收人只能整体改密码。
2. **不能收回已下载的内容**：改密码只断未来；已落到对方本地的照片，技术上追不回。
3. **不能阻止复制外传**：只读 ≠ 防复制，这是任何"可查看"功能的固有属性。

因此产品侧强制三件事：设置密码时的二次确认、密码以"口令短语"而非短数字呈现、以及"要给某个具体的人访问权，请用成员而不是密码"的引导。

### 8.6 新成员能否看到加入前的素材

**每相册一个策略，创建时选定；仅 owner 可改（改 = 一次 rekey）**：

| 策略 | 行为 | 实现 | 适用 |
| --- | --- | --- | --- |
| `full`（默认） | 能看加入前的全部素材 | 把该相册**所有历史 epoch 的 AK**（AK_1…AK_e）逐条封装给新成员，通常 1–3 条信封 | 家庭/伴侣/密友相册：共同沉淀是核心价值 |
| `from_join` | 只看加入之后的素材 | 加入即推进 epoch（e+1），只给 AK_{e+1}；服务端按 `key_epoch >= 成员.joined_epoch` 过滤列表 | 活动相册、临时协作、外部合作者 |

- **为什么默认 `full`**：共享相册的预期就是"进来能看到老照片"，默认阻断历史会造成"我加进来怎么什么都没有"的严重误解与投诉。需要严格时由创建者显式选 `from_join`，并在邀请页写明"新成员看不到加入前的照片"。
- **`from_join` 为什么由服务端过滤而非客户端隐藏**：服务端只比较 `key_epoch` 与 `joined_epoch` 两个整数，不接触任何密钥；这样新成员列表里**不会出现"N 张不可见"的占位**（占位本身泄露数量与时间）。代价是服务端知道"哪些条目对该成员不可见"——这属于已接受的元数据边界（§6.1 T2 残留风险）。
- **移除后重新加入**：按新加入处理（`joined_epoch` 刷新）；`full` 策略下会重新拿到全部历史 epoch 的 AK（历史对他本来就已可见，不构成新增泄露）。
- **密码访客不受 `history_policy` 影响**：密码信封始终覆盖全部 epoch（§8.5.1），因为密码代表"整册只读"，不参与成员语义。若业务上需要"只看某一段"，请用成员 + `from_join`，不要试图用密码切分历史。

### 8.7 多设备、离线与并发

| 场景 | 行为 |
| --- | --- |
| 同一用户多设备 | 每台设备用 MK 解 `UK` 私钥 → 解 AK。**信封按"用户 × epoch"存，不按设备存**，设备增减不产生信封风暴；新设备登录后 `GET /albums/{id}/keys` 一次拉齐全部 epoch |
| 离线浏览 | 已解封的 `AK` + 本地缓存密文可离线解密浏览（与在线一致） |
| 离线写操作 | 不能上传（提交需网络）、不能 rekey（需提交），UI 明确提示"等待联网" |
| 密码访客 | 解锁过的相册可离线浏览（`AK` 已缓存在安全存储）；未解锁的必须联网领取密码信封。密码明文不落盘，本机只保存派生出的 `KEK_pw_album` 生成的 `AK` 缓存 |
| 离线期间他人 rekey | 上线后同步拿到新 epoch 信封；期间若尝试上传，服务端返回 `ALBUM_EPOCH_STALE` → 客户端拉信封 → **只重封 FK** → 重提（约百字节，不重传内容） |
| 并发 rekey | 乐观并发，`ALBUM_EPOCH_CONFLICT` 后拉最新状态重做 |
| 我的信封还没就绪 | `ALBUM_KEY_PENDING`；UI 显示"正在获取相册访问权"，不显示空相册（避免误以为相册是空的） |
| 成员上限 / 相册资产上限 | 20 人 / 5000 张；超限返回 `ALBUM_MEMBER_LIMIT` / `ALBUM_ASSET_LIMIT` |

#### 8.7.1 设备丢失：这是"用户根密钥"问题，不是"相册密钥"问题

最容易做错的判断：**成员丢手机时，轮换相册密钥没有用**。该成员的设备持有 MK → 能解 `UK` 私钥 → 能解**新**信封，轮换多少次都能读。正确处置顺序：

| 步骤 | 动作 | 效果 |
| --- | --- | --- |
| 1 | 吊销该设备（§6.3.4） | 立即失去 API 访问：拉不到信封、拿不到新对象、签不出 URL |
| 2 | 改口令 + 轮换 MK（`UK` 保留） | 阻止旧凭证登录；**相册访问不中断**（信封不依赖 MK） |
| 3 | 怀疑身份密钥已泄露时**轮换 UK**（用户自助） | 生成 UK2，用 UK2 重封自己名下各相册的 AK 信封并删除旧信封；只影响"自己那一列"，其他成员零动作 |
| 4 | 建议相册 owner 触发一次 rekey（epoch+1） | 新内容用新 AK；旧设备即使缓存了 AK_e 也读不到新内容 |

**边界（必须明说）**：旧设备上已缓存的明文、以及它已解封的 AK_e，技术上无法远程销毁。第 3、4 步保证的只是"它读不到**未来**的内容"。

### 8.8 共享与密码访问带来的内容审核风险边界

共享把内容从"纯私人"推向"半公开"，平台的责任边界必须重新划。

**技术能力边界**

| 能做 | 不能做 |
| --- | --- |
| 按 `album_id` / `asset_id` 冻结相册、禁止新增成员与内容 | 扫描、分类、按关键词命中内容 |
| 按 `asset_id` 删除指定对象（**无需解密**） | 核验某个对象是否就是被举报的那张（无法看内容，只能按举报者提供的编号删） |
| 整体删除相册、封禁账号 | 内容取证、人工查看、定点"打码/下架单张" |

**结构性约束（用产品形态代替内容审核）**

| 约束 | 值 | 目的 |
| --- | --- | --- |
| 成员上限 | 20 人 | 定位"家庭/密友"，不做群组与社区，压低传播规模 |
| 相册数上限 | 50 个/用户 | 同上 |
| 公开链接 / 搜索发现 / 推荐流 | **永不存在** | 平台不提供任何"陌生人可达"的路径（红线 §12.3 R11） |
| 邀请方式 | 仅已注册账号 + 对方明确接受 | 双向同意 |
| 退出/移除 | 立即失去 API 访问 | 成员可随时脱身 |
| 举报入口 | `POST /reports` | 触发"冻结 / 整册删除"，**不含内容取证** |
| 成员变更可见性 | owner 可查谁在何时加入、被移除 | "被谁看了"对所有者透明 |
| 密码访问 | 可选、需强口令、需登录、限流 + 审计 | 把"半公开"入口限制在"知道密码且可追责"的范围内；平台仍看不到内容，也拿不到密码 |

**必须由法务在上线前闭环的三件事**

1. 共享功能是否使平台承担内容治理义务，以及在"技术上不可见"前提下的可行义务清单（冻结 + 删除是否足够）。
2. 用户协议与举报页话术：平台不扫描共享内容；处置手段限于冻结与整册删除；避免"平台不审核"被解读为"平台纵容"。
3. 肖像权/亲密影像未经同意传播的处置流程：平台只能按编号删除与整册删除，**无法主动发现**，需明确告知举报人这一限制。

**明确不做**：内容审核、举报后的内容取证、基于内容的成员封禁、公共相册广场、跨相册全局搜索。

### 8.9 数据流：成员与密码访客读取一张照片

```
成员打开相册（已持 AK_1…AK_e：登录后 UK 解各 epoch 信封，一次拉齐）
 ├─ 自己上传的 → 本地已有副本，用 FK 直接解密
 └─ 他人上传的
      ├─ GET /albums/{id}/assets → 服务端校验 active 成员 + 按 joined_epoch 过滤 → 元数据（含 key_epoch）
      ├─ 用 AK_{key_epoch} 解 asset_key_envelopes 里的 FK
      └─ 走公共尾段

密码访客打开相册（非成员）
 ├─ POST /albums/{id}/password:unlock → 限流下发全部 epoch 的密码信封
 ├─ 口令 + pwd_salt → Argon2id → KEK_pw_album → 逐个解出 AK_1…AK_e（全部成功才算对）
 └─ 之后与成员走同一条读路径，只是所有写接口都会被拒（只读）

公共尾段：POST /assets:batch-urls（服务端复核 ACL / unlock ticket + 限流）
          → 短时预签名 GET → 下载密文 → FK 解密 → 渲染（thumb 先到，preview/original 按需）
```

注意这里的**双闸门**：ACL 层（服务端验成员或访客票据）与密码学层（`AK` 解 `FK`）独立生效。对成员，ACL 可立即撤销；对密码访客，ACL 只能校验"已登录 + 有票据"，**真正的门是密码学**——服务端不校验密码是否正确，也无法校验。

### 8.10 配额与生命周期归属

| 项 | 规则 | 理由 |
| --- | --- | --- |
| 配额归属 | 资产计入**上传者**的配额；相册不设容量池 | 谁传谁付，避免"一人炸掉全家配额"的纠纷 |
| 相册资产上限 | 5000 张/册 | 防御性上限；单册过大时列表性能与轮换信封成本都会上升 |
| 对象复用 | 仅同相册、同 epoch 内去重（§5.4），跨相册不复用 | 跨册复用会泄露"两个相册里有同一张"，也破坏"素材属于一个相册"的归属语义 |
| 退出 / 被移除 | 不影响素材与配额（素材仍归相册，配额仍记在原上传者） | 避免"退出即删图"的争议 |
| 上传者注销 | 其上传的资产随注销硬删（相册内转墓碑），其他成员的资产不受影响 | 不做"平台代管他人内容"；成员看到的是条目消失而非报错 |
| 删除相册 | 整册入回收站 → 到期硬删资产、对象、全部 `AK`/`FK`/密码信封；上传者的 `used_bytes` 由后台任务重算 | 容器语义要求"删册即删内容"；配额必须异步补偿 |

### 8.11 为什么相册共享必须进 MVP

| 理由 | 说明 |
| --- | --- |
| 相册是容器，不是附加功能 | 素材从出生就在相册里。若 MVP 只做"一个人的相册"，那么成员、密码、轮换三条链路会在以后反向改写上传、删除、配额、同步四处核心逻辑——这正是本次模型修订的原因 |
| 共享就是产品差异点 | "手机空间解放 + 家人共看"是同一个购买理由：只有全家共用一个库，老照片才值得全部搬上来 |
| 密码是拉新入口 | 长辈/朋友不必被邀请成成员就能只读查看，这是最轻的分享路径（仍需登录，见 §1.3 A6） |
| 代价可控 | 密钥层级仍是三级，轮换只写信封（§8.4.4）；增量成本主要在加密层测试矩阵与文案评审 |

**MVP 内必须钉死的最小边界**（防止范围反弹）：不做一图多册、不做相册间移动、成员上限 20、不做自定义权限位、不做"密码访客一键转成员"的复杂引导（访客要上传就走注册 + 被邀请为 `upload` 成员）。

---

## 9. MVP 范围与明确不做的事

### 9.1 MVP 目标（5 个可验证的用户结果）

1. 用户能把手机里 1 万张照片/200 段视频完整备份进**相册**，**任意一张都能原样下载回来并逐字节校验一致**。
2. 备份完成后，用户能在相册里流畅浏览、按时间回看，并清楚知道"哪些已备份"。
3. 平台任何角色（含运维、DBA、云厂商）**都无法读取任何一张照片的内容**——这条要有可演示的证据（DB 里是密文、对象存储里是密文、无解密接口）。
4. **相册可共享**：成员按"可看/可上传"两档加入，能共同浏览与上传；移出成员后他看不到之后新增的内容，且平台侧无解密能力。
5. 用户删除的素材/相册在 30 天后**真的消失**（对象 + 封装 + 元数据），并可从备份中验证不复活。

### 9.2 MVP 功能清单

| 模块 | 包含 |
| --- | --- |
| 账号 | 邮箱注册/登录、口令解锁、恢复码生成与使用、设备列表与吊销、注销（7 天冷静期） |
| 相册容器 | 创建/改名/删除相册、默认相册"我的相册"、加密相册名、按相册浏览时间轴 |
| 成员 | 邀请（指定 `view`/`upload`）、接受、改权限、移除、主动退出、成员列表 |
| 相册密码 | 设置/修改/关闭、密码解锁只读浏览、强度校验与生成式口令、限流与审计 |
| 相册接入 | iOS PhotoKit 授权（含"部分照片"模式）、Android MediaStore；素材入指定相册 |
| 上传 | 后台上传、断点续传、自适应分片、仅 Wi-Fi/仅充电开关、进度与队列可见、失败重试 |
| 加密 | MK→UK 自举、AK 按 epoch 轮换、成员信封、密码信封、三档变体加密、同册同 epoch 秒传 |
| 浏览 | 相册时间轴（月/日分组）、缩略图网格、点开大图（preview→original 渐进）、视频播放 |
| 管理 | 回收站（30 天）、恢复、彻底删除、配额与用量、"已安全备份"标记与批量清理引导 |
| 对账 | 前后台切换、启动时增量同步（资产 + 相册 + 成员），修复漏传/漏删/漏轮换 |
| 运维 | 审计日志、举报冻结、配额告警、`minSupportedBuild` 强升、冻结账号 |

### 9.3 明确不做（并写明为什么）

| 不做 | 理由 |
| --- | --- |
| Web 主库 / 网页管理后台（面向用户） | 与 E2EE 根本冲突（§2.1） |
| 桌面客户端 | 不是核心场景，等移动端跑通（Phase 2） |
| 一图多册 / 相册间移动素材 | 需多份 `FK` 信封与跨册配额结算，破坏"素材属于一个相册"的简单心智（§8.3） |
| 面向陌生人的公开分享链接 | 无成员概念、无撤权，需独立的"每条分享一把 key + 可撤销网关"（§10.3） |
| 以图搜图、人脸聚类、OCR、场景识别 | E2EE 下需端侧模型，工程量大；且涉及生物识别（敏感个人信息）合规 |
| 视频转码、多码率、在线剪辑 | 服务端无密钥不能转码；端侧转码成本高，MVP 只存原视频 + 封面 |
| 照片编辑（滤镜/裁剪） | 不是本产品要解决的问题 |
| 自动删除手机本地照片 | 风险过高：误删不可逆。只做"已备份"标记 + 用户确认的批量删除引导 |
| 第三方相册导入（网盘/微信/其他云相册） | 数据源对接与合规成本高，非核心 |
| 多账号切换 / 组织空间 | 私人产品，一人一号 |
| 服务端"智能去重/相似图识别" | 无内容能力 |
| 旧数据迁移/兼容层 | 无历史包袱，不写（§7.6） |

---

## 10. 迭代路线

### 10.1 Phase 1（MVP，本文档范围）

见 §9.2。**上线门槛**：5 个目标全部通过 + 安全评审 + PIA 报告签署 + 相册密码的风险告知文案评审通过。

### 10.2 Phase 2（体验与规模）

- 相册间移动素材 / 一图多册：技术上只需用目标相册 `AK` 重封 `FK`（不重传字节），但要补齐跨册配额结算与"删除时以谁为准"的语义（§8.3）。
- 加密索引与端侧检索：端侧计算特征（时间/地点/人脸聚类结果），**索引本身加密**上传，服务端只做密文存储与回传 → 搜索在端上完成。
- 密钥轮换（"紧急换钥"）：生成 MK2，客户端批量用 MK1 解封各 `FK` 再用 MK2 重封装（只搬运约 100 字节/条，成本低），配合去重标签重建；`UK` 轮换单独一步（§8.7.1）。
- 增量派生图重建（规格升级）：只在端上做，任务化。
- 桌面端（只读 + 批量导入老照片）。
- 存储分层：90 天未访问转低频/归档层，读时预热。
- 分享能力（见 §10.3 设计要点）。

### 10.3 分享能力的设计要点（Phase 3，先记录约束以免走偏）

分享是"E2EE + 多主体访问"的经典难题，原则：

1. **每条分享独立一把内容密钥**（CK），由分享者客户端生成，仅包裹给被授权方（接收者公钥或口令派生的 KEK）。
2. 平台只存"密文 + 密钥封装 + 授权记录"，**永远不持有可直接解密内容的密钥**。
3. 分享必须可撤销：撤销 = 服务端删除封装与授权记录（内容立即不可解），并支持过期时间。
4. 公开链接型分享（无接收者身份）本质上是"把密钥放进 URL 片段"（fragment 不经服务端），这是唯一可与 E2EE 共存的公开分享形态；但它意味着**任何持有链接的人都能看**，需要水印提示与有效期限制。
5. 分享页是唯一允许的 Web 承载：只读、单条、短生命周期，不承载用户主库。

### 10.4 Phase 4（可选）

- 家庭空间（多主体共享库，密钥需按"共享库密钥"重新设计）
- 去中心化/自托管导出（用户可把密文 + 封装整体迁移到自己的对象存储）
- 端到端加密的缩略图规格自适应（按网络与设备 DP 动态选择）

---

## 11. 风险、成本与部署

### 11.1 关键技术风险

| # | 风险 | 影响 | 概率 | 缓解 |
| --- | --- | --- | --- | --- |
| R1 | **忘记口令 + 丢恢复码 = 永久丢数据** | 用户投诉/舆情 | 中 | 注册/设置/导出三处强提示；恢复码必须"抄写确认"后才允许继续；提供"每月提醒检查恢复码" |
| R2 | 后台任务被系统杀死（尤其国产 ROM） | "以为备份了其实没传" | 高 | 上传状态持久化 + 启动对账；前台通知保活；引导白名单；UI 只显示"已校验完成"为备份成功 |
| R3 | 客户端加密/缩略图带来的耗电与发热 | 差评、卸载 | 中 | 批处理限流、充电优先、可暂停、进度可见；旧机型降级到 8KB 分块与更小 thumb |
| R4 | iOS 后台传输的状态恢复缺陷 | 大量卡在"上传中" | 中 | 状态机全磁盘化；崩溃后可恢复；后台会话事件回放；灰度期重点观测 |
| R5 | 密钥体系实现错误（nonce 复用、密钥错配） | 灾难性（内容泄露/不可解） | 低但致命 | 只用 libsodium 高层 API；禁止自研密码学；对加密层做向量测试 + 属性测试（加解密往返、跨设备一致）；外部审计 |
| R6 | 去重导致跨用户关联 | 隐私事故 | 低 | 相册域 + epoch 域双重派生（§5.4）；评审红线 R2 禁止使用明文哈希做任何服务端索引 |
| R7 | 对象存储出口带宽成本失控 | 毛利为负 | 中 | 缩略图优先 + 本地缓存 + 密文走 CDN + 冷热分层；按用户限量（配额） |
| R8 | 删除不彻底（版本控制/备份残留） | 合规与信任风险 | 中 | 关闭版本控制；密钥销毁兜底；删除演练（含从备份恢复后重放删除队列） |
| R9 | E2EE 与内容监管的冲突 | 法律风险 | 中 | 法务前置；按 assetId 定向删除能力；协议明确能力边界 |
| R10 | 供应链依赖（libsodium/Flutter 插件） | 构建失败或漏洞 | 低 | 锁定版本 + 校验和 + 私有镜像；关键依赖做源码审计 |
| R11 | 首次备份 2 万张时的服务端限流误伤 | 新用户流失 | 中 | 限流按"用户 + 变体"分桶，批量接口单独配额；提供"排队中"而非失败 |
| R12 | 司法调取期望与能力不匹配 | 沟通成本 | 低 | 提前准备技术说明文档（可验证的"无密钥"证明） |
| R13 | 共享相册的 epoch 轮换遗漏（"移除但没换锁"） | 撤权变假象 | 中 | 移除与 rekey 绑成同一动作（无独立 DELETE 接口）；24 小时未完成即告警；评审红线 R12 |
| R14 | 成员管理被滥用为"陌生人传播通道" | 合规与舆情 | 中 | 成员上限 20、无公开链接、需双向同意、举报即冻结（§8.8） |
| R15 | 用户误解"移出成员 = 收回已发照片" | 投诉/纠纷 | 高 | 邀请页、移除确认页、帮助中心三处固定文案（§8.4.4）；产品文案评审纳入上线门槛 |
| R16 | 相册密码被离线暴破 | 整册内容泄露 | 中 | 三层防护（高成本 KDF + 强度下限 + 下发限流）+ 量化风险告知（§8.5.3）；把"密码相册"定位为家庭场景而非商业机密场景 |
| R17 | 密码被转发给非预期的人 | 内容外泄且无法追责到个人 | 中 | 二次确认文案 + 优先级引导"给具体某人请用成员"；服务端记录"哪账号解锁过"以便事后追溯（§8.5.4） |

### 11.2 成本估算思路（单位经济模型）

**公式**：

```
月成本 ≈ 存储量(TB) × 存储单价
       + 月出口流量(TB) × 出口单价（或 CDN 单价）
       + 请求数(百万) × 请求单价
       + 计算（API/worker 实例 + 数据库 + Redis）
       + 备份与跨区复制
```

**单位假设（用于定价决策，非采购报价）**：

| 项 | 假设值 | 说明 |
| --- | --- | --- |
| 人均备份量 | 20 GB（首年） | 含原图 + 派生图（派生图约占 5–8%） |
| 存储单价 | ¥0.10–0.12 /GB/月（标准）；¥0.06–0.08（低频） | 云对象存储量级；自建 MinIO 需计机器与运维 |
| 月回看流量 | 人均 2–3 GB | 主要来自 preview（原图按需） |
| 出口单价 | ¥0.5 /GB 直连；¥0.15–0.25 /GB 经 CDN | **密文可放心走 CDN**（缓存的是乱码），这是 E2EE 的一个隐藏红利 |
| 请求 | 每用户每月约 2 万次（含 presign/GET） | ¥0.01/万次量级，可忽略 |

**推算**（5 万注册用户，人均 20 GB，30% 月活）：

| 项 | 量 | 月成本 |
| --- | --- | --- |
| 存储 | 1000 TB | ≈ ¥100,000–120,000（分层后 ≈ ¥80,000） |
| 出口（进 CDN） | 30 TB（1.5 万活跃 × 2 GB） | ≈ ¥6,000–8,000 |
| API/Worker/DB/Redis | 4–6 台 4C8G + 托管 PG | ≈ ¥12,000–18,000 |
| 备份与监控 | — | ≈ ¥5,000 |
| **合计** | | **≈ ¥120,000 / 月 → 人均 ≈ ¥2.4/月（按注册）/ ¥8/月（按活跃）** |

**结论与对策**：

1. 成本主体是**长期存储**（占比 > 70%），因此定价必须按容量分档，而不是"无限空间"。
2. 关键杠杆：① 冷热分层（90 天未访问下沉，降 30–40%）；② 派生图与本地缓存的命中率；③ 密文走 CDN（比直连便宜 50–70%）。
3. **不建议自建对象存储**：MinIO 集群的运维人力（至少 0.5 人）远超节省的存储费用，且可靠性风险高。等到存储成本 > ¥20 万/月时再评估。
4. **成员与密码几乎不增加存储成本**：加成员只多 `album_key_envelopes`（成员数 × epoch 数，个位数到十几条/人），密码只多 `album_password_envelopes`（epoch 数条），每条约 80–100 字节；素材不复制、不重复计费。密码的额外成本在**客户端算力**（每次解锁一次 Argon2id，约 1.5 s）。

### 11.3 部署形态建议

**MVP（单区域，境内）**：

```
                  ┌── CDN（境内，只缓存密文）──┐
客户端 ──TLS──> LB ──> API 副本 ×2（无状态，可横向扩）
                       │        │
                  PostgreSQL 16（主 + 只读副本，托管；PITR 7 天，全量备份 30 天）
                  Redis（主从，限流/幂等）
                  Worker ×1–2（同二进制，`--mode=worker`）
                       │
                  S3 兼容对象存储（云托管，私有桶 + SSE + 无版本控制 + 生命周期）
                  KMS（SSE 与 JWT 签名密钥）
控制面：admin（内网 + 堡垒机 + 2FA），与数据面不同子网
```

| 决策 | 选择 | 理由 | 排除 |
| --- | --- | --- | --- |
| 编排 | MVP：单机 Docker Compose 或 3 台 VM；上量后迁 K8s | 团队无 SRE，K8s 前期是纯成本 | 一上来 K8s（运维税过高） |
| 数据库 | 托管 PG（不自己装） | 备份/PITR/主从是命门，托管更稳 | 自建 PG（可接受但需专人） |
| 对象存储 | 云托管 S3 兼容 | 可靠性 11 个 9 靠供应商 | 自建 MinIO（Phase 4 再评估） |
| 多区域 | MVP 单区域 | 用户与合规都在境内；多区域带来密钥与数据归属复杂度 | 一开始就多区域 |
| 灾备 | RPO ≤ 24h（备份）、RTO ≤ 4h；对象存储开跨区复制（可选，成本敏感） | 影像库重建成本高，但可用备份 + 客户端仍有本地副本兜底 | 双活（成本不值） |
| 可观测 | Prometheus + Grafana + 自建日志（Loki） | 指标不含内容 | SaaS APM（可能带走元数据） |

**容量与扩容触发线**：

| 指标 | 阈值 | 动作 |
| --- | --- | --- |
| API P95 | > 300 ms | 加副本 / 查慢查询 |
| 上传失败率 | > 2% | 检查对象存储与限流配置 |
| jobs 积压 | > 10,000 或延迟 > 10 min | 加 worker；评估迁 MQ |
| PG 连接数 | > 70% | 引入 PgBouncer |
| 单区域存储 | > 500 TB | 评估分层与多桶分片 |

---

## 12. 工程约定与评审红线

### 12.1 仓库结构（首次落地时按此建立）

```
well-time/
├── docs/ARCHITECTURE.md          # 本文件
├── apps/mobile/                  # Flutter
│   ├── lib/
│   │   ├── feature/              # 按功能：timeline / upload / trash / settings / account
│   │   ├── core/crypto/          # MK/FK、secretstream、恢复码（唯一允许碰密钥的目录）
│   │   ├── core/db/              # Drift schema 与迁移
│   │   ├── core/sync/            # 上传状态机、重试、对账
│   │   └── core/api/             # DTO 与 client（无业务逻辑）
│   ├── ios/  android/            # 原生通道：PhotoKit / MediaStore / URLSession / WorkManager
│   └── test/                     # 加密向量、状态机、去重
├── server/                       # Go
│   ├── cmd/{api,worker,admin}/
│   ├── internal/{auth,upload,asset,account,keys,storage,port}/
│   ├── internal/platform/{pg,redis,s3,obs,log}/
│   ├── migrations/
│   └── openapi.yaml              # 接口契约唯一来源
└── deploy/                       # compose、IaC、告警规则
```

### 12.2 代码规范

| 侧 | 约定 |
| --- | --- |
| Go | `gofmt`/`gofumpt` + `golangci-lint`（禁止 `panic` 在请求路径、禁止 `context.Background` 在 handler 内、错误必包装）；SQL 全部走 `sqlc`，禁止字符串拼接 |
| Dart | `flutter analyze` 零警告；Riverpod 代码生成；禁止在 widget 中直接发网络请求 |
| 提交 | Conventional Commits；每个 PR 必须含"安全影响"一行（有/无 + 说明） |
| 测试 | 加密层、上传状态机、删除/清理链路必须有单测；`/v1` 每个写接口必须有幂等测试 |
| 文档 | 接口变更先改 `openapi.yaml` 再改实现；架构决策变更以 PR 形式改本文件 |

### 12.3 评审红线（触碰即拒）

| 编号 | 红线 | 为什么 |
| --- | --- | --- |
| R1 | 服务端出现任何"解密/读取对象内容"的代码路径 | 一旦存在，能力就存在，制度约束会失效 |
| R2 | 上传明文哈希、原始文件名、完整 EXIF、精确 GPS 到服务端 | 数据最小化；这些字段会被用于关联与画像 |
| R3 | 日志/埋点/崩溃上报中出现密钥、明文、明文路径、assetId 之外的标识 | 日志是最常见的泄露渠道 |
| R4 | 跨模块直接读别的模块的表（绕过 `internal/port` 接口） | 模块化单体的边界一旦破，就退化成泥球 |
| R5 | 引入第三方分析/广告/推送 SDK（未做数据流评审） | 供应链风险（T9） |
| R6 | 对象存储桶开启公共读、开启版本控制、预签名 URL 有效期 > 15 min | 直接导致泄露或"删不掉" |
| R7 | 自研密码学原语（自写 AES 模式、自造 KDF） | 只用 libsodium / 平台 CryptoKit 的高层 API |
| R8 | 用自增/顺序 ID 对外暴露 | 泄露业务量、可枚举（§7.1） |
| R9 | 新增"兼容旧版本"的分支代码 | 产品无历史包袱，兼容层是纯负债（§7.6） |
| R10 | 静默删除用户手机本地文件 | 误删不可逆 |
| R11 | 任何"陌生人可达"的共享路径（公开链接、搜索发现、推荐），或把 `AK` 以任何形式交给服务端 | 直接摧毁 §8.8 的结构性约束，且会把产品从私人工具变成内容平台（法律义务完全不同） |
| R12 | 用"只改 ACL 不换 `AK`"实现移出成员 | 撤权变成假象：被移出者仍持有当前 `AK`，任何一条密文泄露路径都能解密 |
| R13 | 相册名、成员名单、邀请关系明文入库 | 元数据泄露；"离婚材料""体检"这类相册名的敏感度不低于照片本身 |
| R14 | 上传相册密码（或其哈希、验证器），或让服务端参与密码校验 | 一旦上传，密码就进入平台信任边界，§8.5 的全部承诺作废 |
| R15 | 给密码访客任何写权限（上传、改权限、改密码） | 破坏"密码 = 只读"的语义，且让无身份的共享秘密获得写能力 |

---

## 附录 A：关键决策记录（ADR 汇总）

| # | 决策 | 备选 | 结论 | 一句话理由 |
| --- | --- | --- | --- | --- |
| ADR-1 | 产品形态：仅双端 App | 加 Web 主库 | 仅双端 | Web 无法安全持有密钥 |
| ADR-2 | Flutter | RN / 双原生 / KMP | Flutter | 双端一套 UI，重活下沉原生 |
| ADR-3 | 真 E2EE | SSE / HSM 托管 / 混合 | E2EE | "看不了" > "承诺不看" |
| ADR-4 | 客户端生成缩略图 | 服务端生成 | 客户端 | 服务端能生成 = 能看 |
| ADR-5 | 直传对象存储 | API 中转 | 直传 | 省带宽、少暴露面 |
| ADR-6 | 用户域确定性去重 | 全局哈希去重 | 用户域 | 防跨用户确认攻击 |
| ADR-7 | 80 bit 随机 + Base32（16 字符） | UUID / Snowflake / 64 bit | 16 字符 | 短、可离线、不可枚举 |
| ADR-8 | 口令 + 恢复码双封装 | 仅设备间批准 | 双封装 | 设备丢光也能恢复 |
| ADR-9 | 模块化单体 + PG outbox | 微服务 + Kafka | 单体 | 团队规模与峰值不匹配 |
| ADR-10 | 不做兼容层 | 保留双版本分支 | 不做 | 无历史客户端 |
| ADR-11 | 关闭对象版本控制 + 密钥销毁兜底 | 依赖软删除 | 硬删 + 擦除 | "真删除"是卖点 |
| ADR-12 | 密文走 CDN | 全部回源 | 走 CDN | 缓存的是乱码，安全且便宜 |
| ADR-13 | **相册即容器**（删掉"个人库"这一层） | 个人库 + 附属共享相册 | 相册即容器 | 成员、密码、密钥、权限都挂在相册上；两层模型会让上传/删除/配额/同步四处出现双轨逻辑 |
| ADR-14 | 相册密钥 `AK` 按 epoch 轮换 + 用户身份密钥 `UK` 分发 | 服务端托管 / 每资产每成员单独包裹 | AK + UK | 信封数 O(成员) 而非 O(资产×成员)，且新设备可独立自举 |
| ADR-15 | `AK` 只包裹 `FK`，不参与内容加密 | `FK` 由 `AK` 派生且不可换封 | 解耦 | 轮换/epoch 冲突只重封信封，不重传字节 |
| ADR-16 | 轮换只断未来，不重加密历史 | 全量重加密 | 只断未来 | 全量重加密成本极高而安全收益≈0（对方已下载） |
| ADR-17 | 新成员默认可见全部历史（`full`） | 默认不可见（`from_join`） | 默认 `full` | 与"家庭相册"预期一致；严格场景显式选择 |
| ADR-18 | 相册密码离线校验（`Argon2id` → `KEK_pw` → 包裹 `AK`） | 服务端校验密码 / PAKE | 离线校验 | 需求明确要求服务端不可校验；PAKE 缺少可审计的客户端实现（§8.5.3） |
| ADR-19 | 密码信封覆盖全部历史 epoch | 只覆盖当前 epoch | 覆盖全部 | 否则密码访客看不到老照片，功能残废；成本仅 N 条信封 |
| ADR-20 | 权限只有"可看 / 可上传"两档 | 增加"仅上传" | 两档 | "仅上传"在密钥上不可能（能加密就能解密），只会制造假安全 |

## 附录 B：术语

| 术语 | 含义 |
| --- | --- |
| MK | Master Key，用户根密钥，32 字节随机，仅存于客户端内存与密文封装中 |
| KEK | Key Encryption Key，用于包裹 MK 的密钥（由口令或恢复码派生） |
| FK | File Key，单个变体的内容密钥；= `HKDF(AK_e, "fk"‖hash)`（同册同 epoch 内确定，便于秒传） |
| UK | User Key，用户身份密钥对（X25519）；私钥被 MK 包裹存服务端，公钥用于接收相册密钥 |
| AK | Album Key，相册密钥，32 字节随机；包裹相册内各资产的 FK，并加密相册名 |
| KEK_pw_album | 由相册密码 + 相册盐经 Argon2id 派生的密钥，用于包裹 `AK`（非成员只读入口） |
| 密码访客 | 已登录但非成员的账号，凭相册密码只读访问；无身份、无法按人撤销 |
| epoch | 相册密钥的版本号；每次"访问集合变化"就 +1 并换一把新 AK |
| rekey | 轮换动作：成员变更 + epoch+1 + 重写全部 AK 信封 + 重加密相册名的**原子提交** |
| ECIES | 用对方公钥加密的封装方式（X25519 协商 + HKDF + AEAD），封装的是一次性对称密钥 |
| 双闸门 | 共享访问同时受 ACL 层（服务端校验成员）与密码学层（AK 解 FK）约束，两层独立 |
| 变体 Variant | 同一资产的不同规格（thumb / preview / original / video_poster），各自独立加密对象 |
| 秒传 | 命中同用户已有密文对象，跳过字节上传 |
| 墓碑 Tombstone | 已删除资产的同步标记，供增量同步感知删除 |
| 密码学擦除 | 销毁密钥使残留密文永久不可解，作为物理删除的兜底 |
| DPIA/PIA | 个人信息保护影响评估 |

---

## 附录 C：MVP 验收清单（可直接作为提测项）

**功能**

- [ ] 1 万张照片批量备份完成，失败可续传，进程被杀后状态不丢
- [ ] 任意 100 张原图下载后逐字节校验与本地一致（服务端不可参与校验明文，客户端自行比对）
- [ ] 弱网（限速 128 KB/s、丢包 5%）下上传不中断，分片自适应生效
- [ ] 去重：同账号两台设备备份同一批照片，第二次字节上传量为 0（派生图除外）
- [ ] 回收站 30 天到期后：对象 404、`asset_files` 无记录、`storage_objects.refcount=0`
- [ ] 设备吊销后，该设备下次联网自动清除本地密钥与缓存

**安全**

- [ ] 在 DB 中直接查询，无法得到任何可解出内容的字段（人工审计）
- [ ] 对象存储中随机取 10 个对象，全部无法识别格式（`file` 命令返回 data）
- [ ] admin 账号尝试调用任何对象读取接口，代码层不存在该路径
- [ ] 恢复码可完成"新设备 + 忘记口令"的完整恢复
- [ ] 预签名 URL 超过 15 分钟后全部失效
- [ ] 日志抽样 1000 条，无明文、无密钥、无路径、无原始文件名

**合规**

- [ ] 相册权限单独同意书上线
- [ ] 隐私政策包含"口令丢失不可恢复""备份最迟 30 天过期"的明确表述
- [ ] 导出功能可用（加密包 + 客户端解密）
- [ ] 注销流程 7 天冷静期 + 硬删 + 备份重放验证

**相册容器、成员与密码（MVP 验收项）**

- [ ] 注册后自动存在"我的相册"，首张照片无需先建相册即可备份
- [ ] 邀请 → 接受 → 任一成员代补信封 → 新成员可读，全链路无需邀请者在线
- [ ] `view` 成员调用写接口全部被拒（`ALBUM_ROLE_INSUFFICIENT`），且**没有任何"仅上传"入口**
- [ ] 移出成员后：ACL 立即失效；同一次 rekey 完成换锁；被移出者读不到 epoch+1 的新内容
- [ ] `from_join` 策略下，新成员列表中不出现任何"加入前条目"或其占位
- [ ] 离线设备在他人 rekey 后上传，触发 `ALBUM_EPOCH_STALE` 并**只重封信封**完成重提（抓包确认无内容重传）
- [ ] 并发 rekey 只有一个成功，另一个收到 `ALBUM_EPOCH_CONFLICT` 且不产生脏信封
- [ ] 设密码后：密码访客能看**全部历史**（含 epoch 1）；解错密码时 AEAD 失败、且**服务端日志中没有任何"密码错误"记录**
- [ ] 改密码后：旧密码立即失效；旧密码持有者对 epoch+1 之后的内容不可读
- [ ] 关闭密码后：未解锁的访客立刻失去访问，已解锁者仍能读旧内容（行为符合 §8.5.2 的描述）
- [ ] 弱口令（如 `abc12345`、与相册名相似）在客户端被强度校验拦下；生成式 6 词口令可直接使用
- [ ] `password:unlock` 触发限流并写入审计；单账号对同一相册第 6 次请求在 15 分钟内被拒
- [ ] 删除相册 → 整册（含他人上传素材）入回收站 → 30 天后对象、`AK`/`FK`/密码信封、相册行全部消失；上传者配额被正确重算
- [ ] 服务端侧全链路检查：DB 中无 `AK`/`FK` 明文、无相册名明文、无密码或其哈希

---

**文档维护**：本文档与代码同仓同 PR 流程。任何偏离本文件的实现，必须在 PR 描述中显式说明并附"是否影响隐私承诺"的判断；影响隐私承诺的偏离需架构 + 安全双签。
