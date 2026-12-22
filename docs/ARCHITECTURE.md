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
| 产品形态 | 仅 iOS + Android，不做 Web 主库、MVP 不做桌面 | 素材产生在手机；浏览器无法安全长期持有密钥，Web 主库与 E2EE 天然冲突（§2） |
| 客户端技术 | Flutter + 原生通道模块 | 双端一套 UI，重活（相册、后台上传、加密、解码）下沉原生（§2.2） |
| 缩略图/预览 | **客户端生成并加密**，服务端只存不透明密文 | 服务端能生成缩略图 = 服务端能看照片（§4.4、§6.3） |
| 密钥托管 | 口令派生 KEK + 恢复码双封装，服务端永不接触主密钥 | 兼顾"换手机能恢复"和"平台不可见"（§6.3） |
| 共享相册 | 组密钥（AK）+ epoch 版本化 + 用户身份密钥（UK）分发，服务端仍无解密能力 | 与 E2EE 不冲突，冲突的是"撤权"与"审核"两项能力（§8） |
| 去重 | 用户域内确定性派生密钥 → 同图同密文 → 秒传 | 跨用户不可比，组内可秒传（§5.4） |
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
| A4 | 不承接内容社区/公开分享；共享相册仅限受控邀约（≤20 人，Phase 2） | 一旦做公开分享，"平台不可见内容"这条卖点要重新定义（§10.3） |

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
| 分享页（Web） | ❌ MVP 不做，Phase 3 | 分享需要独立的"每条分享一把内容密钥"的能力网关，是独立安全设计，不放进 MVP（§10.3） |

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

1. **"我们看不到你的照片"是真的，不是承诺。** 照片在你手机上加密，密钥只有你的设备和你的口令能解出来。服务器上存的是乱码，我们的工程师拿到的也是乱码。
2. **"换手机能拿回来"。** 新手机登录 + 口令即可恢复；另外给你一份 24 词的恢复码，写在纸上收好，它是你忘记口令时唯一的后路。
3. **"忘记口令 = 数据回不来"。** 这句不好听，但必须说清楚：没有任何后门，也就没有"客服帮你重置"。我们宁可让你骂一句，也不留一个能被别人利用的万能钥匙。
4. **"删除是真删除"。** 回收站保留 30 天，之后原图、预览图、密钥记录一起消失。我们不会偷偷留一份。
5. **"手机能腾出空间，但删除动作由你确认"。** 我们标记出"已安全备份"的照片，批量清理由你点确认——我们不会替你删手机里的东西。
6. **"出问题时不问你要照片"。** 客服只需要一个资源编号（16 位），永远不需要你上传照片或截图。
7. **"共享相册只给'你和你指定的人'看"。** 相册里我们同样看不到内容；但要知道两件事：移出成员后他看不到之后新增的照片，**已经看过的收不回来**；共享相册里的内容我们不扫描，举报后能做的是冻结相册或整册删除。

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
| `api/album` | 相册 CRUD、成员生命周期、AK 信封中转、epoch 轮换的原子提交、共享资产索引与 ACL | 不持有任何 AK、不代做信封、不判断内容 |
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
① 扫描     PhotoKit/MediaStore 增量变更（changeToken / 版本号）→ 得到新增/修改/删除
② 指纹     读取文件流 → BLAKE3 明文哈希 → dedupeTag = HMAC(k_dedupe, hash)   ※明文哈希不上传
③ 加密     派生 FK = HKDF(MK, "fk" || hash)；secretstream 流式加密到临时文件（8KB→64KB 分块）
           → 得到 ciphertextSize / ciphertextSha256
④ 申请     POST /v1/uploads:batch（最多 50 个）
           ├─ 服务端发现同用户已有同 ciphertextSha256 对象 → 返回 reused=true（秒传，④ 直接跳 ⑥）
           └─ 否则返回 uploadId + 每片预签名 PUT URL（或单 PUT）
⑤ 直传     客户端 PUT 到对象存储（不经过业务服务器，零中转带宽）
⑥ 完成     POST /v1/uploads/{id}/complete {parts:[{n,etag}]}
           ├─ 服务端 CompleteMultipartUpload + HEAD 校验大小
           └─ 校验 x-amz-checksum-sha256 与声明一致（不一致 → 删除对象，返回失败）
⑦ 提交     POST /v1/assets:batch {assetId, meta, files:[...]}（幂等，可重放）
⑧ 对账     客户端把本地状态置为 backed_up；周期任务比对服务端 sync 游标补齐漏网
```

**为什么"直传对象存储"是硬要求**：中转会让 API 层成为带宽瓶颈与成本中心（同一份字节要进出两次），并且多一跳就多一个可读取明文的位置（虽然是密文，但少一处暴露面）。

**加入共享相册时（§8）**：⑦ 的提交额外携带 `key_epoch` 与 `album` 域的 FK 信封。若该资产此前已在个人库，则**不重传任何字节**——只新增一条 FK 信封与一条 `album_assets` 引用（同一对象被两个访问域授权）。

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

**本方案**：

```
dedupeTag  = HMAC-SHA256(k_dedupe, BLAKE3(明文))     // k_dedupe = HKDF(MK, "dedupe")
FK         = HKDF(MK, "fk" || BLAKE3(明文))          // 确定性文件密钥
nonce      = HKDF(MK, "nonce" || BLAKE3(明文))       // 确定性 nonce
```

- **用户域隔离**：`k_dedupe`、`FK`、`nonce` 全部由该用户的 MK 派生。两个不同用户拥有同一张照片 → 完全不同的 tag、不同的密钥、不同的密文 → 服务端无法关联，也无法被第三方"确认"。
- **同用户内可去重**：同一账号多设备重复备份同一张图，得到完全相同的密文 → 服务端按 `(user_id, dedupeTag)` 命中 → 秒传（不上传字节）。
- **明文哈希不出设备**：服务端只见 HMAC 后的 tag，不见原始指纹。
- **确定性加密的安全边界**：我们让"同明文 → 同密钥 → 同 nonce → 同密文"。nonce 复用只发生在"同一密钥 + 同一明文"的情形，密文完全相同，不构成 AEAD 的 nonce 复用漏洞。影像文件熵高，也不存在"低熵明文可枚举"的问题。
- **限制**：用户根密钥轮换（§6.3.4）会改变 `FK` 派生结果，去重索引需重建（后台任务重算 tag，成本低）。
- **相册内不做秒传**：成员新拍到相册里的素材，`FK` 改为**随机生成**而非派生（因为 `AK` 会随 epoch 轮换，派生式 FK 会把内容绑定到某个 epoch，轮换就得重传字节）。代价是两名成员上传同一张图会存两份；收益是轮换只重写信封（§8.2）。

### 5.5 大量小文件场景（真实用户首次备份 2 万张照片）

这是最容易把系统打挂的场景，逐条应对：

| 问题 | 措施 |
| --- | --- |
| HTTP 请求数爆炸（每图 3 个变体 × 4 次请求 = 24 万次） | ① 批量签发：`uploads:batch` 一次 50 个；② 批量提交：`assets:batch` 一次 100 个；③ 小文件（< 1 MB）一律单 PUT，不走 multipart |
| 服务端 presign 成为 CPU 热点 | presign 无 IO，但需限流：每用户 20 req/s，令牌桶；超限直接 429 + `Retry-After`，客户端退避 |
| SQLite 写放大 | 单写队列 + 事务批提交（每 50 条或 200 ms 一次）；WAL 模式 |
| 内存溢出 | 扫描/加密全程流式，任何单文件不整份读入内存；缩略图解码用采样解码（`inSampleSize` / `CGImageSourceCreateThumbnailAtIndex`） |
| 对象存储热分区 | 对象 key 前缀按 `u/{uid前2位}/{uid}/{yyyymm}/` 打散，避免同一前缀高并发写 |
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
| T6 | 账号被盗（口令泄露） | 撞库、钓鱼 | Argon2id 强 KDF + 设备绑定 + 异地登录二次验证 + 新设备需恢复码或旧设备批准 | 口令泄露 = 内容泄露（这是口令即密钥模型的必然，已在产品文案中明示） |
| T7 | 服务端被入侵后持久化 | 拿到 DB + 存储 | 无 MK、无 FK、无明文；拿到的是密文与封装 | 可删除数据（可用性攻击），不能读取 |
| T8 | 内部人员批量导出 | 离职前拖库 | 控制面网络隔离 + 无内容导出能力 + 导出操作双人审批 + 审计 | 元数据可导出（受审计约束） |
| T9 | 供应链投毒（SDK/依赖） | 第三方分析 SDK 上传相册 | 零第三方分析 SDK；依赖锁定 + 校验和；崩溃上报自建且脱敏 | 客户端本身被攻破则无解（终端信任是边界） |
| T10 | 监管/司法调取 | 收到协查函 | 只能提供元数据；无法提供内容（客观不能） | 需法务提前沟通"技术不可行"这一事实 |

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
| 分享 / 共享相册 | 组密钥需要成员生命周期与轮换机制 | 共享相册已设计：组密钥 `AK` + epoch + 身份密钥 `UK` 分发，服务端仍无解密能力（§8）；面向陌生人的公开链接仍不做（§10.3） |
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
| 密钥派生 | HKDF-SHA256 | 每次带不同 `info` 标签 | 所有子密钥来源唯一 |
| 内容指纹 | BLAKE3（回退 SHA-256） | 256 bit | 只在本机使用，不上传原值 |
| 去重标签 | HMAC-SHA256 | key = `k_dedupe` | 用户域隔离 |
| 设备密钥对 | X25519（或 P-256，随平台） | — | 仅用于包裹 MK，不做签名 |
| 传输 | TLS 1.3 + 证书 Pinning（叶子或中间 CA） | — | 拒绝降级到 1.2 |

**国密合规预留**：`alg` 字段（见 §7.2 `asset_files.alg`）用于标识算法套件（`xchacha20p1305-1` / `sm4gcm-1`）。若后续需要满足商用密码合规要求，可新增 SM4-GCM + SM3 + SM2 套件，客户端按套件标识处理；**架构上不做双套件并行兼容逻辑**（新装用户直接用新套件，历史数据在密钥轮换任务中迁移）。

#### 6.3.2 密钥层级

```
        用户口令 P                                    恢复码 R（24 词 / 32 字节）
            │                                                │
   Argon2id(salt_auth)                              HKDF("recovery")
            │                                                │
        AuthKey  ──► 服务端存 HMAC(pepper, AuthKey)      KEK_rec
            │            （服务端永不见 P）                    │
            │                                                │
   Argon2id(salt_mk)                                         │
            │                                                │
        KEK_pw ────┐                              ┌─────── KEK_rec
                   ▼                              ▼
              ┌────────────────────────────────────────┐
              │   MK（32B 随机主密钥，唯一根密钥）        │   ← 服务端只见两个封装密文
              └────────────────────────────────────────┘
                   │                    │
        HKDF("fk"||hash)        HKDF("dedupe")
                   ▼                    ▼
              FK（每文件）          k_dedupe
                   │
        XChaCha20-Poly1305 加密
                   ▼
        thumb / preview / original 三份密文（对象存储）
```

**关键性质**：

- 服务端持有的只有：`MK` 的**密文封装**（两份：口令封装、恢复码封装）、设备公钥、以及各文件的 `FK` 封装。**没有任何一份材料能在没有用户口令或恢复码的情况下解出 MK。**
- `MK` 从不落盘明文，只在解锁期间驻留内存，超过 5 分钟无操作自动清除并要求重新解锁（可配置）。
- 服务端**不存** `AuthKey` 原文，只存加 pepper 的 HMAC，即使 DB 泄露也无法直接重放登录。
- **共享相册在此之上再叠加两级密钥**（用户身份密钥 `UK`、相册密钥 `AK`），服务端对这两级的处理方式完全相同——只中转密文信封，见 §8.2 的完整层级图。

#### 6.3.3 新设备如何拿到 MK（自举流程）

```
新设备：输入邮箱 + 口令
  ├─ GET /v1/auth/kdf-params?email=…   → {salt_auth, salt_mk, argon2 参数}（salt 非秘密；对不存在邮箱返回随机值，防枚举）
  ├─ 本机算 AuthKey → 登录 → 拿到 accessToken
  ├─ GET /v1/keys/me → 得到 mkEnvelopePw（密文）+ 设备列表
  ├─ 本机算 KEK_pw → 解封 mkEnvelopePw → 得到 MK（内存）
  ├─ 生成设备 X25519 密钥对 → 公钥上传，MK 用设备公钥包裹后上传 → 服务端存设备封装
  └─ 完成：此后该设备可用设备私钥解封 MK，无需每次输口令（口令仅在"重新解锁"时需要）
```

**为什么不用"已有设备批准"作为唯一路径**：用户可能只剩一台设备且已丢失。口令 + 恢复码必须能独立完成自举，否则"设备丢失即数据丢失"。

#### 6.3.4 设备丢失后的恢复方案

| 场景 | 处置 | 用户可感知的结果 |
| --- | --- | --- |
| 手机丢失，仍记得口令 | 新设备登录（口令即可，无需旧设备）→ 在"设备管理"吊销丢失设备 | 丢失设备下次联网时 token 失效，客户端**主动清除本地密钥与缓存**（远程擦除指令） |
| 手机丢失 + 忘记口令 | 用 24 词恢复码登录 → 设新口令（重新封装 MK）→ 吊销旧设备 | 数据全在，口令已换 |
| 口令与恢复码都丢失 | **无法恢复** | 产品必须在多处置入该警告：注册时、设置恢复码时、导出时 |
| 怀疑口令已泄露 | 改口令（重新封装 MK）+ 吊销全部设备 + 可选密钥轮换（§6.3.4） | 攻击者失去未来访问能力；**已下载到其设备的明文无法收回**（如实告知） |
| 手机丢失，且该用户在某共享相册中 | 吊销设备 → 改口令（MK 轮换，`UK` 保留，相册访问不中断）→ 怀疑身份密钥泄露时再轮换 `UK` → 建议相册 owner 触发一次 rekey | 旧设备读不到**新**内容；已缓存内容无法远程销毁。**注意：单纯轮换相册密钥对"当前成员的失窃设备"无效**，详见 §8.6.1 |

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
-- 账号
CREATE TABLE users (
  id                  char(16) PRIMARY KEY,          -- 客户端生成
  email               citext UNIQUE NOT NULL,
  auth_salt           bytea NOT NULL,                -- 公开，用于 AuthKey 派生
  mk_salt             bytea NOT NULL,                -- 公开，用于 KEK_pw 派生
  argon2_params       jsonb NOT NULL,                -- {m,t,p}，便于未来升级参数
  auth_hash           bytea NOT NULL,                -- HMAC(pepper, AuthKey)，不可逆
  mk_envelope_pw      bytea NOT NULL,                -- MK 被 KEK_pw 包裹
  mk_envelope_rc      bytea NOT NULL,                -- MK 被 KEK_rec 包裹
  state               text  NOT NULL DEFAULT 'active',  -- active | pending_deletion | disabled
  deletion_due_at     timestamptz,                   -- 注销冷静期
  quota_bytes         bigint NOT NULL DEFAULT 107374182400,  -- 100 GiB
  used_bytes          bigint NOT NULL DEFAULT 0,
  created_at          timestamptz NOT NULL DEFAULT now()
);

-- 设备（每设备一把 MK 封装）
CREATE TABLE devices (
  id                  char(16) PRIMARY KEY,
  user_id             char(16) NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name                text NOT NULL,
  platform            text NOT NULL,                 -- ios | android
  pub_key             bytea NOT NULL,                -- X25519 公钥
  wrapped_mk          bytea NOT NULL,                -- MK 被设备公钥包裹
  refresh_token_hash  bytea,                         -- 旋转后只留存哈希
  last_seen_at        timestamptz,
  revoked_at          timestamptz
);

-- 资产（用户可见的"一张照片/一段视频"）
CREATE TABLE assets (
  id                  char(16) PRIMARY KEY,
  user_id             char(16) NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  state               text NOT NULL DEFAULT 'active',  -- active | trashed | purged
  media_type          text NOT NULL,                   -- photo | video
  taken_at            timestamptz,                     -- 客户端解析 EXIF 后上传（可空，未知则用上传时间）
  width               int,
  height              int,
  duration_ms         int,
  dedupe_tag          bytea NOT NULL,                  -- HMAC(k_dedupe, 明文哈希)
  ciphertext_size     bigint NOT NULL,                 -- 三档变体合计
  seq                 bigint NOT NULL,                 -- 同步游标（全局序列，用户内单调）
  trashed_at          timestamptz,
  purge_after         timestamptz,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, dedupe_tag)
);
CREATE INDEX ON assets (user_id, state, taken_at DESC, id DESC);  -- 时间轴主查询
CREATE INDEX ON assets (user_id, seq);                            -- 增量同步
CREATE INDEX ON assets (purge_after) WHERE state = 'trashed';     -- 到期清理扫描

-- 变体（一个资产 1~3 个变体，各自独立加密对象）
-- 注意：FK 信封不在此表，统一放 asset_key_envelopes（同一对象可被多个"访问域"包裹）
CREATE TABLE asset_files (
  asset_id            char(16) NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
  variant             text NOT NULL,                   -- thumb | preview | original | video_poster
  storage_key         text NOT NULL,                   -- 对象 key
  ciphertext_size     bigint NOT NULL,
  ciphertext_sha256   bytea NOT NULL,                  -- 密文校验（服务端可验证）
  alg                 text NOT NULL DEFAULT 'xchacha20p1305-1',  -- 算法套件标识
  PRIMARY KEY (asset_id, variant)
);

-- FK 信封：谁有权解这个变体，就有一条信封
--   scope='user'  → scope_id = 资产所有者 uid，wrapped_fk 用 MK 包裹（个人库）
--   scope='album' → scope_id = album_id，wrapped_fk 用 AK_epoch 包裹（共享相册）
CREATE TABLE asset_key_envelopes (
  asset_id            char(16) NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
  variant             text NOT NULL,
  scope               text NOT NULL,                   -- user | album
  scope_id            char(16) NOT NULL,               -- uid 或 album_id
  epoch               int  NOT NULL DEFAULT 0,         -- 仅 album 域使用；user 域恒为 0
  wrapped_fk          bytea NOT NULL,                  -- FK 的密封信封
  alg                 text NOT NULL,                   -- xchacha20p1305-1 | ecies-x25519-hkdf-1
  created_by          char(16) NOT NULL,               -- 谁做的封装（审计用）
  created_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (asset_id, variant, scope, scope_id, epoch)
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

-- 物理对象（去重后一个对象可被同用户多个资产引用）
CREATE TABLE storage_objects (
  storage_key         text PRIMARY KEY,
  user_id             char(16) NOT NULL,
  ciphertext_size     bigint NOT NULL,
  refcount            int NOT NULL DEFAULT 0,          -- 归零即物理删除
  created_at          timestamptz NOT NULL DEFAULT now()
);

-- 共享相册（详见 §8）
CREATE TABLE albums (
  id                  char(16) PRIMARY KEY,            -- 客户端生成
  owner_user_id       char(16) NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name_ct             bytea NOT NULL,                  -- 相册名明文不上传；用当前 AK 加密
  name_alg            text  NOT NULL DEFAULT 'xchacha20p1305-1',
  key_epoch           int   NOT NULL DEFAULT 1,        -- 当前 epoch；每次 rekey +1
  history_policy      text  NOT NULL DEFAULT 'full',   -- full | from_join
  cover_asset_id      char(16),
  member_count        int   NOT NULL DEFAULT 1,
  asset_count         int   NOT NULL DEFAULT 0,
  state               text  NOT NULL DEFAULT 'active', -- active | frozen | deleted
  frozen_reason       text,                            -- 举报处置等
  seq                 bigint NOT NULL,                 -- 同步游标
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now()
);

-- 成员（含"仅被邀请未接受"状态；没有任何密钥材料）
CREATE TABLE album_members (
  album_id            char(16) NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
  user_id             char(16) NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  role                text NOT NULL,                   -- owner | member
  state               text NOT NULL,                   -- invited | active | removed | left
  joined_epoch        int  NOT NULL,                   -- 从哪个 epoch 起可见（from_join 过滤依据）
  invited_by          char(16),
  joined_at           timestamptz,
  left_at             timestamptz,
  seq                 bigint NOT NULL,
  PRIMARY KEY (album_id, user_id)
);
CREATE INDEX ON album_members (user_id, state);        -- "共享给我的"

-- AK 信封：每个成员、每个 epoch 一条（~80 字节），服务端只中转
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

-- 相册内的资产引用（同一对象可同时属于个人库与多个相册，不复制字节）
CREATE TABLE album_assets (
  album_id            char(16) NOT NULL REFERENCES albums(id) ON DELETE CASCADE,
  asset_id            char(16) NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
  added_by            char(16) NOT NULL,
  key_epoch           int  NOT NULL,                   -- 该引用写入时的 epoch（FK 信封用的就是它）
  state               text NOT NULL DEFAULT 'active',  -- active | removed
  seq                 bigint NOT NULL,
  added_at            timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (album_id, asset_id)
);
CREATE INDEX ON album_assets (album_id, key_epoch);

-- 墓碑（增量同步需要知道"曾经存在过什么"）
CREATE TABLE tombstones (
  user_id             char(16) NOT NULL,
  asset_id            char(16) NOT NULL,
  seq                 bigint NOT NULL,
  deleted_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, asset_id)
);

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
s3://wt-originals/u/{uid[0:2]}/{uid}/{yyyymm}/{assetId}/{variant}.bin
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
| 8 | `POST /uploads:batch` | 批量申请上传目标（含秒传判定） |
| 9 | `POST /uploads/{id}/complete` | 完成分片上传并校验 |
| 10 | `DELETE /uploads/{id}` | 中止 |
| 11 | `POST /assets:batch` | 批量提交资产元数据（幂等） |
| 12 | `GET /assets/{id}` | 单个资产详情 + 变体下载 URL |
| 13 | `POST /assets:batch-urls` | 批量取缩略图/预览 URL（≤50） |
| 14 | `GET /sync/changes?since=&limit=` | 增量同步（含墓碑） |
| 15 | `POST /assets:trash` / `restore` / `purge` | 删除三级操作 |
| 16 | `GET /storage/usage` | 配额与用量 |
| 17 | `POST /account/export` | 申请导出（异步任务） |
| 18 | `POST /account/delete` | 注销（需口令 proof） |
| 19 | `POST /albums` | 创建相册（含 owner 的 AK_1 信封与加密相册名） |
| 20 | `GET /albums` / `GET /albums/{id}` | 相册列表 / 详情（成员、epoch、策略、封面） |
| 21 | `POST /albums/{id}/members:invite` | 邀请成员（state=invited，不含密钥） |
| 22 | `POST /albums/{id}/members:accept` | 被邀请者接受（置 active + 生成待补信封待办） |
| 23 | `POST /albums/{id}/rekey` | **原子轮换**：成员变更 + epoch+1 + 全部 AK 信封 + 相册名重加密（§8.4.3） |
| 24 | `POST /albums/{id}/leave` | 成员主动退出（立即失权，owner 需随后 rekey） |
| 25 | `GET /albums/{id}/keys` | 拉取"我"在该相册的全部 epoch 信封 |
| 26 | `GET /albums/{id}/key-requests` | 待补信封的待办（供任一在线成员代劳） |
| 27 | `POST /albums/{id}/assets` | 批量把资产加入相册（携带 key_epoch 与 album 域 FK 信封） |
| 28 | `DELETE /albums/{id}/assets/{assetId}` | 从相册移除引用（不影响个人库与对象本身） |
| 29 | `GET /albums/{id}/assets` | 相册内资产列表（服务端按 `joined_epoch` 过滤） |
| 30 | `POST /reports` | 举报相册/资产（触发冻结或整体删除，不提供内容取证） |

### 7.4 关键接口示例

**① 批量申请上传（含秒传）**

```http
POST /v1/uploads:batch
{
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
  "assets": [
    {
      "assetId": "9H4M2KXQ7T3ZP8VA",
      "mediaType": "photo",
      "takenAt": "2026-11-02T08:31:12Z",
      "width": 4032,
      "height": 3024,
      "dedupeTag": "6f3a…（32B hex）",
      "files": [
        { "variant": "thumb",    "storageKey": "…/thumb.bin",    "ciphertextSize": 14321,  "ciphertextSha256": "…", "keyEnvelope": "…", "alg": "xchacha20p1305-1" },
        { "variant": "preview",  "storageKey": "…/preview.bin",  "ciphertextSize": 214883, "ciphertextSha256": "…", "keyEnvelope": "…", "alg": "xchacha20p1305-1" },
        { "variant": "original", "storageKey": "…/original.bin", "ciphertextSize": 4194304,"ciphertextSha256": "…", "keyEnvelope": "…", "alg": "xchacha20p1305-1" }
      ]
    }
  ]
}
```

```json
{ "ok": true, "data": { "accepted": 1, "seq": 1048577, "usageBytes": 4203508 } }
```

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

### 7.6 版本与兼容策略（明确不做兼容层）

- 产品未上线，**不存在历史客户端**，因此第一条规则就是：**不写任何兼容分支**。
- 接口只在 `/v1` 上向前演进：新增字段（客户端忽略未知字段）、新增可选参数、放宽校验；**破坏性改动（改语义、删字段、改必填）一律开 `/v2`** 并给 90 天双版本并行期。
- 服务端通过 `GET /app/config`（未鉴权）下发 `minSupportedBuild`；低于门槛的客户端进入强制升级页，**不做功能降级分支**。
- 加密算法升级通过 `alg` 字段演进，不做"双算法解码猜测"：读时按 `alg` 精确分派，未知 `alg` 直接提示升级客户端。

---

## 8. 共享相册（Shared Albums）

> **定位**：本章是 Phase 2 的第一个迭代（不进 MVP，理由与代价见 §8.10）。技术上它是"多主体访问 + E2EE"的标准解法，但会改变三处对外承诺，必须先改口径再写代码。

### 8.1 与端到端加密是否冲突：结论与拆解

**结论：与"加密"不冲突，与三件"能力"冲突。** 组密钥是 E2EE 的成熟范式（Signal 群组、MLS、WhatsApp 群聊都靠它），真正被打破的不是密码学，而是"服务端能强行撤权/能审内容/能代人操作"这三件传统能力。

| 冲突点 | 传统服务端 ACL | E2EE 下能做到 | 必须改写的话术 |
| --- | --- | --- | --- |
| 撤权 | 移出成员 → 立即无访问权 | 只能"断未来"：新内容不可读；**已下载的明文无法收回** | "移出后他看不到之后新增的内容；已经看过或保存的照片，任何技术都收不回来" |
| 内容审核 | 可扫描、可定点下架 | 平台无解密能力，只能冻结或整体删除 | "共享相册里的内容我们不扫描；举报后我们只能冻结相册或整册删除" |
| 代为操作 | 管理员可重置成员密钥 | 不存在"重置"，密钥只在成员设备上 | "没有客服能替你打开相册" |

因此"是否采用 E2EE"的答案不变（采用，见 §6.2），但**"只有你能看"必须升级为"只有你和你指定的人能看"**，且"移出 ≠ 收回"要写进产品文案与用户协议。

**被排除的方案**：

| 方案 | 排除理由 |
| --- | --- |
| 共享相册改为服务端可解（平台托管 AK） | 一旦相册可解，平台就拥有了对照片的解密能力，整体承诺崩塌；且用户无法区分"个人库"与"共享库"的安全级别 → 全盘降级为"承诺不看" |
| 每条资产给每个成员单独包裹 FK（无组密钥） | 信封数 O(资产 × 成员)：18 人 × 5000 张 = 9 万条，成员增减要全量重发 |
| 不加密共享内容，靠服务端 ACL | 等于放弃 E2EE |
| 公开链接 + URL 片段带密钥 | 那是"分享链接"，没有成员概念、无撤权、无加入前/后策略；仍留在 Phase 3（§10.3） |

### 8.2 密钥层级：新增两级

```
MK（用户根密钥，§6.3.2）
 ├── UK（用户身份密钥对，X25519；私钥被 MK 包裹后存服务端）   ← 用来"接收"相册密钥
 └── 个人库 FK 派生（不变）

AK_e（相册密钥，32B 随机，按 epoch 版本化 e = 1,2,3…）
 ├── 包裹给每个成员的 UK 公钥（ECIES：X25519 + HKDF + AEAD） → album_key_envelopes
 ├── 包裹相册内各资产的 FK                                  → asset_key_envelopes(scope='album')
 └── 加密相册名（name_ct，服务端看不到名字）
```

三条关键性质，后面所有设计都由它们推出：

1. **为什么要 UK**：邀请者必须能给"不在线、不在场"的成员加密一把密钥，而 MK 是对称的、不能交给别人。所以需要一个**可公开的接收公钥**。UK 私钥被 MK 包裹存放在服务端，任何能解 MK 的设备（新手机、恢复码恢复后的设备）都能取到 → **新设备拿相册密钥不需要旧设备在线**（与 §6.3.3 的"口令即可自举"保持一致）。
2. **AK 为什么版本化**：访问集合一变就换一把新 AK（epoch+1），旧 AK 只留在历史信封里。轮换成本是"每人一条 ~80 字节的信封"，与相册里有多少张照片无关。
3. **内容与 AK 解耦**：内容用 FK 加密，只有 FK 被 AK 包裹。因此**轮换、重试、epoch 冲突都只需重新封装信封，不需要重传一个字节**。这是本方案最重要的工程性质，直接决定了"弱网/大相册"下的可用性。

### 8.3 角色与成员生命周期

**只有两个角色**（不引入 viewer/editor 细分，理由见下）：

| 角色 | 权限 |
| --- | --- |
| `owner` | 查看、上传、邀请、移除、rekey（含收缩类）、解散、修改历史策略 |
| `member` | 查看、上传、主动退出、为新成员补信封（`member_added` 类 rekey） |

```
invited ──accept──> active ──remove(owner)──> removed
                       └────leave(self)────> left
```

- **邀请必须对方接受**（双向同意）。不做"静默添加"：未经同意把他人影像推送到对方设备，是隐私事故而不只是体验问题。
- **不做只读成员**：共享相册的价值在"共同沉淀"，纯只读需求由 Phase 3 的分享链接满足；提前加角色维度会让权限矩阵变成 3×N 的维护负担。
- **双层撤权，且尽量合并为一步**：
  - **owner 移除成员**：在**同一个 rekey 请求**里完成"移出 + 换锁"（§8.4.3），ACL 与密码学同时生效，不存在"人已移出但还没换锁"的窗口。
  - **成员主动退出**：服务端立即撤销其 ACL（他自己退出，不涉及他人安全），但"断未来"需要 owner 随后 rekey；owner 超过 24 小时未处理则后台告警。
  - 残留风险仅剩"已经签发的预签名 URL"（≤10 分钟）。
- **rekey 的权限分工**：`member_added` 这类"只补信封"的 rekey 允许**任一 active 成员**提交（否则邀请者一离线，新成员就永远进不来）；`member_removed` / `owner_request` 仅 owner 可提交。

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

#### 8.4.3 轮换（rekey）：一个原子请求

**唯一入口是 `POST /albums/{id}/rekey`**，一次事务完成"成员变更 + epoch+1 + 全部 AK 信封 + 相册名重加密"：

```json
POST /v1/albums/9H4M2KXQ7T3ZP8VA/rekey
{
  "expectedEpoch": 3,
  "reason": "member_removed",
  "remove": ["3PQ8VX1XK4M2T9HA"],
  "nameCt": "base64…",
  "envelopes": [
    { "userId": "K7Q2M9XZ4T8V1PNB", "epoch": 4, "wrappedAk": "base64…", "alg": "ecies-x25519-hkdf-1" }
  ]
}
```

服务端：`UPDATE albums SET key_epoch=4 WHERE id=$1 AND key_epoch=3`，不匹配即 `ALBUM_EPOCH_CONFLICT`；同一事务内写成员变更、信封、`name_ct`、`seq`。

| 设计点 | 理由 |
| --- | --- |
| 必须一次请求原子提交 | 若"先改 epoch、再补信封"，中间必然出现"新内容已产生、其他成员还没有新 AK"的不可读窗口。原子提交把该中间态压到零 |
| 移除成员必须走 rekey，**不提供 DELETE member 接口** | 把"踢人"和"换锁"绑成不可分割的动作，杜绝"人已移出、锁没换、新内容还在用旧 AK"的长期漏洞 |
| `member_added` 允许任一成员提交，`member_removed` 仅 owner | 前者只是"扩大访问集合"，谁做都安全且能解决邀请者离线；后者是收缩权限，必须由所有者决策 |
| 乐观并发（expectedEpoch） | 成员 ≤20，冲突重做成本可忽略；比分布式锁简单可靠 |
| 相册名随 epoch 重加密 | 新成员必须能解密名字；旧名字泄露给被移出者的风险与内容同级，没必要单独设计一把元数据密钥 |

#### 8.4.4 轮换不回收历史（取舍）

| 方案 | 效果 | 成本 | 结论 |
| --- | --- | --- | --- |
| **A. 只换未来（选定）** | 被移出者读不到 epoch+1 之后的内容；已下载内容无法收回 | O(成员数) 条信封，几 KB | ✅ |
| B. 全量重加密历史 | 表面"收回"，但对方早已下载的副本依然存在 → 安全收益 ≈ 0 | 2 万张 × 下载 + 重加密 + 重传 ≈ 40 GB 上行，破坏配额与电量预算 | ❌ 成本极高、收益虚假 |
| C. 仅对"高敏感相册"手动触发全量重加密 | 与 B 同样问题 | 与 B 相同 | ❌ |

对外表述固定为：**"移出成员后，他看不到相册之后新增的内容。已经看过的照片，技术上无法收回——请在邀请前确认对方可信。"**

### 8.5 新成员能否看到加入前的素材

**每相册一个策略，创建时选定；仅 owner 可改（改 = 一次 rekey）**：

| 策略 | 行为 | 实现 | 适用 |
| --- | --- | --- | --- |
| `full`（默认） | 能看加入前的全部素材 | 把该相册**所有历史 epoch 的 AK**（AK_1…AK_e）逐条封装给新成员，通常 1–3 条信封 | 家庭/伴侣/密友相册：共同沉淀是核心价值 |
| `from_join` | 只看加入之后的素材 | 加入即推进 epoch（e+1），只给 AK_{e+1}；服务端按 `key_epoch >= 成员.joined_epoch` 过滤列表 | 活动相册、临时协作、外部合作者 |

- **为什么默认 `full`**：共享相册的预期就是"进来能看到老照片"，默认阻断历史会造成"我加进来怎么什么都没有"的严重误解与投诉。需要严格时由创建者显式选 `from_join`，并在邀请页写明"新成员看不到加入前的照片"。
- **`from_join` 为什么由服务端过滤而非客户端隐藏**：服务端只比较 `key_epoch` 与 `joined_epoch` 两个整数，不接触任何密钥；这样新成员列表里**不会出现"N 张不可见"的占位**（占位本身泄露数量与时间）。代价是服务端知道"哪些条目对该成员不可见"——这属于已接受的元数据边界（§6.1 T2 残留风险）。
- **移除后重新加入**：按新加入处理（`joined_epoch` 刷新）；`full` 策略下会重新拿到全部历史 epoch 的 AK（历史对他本来就已可见，不构成新增泄露）。

### 8.6 多设备、离线与并发

| 场景 | 行为 |
| --- | --- |
| 同一用户多设备 | 每台设备用 MK 解 `UK` 私钥 → 解 AK。**信封按"用户 × epoch"存，不按设备存**，设备增减不产生信封风暴；新设备登录后 `GET /albums/{id}/keys` 一次拉齐全部 epoch |
| 离线浏览 | 已解封的 AK + 本地缓存密文可离线解密浏览（与个人库一致） |
| 离线写操作 | 不能上传（提交需网络）、不能 rekey（需提交），UI 明确提示"等待联网" |
| 离线期间他人 rekey | 上线后同步拿到新 epoch 信封；期间若尝试上传，服务端返回 `ALBUM_EPOCH_STALE` → 客户端拉信封 → **只重封 FK** → 重提（约百字节，不重传内容） |
| 并发 rekey | 乐观并发，`ALBUM_EPOCH_CONFLICT` 后拉最新状态重做 |
| 我的信封还没就绪 | `ALBUM_KEY_PENDING`；UI 显示"正在获取相册访问权"，不显示空相册（避免误以为相册是空的） |
| 成员上限 / 相册资产上限 | 20 人 / 5000 张；超限返回 `ALBUM_MEMBER_LIMIT` / `ALBUM_ASSET_LIMIT` |

#### 8.6.1 设备丢失：这是"用户根密钥"问题，不是"相册密钥"问题

最容易做错的判断：**成员丢手机时，轮换相册密钥没有用**。该成员的设备持有 MK → 能解 `UK` 私钥 → 能解**新**信封，轮换多少次都能读。正确处置顺序：

| 步骤 | 动作 | 效果 |
| --- | --- | --- |
| 1 | 吊销该设备（§6.3.4） | 立即失去 API 访问：拉不到信封、拿不到新对象、签不出 URL |
| 2 | 改口令 + 轮换 MK（`UK` 保留） | 阻止旧凭证登录；**相册访问不中断**（信封不依赖 MK） |
| 3 | 怀疑身份密钥已泄露时**轮换 UK**（用户自助） | 生成 UK2，用 UK2 重封自己名下各相册的 AK 信封并删除旧信封；只影响"自己那一列"，其他成员零动作 |
| 4 | 建议相册 owner 触发一次 rekey（epoch+1） | 新内容用新 AK；旧设备即使缓存了 AK_e 也读不到新内容 |

**边界（必须明说）**：旧设备上已缓存的明文、以及它已解封的 AK_e，技术上无法远程销毁。第 3、4 步保证的只是"它读不到**未来**的内容"。

### 8.7 共享带来的内容审核风险边界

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

**必须由法务在上线前闭环的三件事**

1. 共享功能是否使平台承担内容治理义务，以及在"技术上不可见"前提下的可行义务清单（冻结 + 删除是否足够）。
2. 用户协议与举报页话术：平台不扫描共享内容；处置手段限于冻结与整册删除；避免"平台不审核"被解读为"平台纵容"。
3. 肖像权/亲密影像未经同意传播的处置流程：平台只能按编号删除与整册删除，**无法主动发现**，需明确告知举报人这一限制。

**明确不做**：内容审核、举报后的内容取证、基于内容的成员封禁、公共相册广场、跨相册全局搜索。

### 8.8 数据流：成员浏览一张共享照片

```
成员打开相册
 ├─ 自己上传的 → 本地已有副本，直接用本地 FK 解密
 └─ 他人上传的
      ├─ GET /albums/{id}/assets → 服务端校验 active 成员 + 按 joined_epoch 过滤 → 返回元数据（含 key_epoch）
      ├─ 用 AK_{key_epoch} 解 asset_key_envelopes(scope='album') 里的 FK
      ├─ POST /assets:batch-urls（服务端**每次都复核 ACL**）→ 短时预签名 GET
      └─ 下载密文 → FK 解密 → 渲染（thumb 先到，preview/original 按需）
```

注意这里的**双闸门**：ACL 层（服务端验成员身份）与密码学层（AK 解 FK）独立生效。ACL 立刻可撤，密码学层只能"断未来"——两层叠加才是完整的撤权语义。

### 8.9 配额与生命周期归属

| 项 | 规则 | 理由 |
| --- | --- | --- |
| 配额归属 | 资产计入**上传者**的配额，相册不设容量池 | 避免"一个人炸掉全家配额"的纠纷；相册不是存储单元，只是访问域 |
| 引用不复制 | 个人库资产加入相册不产生第二个对象，只多一条 FK 信封 | 不重复计费，也不重复占空间 |
| 从相册移除引用 | 只改 `album_assets.state='removed'`，个人库与对象不受影响（对象按 `refcount` 存活） | 相册删除不应连带删掉别人的个人库照片 |
| 上传者注销 | 其资产随注销硬删，相册内引用同步转墓碑 | 不做"平台代管他人内容"；成员会看到该条目消失而非报错 |
| 解散相册 | 删相册、成员、信封、`album_assets`；**不删资产**（归上传者的个人库） | 相册是视图，不是容器 |

### 8.10 为什么先进 Phase 2，而不是 MVP

| 理由 | 说明 |
| --- | --- |
| 密钥面翻倍 | 从"1 把 MK"变成"MK + UK + AK × epoch"，加密层测试矩阵显著变大（§12.3 红线 R5 要求加密层必须有向量测试与属性测试） |
| 新增一条不可撤销的承诺 | "移出 ≠ 收回"必须改协议、改文案、改客服口径，属于法务与产品联动，不能塞在 MVP 里赶 |
| 审核边界要法务出结论 | 见 §8.7，这个闭环不可压缩 |
| MVP 的 4 个目标（§9.1）已足够验证核心价值 | 先证明"备份 + 空间释放 + 平台不可见"成立，再证明"多人共看" |

**若强行拉进 MVP，需要放弃的**（供决策参考，不推荐）：视频（只剩照片）、回收站 30 天（改 7 天）、端侧派生图重建能力、以及首次备份的"三档变体"（只保留 thumb + original）。

---

## 9. MVP 范围与明确不做的事

### 9.1 MVP 目标（4 个可验证的用户结果）

1. 用户能把手机里 1 万张照片/200 段视频完整备份上去，**任意一张都能原样下载回来并逐字节校验一致**。
2. 备份完成后，用户能在 App 里流畅浏览、按时间回看，并清楚知道"哪些已备份"。
3. 平台任何角色（含运维、DBA、云厂商）**都无法读取任何一张照片的内容**——这条要有可演示的证据（DB 里是密文、对象存储里是密文、无解密接口）。
4. 用户删除的照片在 30 天后**真的消失**（对象 + 封装 + 元数据），并可从备份中验证不复活。

### 9.2 MVP 功能清单

| 模块 | 包含 |
| --- | --- |
| 账号 | 邮箱注册/登录、口令解锁、恢复码生成与使用、设备列表与吊销、注销（7 天冷静期） |
| 相册接入 | iOS PhotoKit 授权（含"部分照片"模式）、Android MediaStore；按需授权说明页 |
| 上传 | 后台上传、断点续传、自适应分片、仅 Wi-Fi/仅充电开关、进度与队列可见、失败重试 |
| 加密 | MK 自举、三档变体客户端加密、秒传去重、密文校验 |
| 浏览 | 时间轴（月/日分组）、缩略图网格、点开大图（preview→original 渐进）、视频播放（原视频流式解密） |
| 管理 | 回收站（30 天）、恢复、彻底删除、配额与用量、"已安全备份"标记与批量清理引导 |
| 对账 | 前后台切换、启动时增量同步，修复漏传/漏删 |
| 运维 | 审计日志、配额告警、`minSupportedBuild` 强升、冻结账号 |

### 9.3 明确不做（并写明为什么）

| 不做 | 理由 |
| --- | --- |
| Web 主库 / 网页管理后台（面向用户） | 与 E2EE 根本冲突（§2.1） |
| 桌面客户端 | 不是核心场景，等移动端跑通（Phase 3） |
| 共享相册（成员制） | 密钥面翻倍、审核边界需法务闭环、对外承诺要改写；方案已就绪但排入 Phase 2（§8.10） |
| 面向陌生人的分享链接 | 无成员概念、无撤权，需独立的"每条分享一把 key + 可撤销网关"（§10.3） |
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

见 §9.2。**上线门槛**：4 个目标全部通过 + 安全评审 + PIA 报告签署。

### 10.2 Phase 2（体验与规模）

- **共享相册**：按 §8 实施——组密钥 `AK` + epoch 版本化、身份密钥 `UK` 分发、原子 rekey、`full`/`from_join` 两种历史策略、审核边界与举报处置流程。上线前置条件见 §8.7、§8.10。
- 加密索引与端侧检索：端侧计算特征（时间/地点/人脸聚类结果），**索引本身加密**上传，服务端只做密文存储与回传 → 搜索在端上完成。
- 密钥轮换（"紧急换钥"）：生成 MK2，客户端批量用 MK1 解封各 `FK` 再用 MK2 重封装（只搬运约 100 字节/条，成本低），配合去重标签重建；`UK` 轮换单独一步（§8.6.1）。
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
| R6 | 去重导致跨用户关联 | 隐私事故 | 低 | 全链路用户域派生（§5.4）；评审红线 R2 禁止使用明文哈希做任何服务端索引 |
| R7 | 对象存储出口带宽成本失控 | 毛利为负 | 中 | 缩略图优先 + 本地缓存 + 密文走 CDN + 冷热分层；按用户限量（配额） |
| R8 | 删除不彻底（版本控制/备份残留） | 合规与信任风险 | 中 | 关闭版本控制；密钥销毁兜底；删除演练（含从备份恢复后重放删除队列） |
| R9 | E2EE 与内容监管的冲突 | 法律风险 | 中 | 法务前置；按 assetId 定向删除能力；协议明确能力边界 |
| R10 | 供应链依赖（libsodium/Flutter 插件） | 构建失败或漏洞 | 低 | 锁定版本 + 校验和 + 私有镜像；关键依赖做源码审计 |
| R11 | 首次备份 2 万张时的服务端限流误伤 | 新用户流失 | 中 | 限流按"用户 + 变体"分桶，批量接口单独配额；提供"排队中"而非失败 |
| R12 | 司法调取期望与能力不匹配 | 沟通成本 | 低 | 提前准备技术说明文档（可验证的"无密钥"证明） |
| R13 | 共享相册的 epoch 轮换遗漏（"移除但没换锁"） | 撤权变假象 | 中 | 移除与 rekey 绑成同一动作（无独立 DELETE 接口）；24 小时未完成即告警；评审红线 R12 |
| R14 | 成员管理被滥用为"陌生人传播通道" | 合规与舆情 | 中 | 成员上限 20、无公开链接、需双向同意、举报即冻结（§8.7） |
| R15 | 用户误解"移出成员 = 收回已发照片" | 投诉/纠纷 | 高 | 邀请页、移除确认页、帮助中心三处固定文案（§8.4.4）；产品文案评审纳入上线门槛 |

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
4. **共享相册几乎不增加存储成本**：加入相册是"引用 + 一条 FK 信封"（约 100 字节），不复制对象；新增成本只来自"成员各自新拍的素材"，而那部分本来也会进各自的个人库。真正增加的是 `album_key_envelopes`（成员数 × epoch 数，量级为个位数到十几条/人）。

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
| R11 | 任何"陌生人可达"的共享路径（公开链接、搜索发现、推荐），或把 AK 以任何形式交给服务端 | 直接摧毁 §8.7 的结构性约束，且会把产品从私人工具变成内容平台（法律义务完全不同） |
| R12 | 共享相册里用"只改 ACL 不换 AK"实现移出成员 | 撤权变成假象：被移出者仍持有当前 AK，任何一条密文泄露路径都能解密 |
| R13 | 相册名、成员名单、邀请关系明文入库 | 元数据泄露；"离婚材料""体检"这类相册名的敏感度不低于照片本身 |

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
| ADR-13 | 共享相册用组密钥 AK + epoch | 服务端可解 / 每资产每成员单独包裹 | 组密钥 | 信封数 O(成员) 而非 O(资产×成员)，轮换便宜 |
| ADR-14 | 引入用户身份密钥 UK 接收相册密钥 | 设备间批准 / 服务端托管 AK | UK | 新设备可独立自举，无需旧设备在线；替换成本只是自己那一列信封 |
| ADR-15 | AK 只包裹 FK，不参与内容加密 | FK 由 AK 派生 | 解耦 | 轮换/epoch 冲突只重封信封，不重传字节 |
| ADR-16 | 轮换只断未来，不重加密历史 | 全量重加密 | 只断未来 | 全量重加密成本极高而安全收益≈0（对方已下载） |
| ADR-17 | 新成员默认可见全部历史（`full`） | 默认不可见（`from_join`） | 默认 `full` | 与"家庭相册"预期一致；严格场景显式选择 |

## 附录 B：术语

| 术语 | 含义 |
| --- | --- |
| MK | Master Key，用户根密钥，32 字节随机，仅存于客户端内存与密文封装中 |
| KEK | Key Encryption Key，用于包裹 MK 的密钥（由口令或恢复码派生） |
| FK | File Key，单个变体的内容密钥；个人库由 MK 派生（便于秒传），相册内为随机生成 |
| UK | User Key，用户身份密钥对（X25519）；私钥被 MK 包裹存服务端，公钥用于接收相册密钥 |
| AK | Album Key，相册密钥，32 字节随机；包裹相册内各资产的 FK，并加密相册名 |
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

**共享相册（Phase 2 前置，不进 MVP）**

- [ ] 邀请 → 接受 → 任一成员代补信封 → 新成员可读，全链路无需邀请者在线
- [ ] 移出成员后：ACL 立即失效；24 小时内完成 rekey；被移出者读不到 epoch+1 的新内容
- [ ] `from_join` 策略下，新成员列表中不出现任何"加入前条目"或其占位
- [ ] 离线设备在他人 rekey 后上传，触发 `ALBUM_EPOCH_STALE` 并**只重封信封**完成重提（抓包确认无内容重传）
- [ ] 并发 rekey 只有一个成功，另一个收到 `ALBUM_EPOCH_CONFLICT` 且不产生脏信封
- [ ] 服务端侧全链路检查：DB 中无 AK/FK 明文、无相册名明文、无成员名单之外的社交图谱
- [ ] 解散相册不删除任何资产与对象（个人库完好，`refcount` 正确下降）

---

**文档维护**：本文档与代码同仓同 PR 流程。任何偏离本文件的实现，必须在 PR 描述中显式说明并附"是否影响隐私承诺"的判断；影响隐私承诺的偏离需架构 + 安全双签。
