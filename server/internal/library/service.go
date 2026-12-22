// Package library 是云图库的读侧（§7.3 #42/#16/#14）：宫格分页、按天分组、
// 按来源/设备筛选、用量配额、增量同步。
//
// 读侧没有 ACL 判断：云图库每用户唯一（§8.14），"这个库是不是你的"就是唯一的授权条件，
// 解密门槛在客户端（`LK` 在设备上，服务端只有密文）。
package library

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
)

// 分页常量（§7.3 参数说明：禁止 offset 分页）。
const (
	// DefaultPageSize 是宫格一页的默认条数（约两屏）。
	DefaultPageSize = 60
	// MaxPageSize 是单页上限，防止一次拉全库。
	MaxPageSize = 200
	// DefaultChangeLimit 是增量同步一页的默认条数。
	DefaultChangeLimit = 500
	// MaxChangeLimit 是增量同步单页上限。
	MaxChangeLimit = 1000
)

// 允许的枚举值（与 §7.2 列注释一致）。
var (
	validSources = map[string]bool{"camera": true, "screenshot": true, "imported": true, "other": true}
)

// Deps 是读侧依赖。
type Deps struct {
	Pool    *pgxpool.Pool
	Queries *dbgen.Queries
}

// Service 实现云图库读侧。
type Service struct {
	pool *pgxpool.Pool
	q    *dbgen.Queries
}

// NewService 构造读侧服务。
func NewService(d Deps) (*Service, error) {
	if d.Pool == nil || d.Queries == nil {
		return nil, errors.New("云图库读侧依赖不完整")
	}
	return &Service{pool: d.Pool, q: d.Queries}, nil
}

// libraryOf 取调用者的云图库；账号未完成初始化时按"素材不在库中"处理。
func (s *Service) libraryOf(ctx context.Context, userID string) (dbgen.Libraries, error) {
	lib, err := s.q.GetLibraryByUser(ctx, userID)
	if errors.Is(err, pgx.ErrNoRows) {
		return dbgen.Libraries{}, httpkit.NewError(contract.CodeAssetNotInLibrary, err)
	}
	if err != nil {
		return dbgen.Libraries{}, httpkit.NewError(contract.CodeInternal, err)
	}
	return lib, nil
}

// formatTS 统一用 UTC RFC3339 输出时间，客户端不需要猜时区。
func formatTS(t time.Time) string { return t.UTC().Format(time.RFC3339) }

// validateSourceFilter 校验来源筛选值，未知取值直接拒绝（不做静默忽略）。
func validateSourceFilter(sources []string) error {
	for _, s := range sources {
		if !validSources[s] {
			return httpkit.NewError(contract.CodePreconditionFailed,
				fmt.Errorf("source 非法: %q（可选 camera / screenshot / imported / other）", s))
		}
	}
	return nil
}
