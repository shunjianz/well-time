# 娓娓时光

把手机里的原图原视频搬到一个「连我们都打不开」的地方，随时能拿回来，手机因此腾出空间。

内部代号 `well-time`（仅用于仓库名、模块名、域名与对象桶前缀，不出现在任何界面文案里）。
架构基线见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)（v2.2，唯一事实来源）。

## 目录

```
docs/ARCHITECTURE.md        架构基线（v2.2）
apps/mobile/                Flutter 客户端（恢复码 / 上传队列 / 云图库读侧 / 下载解密 / 宫格与容量页）
apps/share-page/            只读分享落地页（骨架 + CSP 安全头）
server/                     Go 服务端（模块化单体，api / worker / admin 三进程）
  cmd/{api,worker,admin,migrate}
  internal/contract/        接口契约内核：ID 规则、错误码、AAD、容器格式
  internal/auth|keys/       账号自举、设备与密钥信封
  internal/upload/          上传主链 + assets:batch-urls
  internal/library/         云图库读侧：宫格分页 / 用量 / 增量同步
  internal/jobs/            worker：verify_asset / purge_asset
  internal/platform/        config / log / pg / httpkit
  db/migrations/            数据库迁移（内嵌进二进制）
  db/queries/               sqlc 查询（生成物在 db/gen）
  openapi.yaml              接口契约唯一来源
deploy/                     docker compose（PG16 / Redis / MinIO）与 .env 样例
```

## 本地启动

前置：Go 1.23+、Docker（含 compose 插件）、sqlc 1.30（仅在改 SQL 时需要）。

```bash
make env           # 由 deploy/.env.example 生成 deploy/.env，并写入随机密钥
make up            # 起 PostgreSQL 16 / Redis 7 / MinIO（含私有桶初始化）
make migrate-up    # 应用迁移到最新
make run-api       # 启动 api，健康检查 http://localhost:8080/healthz
```

常用：`make ps` / `make logs` / `make down`（保留数据卷）/ `make migrate-version` / `make sqlc`。

## 自检

```bash
make check         # up → migrate-up → test → build
```

- `make test`：单元 + 契约测试。未配置数据库时，依赖数据库的用例自动跳过。
- 数据库契约测试使用 `WTEST_DATABASE_URL`（`make test` 会从 `deploy/.env` 的 `DATABASE_URL` 取值）。
- `make lint`：`gofmt` + `go vet`；CI 另跑 `golangci-lint`。

## 密钥注入

- 配置只从环境变量读取，代码里没有任何默认密钥。
- 所有密钥类变量都支持 `<NAME>_FILE` 指向文件（容器 secret 挂载），优先于直接赋值。
- 密钥值用 `config.Secret` 包裹，日志与 JSON 序列化自动脱敏；`deploy/.env` 已被 `.gitignore` 排除。
- 生产按架构 §11.3 用托管 PG + 托管对象存储 + KMS 签发短期凭证，本仓库的 compose 只服务本地与 CI。

## 当前进度（Phase 0）

- [x] 1 仓库骨架：monorepo、CI（lint/test/build/sqlc/分享页/移动端）、compose 依赖、迁移工具、配置与密钥注入
- [x] 2 契约先行：§7.2 DDL、sqlc 生成、§7.5 错误码常量、AAD 与密文容器常量、契约测试骨架
- [x] 3 账号与密钥自举：短信/微信登录、`register:complete`、`keys/me`、设备注册与吊销；客户端恢复码（24 词 / 52 字符）
- [x] 4 上传主链：`uploads:batch` → 直传 → `complete`（大小+SHA-256 校验）→ `assets:batch`（三方校验/秒传/配额）→ worker `verify_asset`；`purge_asset` 按 §8.10 顺序删
- [x] 5 云图库读取：`GET /library/assets`（键集分页 + 按天分组 + 来源/设备筛选）、`POST /assets:batch-urls`（≤50）、`GET /sync/changes`（commit_xid 水位 + 墓碑）、`GET /library/usage`；客户端宫格/筛选/上拉分页/已备份角标/增量对账/下载解密校验
- [x] 6 用户入口 + 主链验收：`/library/assets:trash|restore|purge` 与 `GET /library/trash`（素材 60 天）、
      客户端多选删除/二次确认/回收站页、解锁会话（恢复码 → MK → LK）、缩略图解密缓存、原图下载校验；
      验收：3000 张首备与翻页不重不漏、断点续传、秒传、换机恢复码全量拉回、Live Photo/RAW 一字节不差

## 已接入的接口（Phase 1-1）

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| POST | `/v1/auth/sms:send` | 发验证码（单号 60s/10 条每日，单 IP 20/小时、100/日） |
| POST | `/v1/auth/sms:verify` | 校验验证码；未注册返回 `registerToken` |
| POST | `/v1/auth/wechat:exchange` | 微信授权码登录（未配置凭据时返回 412） |
| POST | `/v1/auth/refresh` | 轮换刷新令牌（旧的立即失效） |
| POST | `/v1/auth/register:complete` | 首次初始化：建账号 + 云图库 + 设备（需注册票据） |
| GET | `/v1/keys/me` | 读取 MK/UK 信封 + 库钥匙信封（`library.lkWrapped`）与设备列表（全密文） |
| POST | `/v1/devices/{id}/revoke` | 吊销设备（该设备令牌立即失效） |
| POST | `/v1/uploads:batch` | 申请上传目标（≤50；含秒传判定与断点续传） |
| POST | `/v1/uploads/{id}/complete` | 合并分片并按声明大小/SHA-256 校验整容器 |
| DELETE | `/v1/uploads/{id}` | 中止上传（幂等） |
| POST | `/v1/assets:batch` | 素材入账到自己的云图库（≤100，幂等，拒收 storageKey） |
| GET | `/v1/assets/{id}` | 素材详情 + 短时下载地址（原始资源与派生变体） |
| GET | `/v1/library/assets` | 宫格分页：`groupBy=day`、`source`、`deviceId`、`cursor`、`limit`（默认 60，上限 200） |
| POST | `/v1/assets:batch-urls` | 批量取签名地址（≤50；越权整批 403；缩略图缺席退 preview） |
| GET | `/v1/sync/changes` | 增量同步：只读 `changes` 单表，只返回已提交水位；**不传 since 只回水位** |
| GET | `/v1/library/usage` | 用量与配额：已用/总量、回收站占用、按来源/设备/媒体类型分布 |
| POST | `/v1/library/assets:trash` | 移入回收站（≤100，幂等；下发 `op='delete'`+`state='trashed'`） |
| POST | `/v1/library/assets:restore` | 从回收站恢复（回到原来那一天；下发 `op='upsert'`） |
| POST | `/v1/library/assets:purge` | 清空回收站（只接受已在回收站的素材，入队 `purge_asset`） |
| GET | `/v1/library/trash` | 回收站列表（键集分页；每条带 `purgeAfter` 与 `daysLeft`） |
| POST | `/v1/albums` | 建册（客户端生成 albumId；同一事务写 owner 成员 + AK 信封） |
| GET | `/v1/albums?scope=created\|joined` | 相册列表（回收站里的不出现） |
| GET | `/v1/albums/{id}` | 相册详情（含本人 AK 信封） |
| PATCH | `/v1/albums/{id}` | 改名（重加密相册名，AK 与 epoch 不变） |
| GET | `/v1/albums/{id}/items` | 相册内时间线（宫格同源，`groupBy=day`） |
| POST | `/v1/albums/{id}/items:batch` | 加入相册（≤100，每条带 `wrappedFk`） |
| POST | `/v1/albums/{id}/items:remove` | 移出相册（只删引用） |
| POST | `/v1/albums/{id}/trash` | 删册进回收站（30 天；作废分享链接） |
| POST | `/v1/albums/{id}/restore` | 恢复相册（链接不恢复） |
| POST | `/v1/albums/{id}/purge` | 彻底删册（入队 `purge_album`） |

本地联调（`WT_ENV=dev` 且 `WT_DEV_SMS_FIXED_CODE` 已配置时使用固定验证码）：

```bash
curl -X POST localhost:8080/v1/auth/sms:send -H 'Content-Type: application/json' \
  -d '{"phone":"13800138000"}'
curl -X POST localhost:8080/v1/auth/sms:verify -H 'Content-Type: application/json' \
  -d '{"phone":"13800138000","code":"135790","device":{"id":"9H4M2KXQ7T3ZP8VA","name":"iPhone 15","platform":"ios"}}'
```

上传主链本地联调（`WT_ENV=dev`、`S3_ENDPOINT` 留空即用本地对象存储）：

```bash
# 1. 申请 → 2. 直传 → 3. 完成 → 4. 入账 → 5. 读回 → 6. worker 复核
curl -X POST localhost:8080/v1/uploads:batch -H "Authorization: Bearer $ACCESS" \
  -H 'Content-Type: application/json' -d '{"items":[{"assetId":"H4M2KXQ7T3ZP8VA9","variant":"original",
  "ciphertextSize":400000,"ciphertextSha256":"<hex>","chunkSize":65536,"dedupeTag":"<32B hex>"}]}'
curl -X PUT --data-binary @original.bin "<parts[0].url>"
curl -X POST localhost:8080/v1/uploads/<uploadId>/complete -H "Authorization: Bearer $ACCESS" -d '{"parts":[]}'
curl -X POST localhost:8080/v1/assets:batch -H "Authorization: Bearer $ACCESS" -d '{"assets":[...]}'
go run ./server/cmd/worker -once     # 复核通过后 verifyState 变 verified
```

云图库读侧本地联调：

```bash
# 宫格（按天分组 + 上拉分页）→ 筛选 → 用量 → 增量同步 → 批量下载地址
curl "localhost:8080/v1/library/assets?groupBy=day&limit=60" -H "Authorization: Bearer $ACCESS"
curl "localhost:8080/v1/library/assets?source=screenshot&deviceId=<deviceId>" -H "Authorization: Bearer $ACCESS"
curl "localhost:8080/v1/library/assets?cursor=<nextCursor>" -H "Authorization: Bearer $ACCESS"
curl "localhost:8080/v1/library/usage" -H "Authorization: Bearer $ACCESS"
curl "localhost:8080/v1/sync/changes"          -H "Authorization: Bearer $ACCESS"   # 只取水位
curl "localhost:8080/v1/sync/changes?since=0"  -H "Authorization: Bearer $ACCESS"   # 从头重放
curl -X POST localhost:8080/v1/assets:batch-urls -H "Authorization: Bearer $ACCESS" \
  -d '{"items":[{"assetId":"H4M2KXQ7T3ZP8VA9","resourceRole":"photo","variant":"original"}]}'
```

回收站与解锁本地联调：

```bash
# 删除 → 回收站 → 恢复 → 清空（worker 之后对象与行一起消失）
curl -X POST localhost:8080/v1/library/assets:trash   -H "Authorization: Bearer $ACCESS" -d '{"assetIds":["<assetId>"]}'
curl        "localhost:8080/v1/library/trash?limit=20" -H "Authorization: Bearer $ACCESS"
curl -X POST localhost:8080/v1/library/assets:restore -H "Authorization: Bearer $ACCESS" -d '{"assetIds":["<assetId>"]}'
curl -X POST localhost:8080/v1/library/assets:purge   -H "Authorization: Bearer $ACCESS" -d '{"assetIds":["<assetId>"]}'
go run ./server/cmd/worker -once          # 到期素材由定时扫描入队，这里手动跑一轮
# 换机：一次拿到两层信封（客户端用恢复码在本地解）
curl localhost:8080/v1/keys/me -H "Authorization: Bearer $ACCESS"
```

一键冒烟（本地 PG + 本地对象存储）：

```bash
bash /tmp/wt-trash-smoke.sh    # 删除/回收站/恢复/清空/worker/墓碑/入参校验
bash /tmp/wt-albums-smoke.sh   # 建册/加入/删册(照片与用量不变)/恢复/清空
# 客户端纯 Dart 部分（无需 Flutter，靠系统 libsodium）：
cd apps/mobile && dart analyze lib/core test && dart test
```

约束与当前边界：
- 生产环境未接入短信供应商时 api 会拒绝启动（不接受"假装发短信"）；微信凭据可选。
- 生产环境必须配置 `S3_ENDPOINT`（本地目录实现只在 dev/test 可用，并会额外挂一条 HMAC 签名的临时直传路由）。
- `storage_key` 由服务端按 `(uid, assetId, role, variant)` 算出，客户端提交即 `STORAGE_KEY_FORBIDDEN(403)`；
  与架构 §5.5 示例的差异：示例带 `yyyymm` 前缀，那样同一素材跨月重传会换 key，破坏"key 可重算"，改用 `assetId` 前两位做二级打散。
- 入账只做"结构 + 上传会话"校验，`verify_state` 先置 `pending`，由 worker 复核对象大小与哈希后才 `verified`（本地清理的唯一准入条件）。
- 令牌为 EdDSA(Ed25519) 签名的 JWT，access 15 min、register 30 min；刷新令牌只存 SHA-256 哈希。
- 客户端：恢复码（BIP39 中文 24 词 / 52 字符 Crockford Base32）+ HKDF/去重标签/容器拼装/上传队列在
  `apps/mobile/lib/core/{crypto,upload}`；云图库读侧（分页/分组/筛选/对账）在 `core/library`，下载解密校验在
  `core/download`，界面在 `ui/{gallery,usage}`；libsodium 与 Flutter 相关代码由 CI 编译验证。
- 云图库列表返回 `dedupeTag`：客户端用 `FK = HKDF(LK,"fk"‖dedupeTag)` 重算内容密钥，
  换机/重装/本地清理后无需信封即可解密（P0-1、ADR-44）；它属本库内鉴权字段，不是公开标识。
- 删除是"移入回收站"：素材立刻从宫格消失但**不释放配额**，60 天后由 worker 彻底删除（相册回收站 30 天，
  随相册模块接入）。"删除后同步消失"由 `purge_asset` 写下的 `op='delete'` 墓碑驱动。
- 回收站页行内动作是"恢复 / 彻底删除"，"清空"按 50 张一批提交，避免 worker 单轮做得太慢。
- 解锁会话只在内存里持有 `MK`/`LK`，5 分钟无操作自动锁定；锁定期间宫格画占位块并引导到解锁页。
- 宫格缩略图来自解密后的内存 LRU（240 张），切后台/锁定即清空；Live Photo 动态部分与 RAW 在查看器里
  证明"字节完整"，播放器随视频模块接入。
- 相册是**容器不是所有权**：`album_items` 只存引用 + 用 `AK_epoch` 包裹的 `FK`；删册只删引用，照片与
  `used_bytes` 都不动；相册回收站 30 天（素材 60 天），恢复时引用回来但已作废的分享链接不恢复。
- 成员邀请、`AK` 轮换、故事与分享不在本轮范围：`album_members` / `album_key_envelopes` 已按
  「成员 × epoch」形状写入，下一轮直接接邀请与信封广播。
- 主动作（从手机添加照片、清理向导）不在本轮范围。

规约：提交信息用 Conventional Commits；接口变更先改 `server/openapi.yaml` 再改实现；实现与架构冲突时改代码或提 PR 改架构，不允许「代码自成一套」。
