# 娓娓时光

把手机里的原图原视频搬到一个「连我们都打不开」的地方，随时能拿回来，手机因此腾出空间。

内部代号 `well-time`（仅用于仓库名、模块名、域名与对象桶前缀，不出现在任何界面文案里）。
架构基线见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)（v2.1，唯一事实来源）。

## 目录

```
docs/ARCHITECTURE.md        架构基线（v2.1）
apps/mobile/                Flutter 客户端（Phase 0 仅骨架：品牌常量 + 启动页）
apps/share-page/            只读分享落地页（骨架 + CSP 安全头）
server/                     Go 服务端（模块化单体，api / worker / admin 三进程）
  cmd/{api,worker,admin,migrate}
  internal/contract/        接口契约内核：ID 规则、错误码、AAD、容器格式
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
- [ ] 5 云图库读取（宫格/按天/来源筛选、`assets:batch-urls`、`sync/changes`）、6 主链端到端验收

## 已接入的接口（Phase 0-4）

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| POST | `/v1/auth/sms:send` | 发验证码（单号 60s/10 条每日，单 IP 20/小时、100/日） |
| POST | `/v1/auth/sms:verify` | 校验验证码；未注册返回 `registerToken` |
| POST | `/v1/auth/wechat:exchange` | 微信授权码登录（未配置凭据时返回 412） |
| POST | `/v1/auth/refresh` | 轮换刷新令牌（旧的立即失效） |
| POST | `/v1/auth/register:complete` | 首次初始化：建账号 + 云图库 + 设备（需注册票据） |
| GET | `/v1/keys/me` | 读取 MK/UK/LK 信封与设备列表（全密文） |
| POST | `/v1/devices/{id}/revoke` | 吊销设备（该设备令牌立即失效） |
| POST | `/v1/uploads:batch` | 申请上传目标（≤50；含秒传判定与断点续传） |
| POST | `/v1/uploads/{id}/complete` | 合并分片并按声明大小/SHA-256 校验整容器 |
| DELETE | `/v1/uploads/{id}` | 中止上传（幂等） |
| POST | `/v1/assets:batch` | 素材入账到自己的云图库（≤100，幂等，拒收 storageKey） |
| GET | `/v1/assets/{id}` | 素材详情 + 短时下载地址（原始资源与派生变体） |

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

约束与当前边界：
- 生产环境未接入短信供应商时 api 会拒绝启动（不接受"假装发短信"）；微信凭据可选。
- 生产环境必须配置 `S3_ENDPOINT`（本地目录实现只在 dev/test 可用，并会额外挂一条 HMAC 签名的临时直传路由）。
- `storage_key` 由服务端按 `(uid, assetId, role, variant)` 算出，客户端提交即 `STORAGE_KEY_FORBIDDEN(403)`；
  与架构 §5.5 示例的差异：示例带 `yyyymm` 前缀，那样同一素材跨月重传会换 key，破坏"key 可重算"，改用 `assetId` 前两位做二级打散。
- 入账只做"结构 + 上传会话"校验，`verify_state` 先置 `pending`，由 worker 复核对象大小与哈希后才 `verified`（本地清理的唯一准入条件）。
- 令牌为 EdDSA(Ed25519) 签名的 JWT，access 15 min、register 30 min；刷新令牌只存 SHA-256 哈希。
- 客户端：恢复码（BIP39 中文 24 词 / 52 字符 Crockford Base32）+ HKDF/去重标签/容器拼装/上传队列在
  `apps/mobile/lib/core/{crypto,upload}`；libsodium 相关代码由 CI 编译验证（本机无 Flutter SDK）。

规约：提交信息用 Conventional Commits；接口变更先改 `server/openapi.yaml` 再改实现；实现与架构冲突时改代码或提 PR 改架构，不允许「代码自成一套」。
