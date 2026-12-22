// Package db 提供数据库迁移与 sqlc 生成代码。
//
// 迁移文件内嵌进二进制，部署时不依赖外部 CLI；sqlc 生成的代码在 db/gen。
package db

import (
	"context"
	"database/sql"
	"embed"
	"errors"
	"fmt"

	"github.com/golang-migrate/migrate/v4"
	"github.com/golang-migrate/migrate/v4/database/postgres"
	"github.com/golang-migrate/migrate/v4/source/iofs"

	_ "github.com/jackc/pgx/v5/stdlib" // database/sql 驱动 "pgx"
)

//go:embed migrations/*.sql
var migrationsFS embed.FS

// migrationsDir 是内嵌迁移文件所在目录。
const migrationsDir = "migrations"

// NewMigrator 基于内嵌迁移文件与给定数据库连接创建迁移器。
func NewMigrator(ctx context.Context, databaseURL string) (*migrate.Migrate, error) {
	src, err := iofs.New(migrationsFS, migrationsDir)
	if err != nil {
		return nil, fmt.Errorf("加载内嵌迁移文件: %w", err)
	}
	sqlDB, err := sql.Open("pgx", databaseURL)
	if err != nil {
		return nil, fmt.Errorf("打开数据库连接: %w", err)
	}
	if err := sqlDB.PingContext(ctx); err != nil {
		_ = sqlDB.Close()
		return nil, fmt.Errorf("数据库不可达: %w", err)
	}
	driver, err := postgres.WithInstance(sqlDB, &postgres.Config{})
	if err != nil {
		_ = sqlDB.Close()
		return nil, fmt.Errorf("初始化迁移驱动: %w", err)
	}
	m, err := migrate.NewWithInstance("iofs", src, "postgres", driver)
	if err != nil {
		_ = sqlDB.Close()
		return nil, fmt.Errorf("初始化迁移器: %w", err)
	}
	return m, nil
}

// Up 应用全部未执行的迁移；返回 ErrNoChange 之外的错误。
func Up(ctx context.Context, databaseURL string) error {
	m, err := NewMigrator(ctx, databaseURL)
	if err != nil {
		return err
	}
	defer m.Close()
	if err := m.Up(); err != nil && !errors.Is(err, migrate.ErrNoChange) {
		return fmt.Errorf("应用迁移: %w", err)
	}
	return nil
}

// Down 回滚全部迁移（仅用于本地与 CI）。
func Down(ctx context.Context, databaseURL string) error {
	m, err := NewMigrator(ctx, databaseURL)
	if err != nil {
		return err
	}
	defer m.Close()
	if err := m.Down(); err != nil && !errors.Is(err, migrate.ErrNoChange) {
		return fmt.Errorf("回滚迁移: %w", err)
	}
	return nil
}

// Version 返回当前迁移版本与 dirty 标记。
func Version(ctx context.Context, databaseURL string) (version uint, dirty bool, err error) {
	m, err := NewMigrator(ctx, databaseURL)
	if err != nil {
		return 0, false, err
	}
	defer m.Close()
	version, dirty, err = m.Version()
	if errors.Is(err, migrate.ErrNilVersion) {
		return 0, false, nil
	}
	return version, dirty, err
}

// Steps 向前/向后迁移 n 步（正数为 up）。
func Steps(ctx context.Context, databaseURL string, n int) error {
	m, err := NewMigrator(ctx, databaseURL)
	if err != nil {
		return err
	}
	defer m.Close()
	if err := m.Steps(n); err != nil && !errors.Is(err, migrate.ErrNoChange) {
		return fmt.Errorf("迁移 %d 步: %w", n, err)
	}
	return nil
}
