# 娓娓时光 · 本地开发入口
#
# 常用：
#   make env         生成 deploy/.env（随机密钥，gitignore）
#   make up          起 PostgreSQL 16 / Redis 7 / MinIO
#   make migrate-up  应用数据库迁移
#   make test        单元 + 契约测试（数据库测试需要 make up 后执行）
#   make check       up → migrate-up → test → build 的完整自检
SHELL := /bin/bash
ENV_FILE := deploy/.env
COMPOSE := docker compose --env-file $(ENV_FILE) -f deploy/compose.yaml
SERVER := server
GO ?= go
SQLC ?= sqlc

.PHONY: help env up down logs ps migrate-up migrate-down migrate-version sqlc test test-contract test-db lint fmt vet build run-api run-worker run-admin check clean

help:
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

env: ## 从 deploy/.env.example 生成 deploy/.env，并填入随机密钥
	@if [ -f $(ENV_FILE) ]; then echo "$(ENV_FILE) 已存在，跳过（如需重建请先删除）"; exit 0; fi
	@cp deploy/.env.example $(ENV_FILE)
	@PG_PW=$$(openssl rand -hex 24); \
	MINIO_PW=$$(openssl rand -hex 24); \
	JWT=$$(openssl rand -base64 32); \
	PHONE=$$(openssl rand -base64 32); \
	IPH=$$(openssl rand -base64 32); \
	PHENC=$$(openssl rand -base64 32); \
	sed -i.bak \
		-e "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=$$PG_PW|" \
		-e "s|^DATABASE_URL=.*|DATABASE_URL=postgres://wt:$$PG_PW@127.0.0.1:5432/well_time?sslmode=disable|" \
		-e "s|^S3_SECRET_ACCESS_KEY=.*|S3_SECRET_ACCESS_KEY=$$MINIO_PW|" \
		-e "s|^WT_JWT_ED25519_SEED=.*|WT_JWT_ED25519_SEED=$$JWT|" \
		-e "s|^WT_PHONE_HMAC_KEY=.*|WT_PHONE_HMAC_KEY=$$PHONE|" \
		-e "s|^WT_IP_HASH_PEPPER=.*|WT_IP_HASH_PEPPER=$$IPH|" \
		-e "s|^WT_PHONE_ENC_KEY=.*|WT_PHONE_ENC_KEY=$$PHENC|" \
		$(ENV_FILE)
	@rm -f $(ENV_FILE).bak
	@echo "已生成 $(ENV_FILE)（含随机密钥，未纳入版本控制）"

up: ## 起本地依赖（PG16 / Redis / MinIO）
	@test -f $(ENV_FILE) || (echo "缺少 $(ENV_FILE)，先执行 make env"; exit 1)
	$(COMPOSE) up -d
	@echo "等待依赖就绪…"
	@$(COMPOSE) ps

down: ## 停本地依赖（保留数据卷）
	$(COMPOSE) down

logs: ## 跟随依赖日志
	$(COMPOSE) logs -f --tail=100

ps: ## 查看依赖状态
	$(COMPOSE) ps

migrate-up: ## 应用数据库迁移
	@set -a; . ./$(ENV_FILE); set +a; cd $(SERVER) && $(GO) run ./cmd/migrate -up

migrate-down: ## 回滚全部迁移（仅本地）
	@set -a; . ./$(ENV_FILE); set +a; cd $(SERVER) && $(GO) run ./cmd/migrate -down

migrate-version: ## 查看迁移版本
	@set -a; . ./$(ENV_FILE); set +a; cd $(SERVER) && $(GO) run ./cmd/migrate -version

sqlc: ## 重新生成 sqlc 代码
	cd $(SERVER) && $(SQLC) generate

test: ## 跑全部测试（未配置数据库时数据库用例自动跳过）
	@if [ -f $(ENV_FILE) ]; then set -a; . ./$(ENV_FILE); set +a; fi; \
	cd $(SERVER) && WTEST_DATABASE_URL="$${WTEST_DATABASE_URL:-$$DATABASE_URL}" $(GO) test ./...

lint: vet ## gofmt 检查 + go vet（CI 另跑 golangci-lint）
	@cd $(SERVER) && test -z "$$(gofmt -l . | grep -v '^db/gen/')" || (echo "以下文件未 gofmt："; gofmt -l . | grep -v '^db/gen/'; exit 1)

vet: ## go vet
	cd $(SERVER) && $(GO) vet ./...

fmt: ## gofmt -w
	cd $(SERVER) && gofmt -w $$(find . -name '*.go' -not -path './db/gen/*')

build: ## 编译三个进程
	cd $(SERVER) && $(GO) build -o ../bin/api ./cmd/api && $(GO) build -o ../bin/worker ./cmd/worker && $(GO) build -o ../bin/admin ./cmd/admin

run-api: ## 启动 api（需要 deploy/.env）
	@set -a; . ./$(ENV_FILE); set +a; cd $(SERVER) && $(GO) run ./cmd/api

run-worker: ## 启动 worker
	@set -a; . ./$(ENV_FILE); set +a; cd $(SERVER) && $(GO) run ./cmd/worker

run-admin: ## 启动 admin（仅本机回环）
	@set -a; . ./$(ENV_FILE); set +a; cd $(SERVER) && $(GO) run ./cmd/admin

check: up migrate-up test build ## 完整自检：依赖 → 迁移 → 测试 → 编译
	@echo "Phase 0 骨架自检通过"

clean: ## 清理构建产物（不动数据卷）
	rm -rf bin
