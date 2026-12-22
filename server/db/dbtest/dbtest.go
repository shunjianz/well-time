// Package dbtest 提供契约测试用的数据库夹具。
//
// 没有配置 WTEST_DATABASE_URL 时测试自动跳过（本地默认不依赖数据库）；
// CI 里由 postgres:16 service 提供该变量，见 .github/workflows/ci.yml。
//
// 并发说明：`go test ./...` 会并行跑多个包，而这些包共用同一个测试库。
// 因此这里用会话级 advisory lock 把"迁移 + 清库 + 用例执行"整段串行化，
// 否则 TRUNCATE 之间会互相死锁，或者清掉别人正在用的数据。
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
	upload_sessions, album_key_requests, sms_codes, users
	RESTART IDENTITY CASCADE`

// lockKey 是测试库串行化用的 advisory lock 键（取值任意，只需全局唯一）。
const lockKey int64 = 0x5754_5445_5354_0001

// New 返回连到测试库的连接池与 sqlc Queries，并在返回前跑完迁移 + 清库。
// 返回的连接池在整个测试期间持有 advisory lock，测试结束自动释放。
func New(t *testing.T) (*pgxpool.Pool, *dbgen.Queries) {
	t.Helper()
	url := os.Getenv("WTEST_DATABASE_URL")
	if url == "" {
		t.Skip("未配置 WTEST_DATABASE_URL，跳过数据库契约测试")
	}
	ctx := context.Background()
	pool, err := pgxpool.New(ctx, url)
	if err != nil {
		t.Fatalf("连接测试库失败: %v", err)
	}
	t.Cleanup(pool.Close)

	// 独占一条连接持锁，避免连接池回收导致锁丢失。
	conn, err := pool.Acquire(ctx)
	if err != nil {
		t.Fatalf("获取独占连接失败: %v", err)
	}
	if _, err := conn.Exec(ctx, "SELECT pg_advisory_lock($1)", lockKey); err != nil {
		conn.Release()
		t.Fatalf("获取测试库锁失败: %v", err)
	}
	t.Cleanup(func() {
		_, _ = conn.Exec(context.Background(), "SELECT pg_advisory_unlock($1)", lockKey)
		conn.Release()
	})

	if err := db.Up(ctx, url); err != nil {
		t.Fatalf("应用迁移失败: %v", err)
	}
	if _, err := pool.Exec(ctx, truncateSQL); err != nil {
		t.Fatalf("清空测试库失败: %v", err)
	}
	return pool, dbgen.New(pool)
}
