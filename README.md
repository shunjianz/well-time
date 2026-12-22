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
- [ ] 3 账号与密钥自举（短信/微信登录、`register:complete`、`keys/me`、设备注册与吊销）
- [ ] 4 上传主链、5 云图库读取、6 主链端到端验收

规约：提交信息用 Conventional Commits；接口变更先改 `server/openapi.yaml` 再改实现；实现与架构冲突时改代码或提 PR 改架构，不允许「代码自成一套」。
