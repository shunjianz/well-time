// Package dbtest 提供契约测试用的数据库夹具。
//
// 没有配置 WTEST_DATABASE_URL 时测试自动跳过（本地默认不依赖数据库）；
// CI 里由 postgres:16 service 提供该变量，见 .github/workflows/ci.yml。
package dbtest

import (
	"context"
	"os"
	"testing"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/well-time/well-time/server/db"
	"github.com/well-time/well-time/server/db/gen"
)

// truncateSQL 清空所有表；无外键的表必须显式列出。
const truncateSQL = `TRUNCATE TABLE
	changes, tombstones, jobs, audit_log, share_link_hits, storage_objects,
	upload_sessions, album_key_requests, users
	RESTART IDENTITY CASCADE`

// New 返回连到测试库的连接池与 sqlc Queries，并在返回前跑完迁移 + 清库。
func New(t *testing.T) (*pgxpool.Pool, *dbgen.Queries) {
	t.Helper()
	url := os.Getenv("WTEST_DATABASE_URL")
	if url == "" {
		t.Skip("未配置 WTEST_DATABASE_URL，跳过数据库契约测试")
	}
	ctx := context.Background()
	if err := db.Up(ctx, url); err != nil {
		t.Fatalf("应用迁移失败: %v", err)
	}
	pool, err := pgxpool.New(ctx, url)
	if err != nil {
		t.Fatalf("连接测试库失败: %v", err)
	}
	t.Cleanup(pool.Close)
	if _, err := pool.Exec(ctx, truncateSQL); err != nil {
		t.Fatalf("清空测试库失败: %v", err)
	}
	return pool, dbgen.New(pool)
}
