// 增量同步（§7.3 #14）：只读 changes 单表，只返回已提交水位内的行。
//
// 三条硬约束：
//   - 墓碑不单独维护，删除就是同一条日志里的 `op='delete'`（v2.1 收敛）；
//   - 只返回 `commit_xid < pg_snapshot_xmin` 的行，避免"未提交的小 seq 先被读到"→ 客户端游标跳行；
//   - seq 是全局单调序号，不保证提交顺序，客户端必须按 `nextSeq` 推进而不是按最大 seq 猜。
package library

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
)

// ChangeEntry 是一条变更。
type ChangeEntry struct {
	Seq      int64  `json:"seq"`
	Scope    string `json:"scope"`
	ScopeID  string `json:"scopeId"`
	Entity   string `json:"entity"`
	EntityID string `json:"entityId"`
	Op       string `json:"op"`
	// State 从 payload.state 提出来的便利字段：素材 upsert 是 active，墓碑是 trashed/purged。
	// 客户端不该解析 payload 才知道"这条是不是删除"，但完整 payload 仍原样带回。
	State string `json:"state,omitempty"`
	// VerifyState 是复核结论（pending / verified / mismatch）：客户端据此把宫格角标
	// 从「待备份」翻成「已备份」，不必重新拉整页（§8.15.3）。
	VerifyState string          `json:"verifyState,omitempty"`
	Payload     json.RawMessage `json:"payload,omitempty"`
	CreatedAt   string          `json:"createdAt"`
}

// ChangesPage 是 GET /sync/changes 的返回。
type ChangesPage struct {
	Changes    []ChangeEntry `json:"changes"`
	NextSeq    int64         `json:"nextSeq"`
	HasMore    bool          `json:"hasMore"`
	ServerTime string        `json:"serverTime"`
}

// Changes 处理 GET /sync/changes?since=&limit=。
//
// `since` 不传表示**只取水位**：返回空的 changes 与当前最大 seq，供首屏对齐游标使用
// （首屏的素材来自 `/library/assets`，把历史日志全部重放一遍纯属浪费）。
// 传 `since=0` 才是"从头重放"。
func (s *Service) Changes(ctx context.Context, userID string, since *int64, limit int) (ChangesPage, error) {
	if since != nil && *since < 0 {
		return ChangesPage{}, httpkit.NewError(contract.CodePreconditionFailed, errors.New("since 不能为负数"))
	}
	if limit <= 0 {
		limit = DefaultChangeLimit
	}
	if limit > MaxChangeLimit {
		limit = MaxChangeLimit
	}
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return ChangesPage{}, err
	}

	if since == nil {
		watermark, err := s.q.LatestChangeSeq(ctx, dbgen.LatestChangeSeqParams{Scope: "library", ScopeID: lib.ID})
		if err != nil {
			return ChangesPage{}, httpkit.NewError(contract.CodeInternal, err)
		}
		return ChangesPage{
			Changes: []ChangeEntry{}, NextSeq: watermark, HasMore: false, ServerTime: formatTS(time.Now()),
		}, nil
	}

	// 多取一条判断 hasMore。
	rows, err := s.q.ListChangesSince(ctx, dbgen.ListChangesSinceParams{
		Scope: "library", ScopeID: lib.ID, SinceSeq: *since, RowLimit: int32(limit + 1),
	})
	if err != nil {
		return ChangesPage{}, httpkit.NewError(contract.CodeInternal, err)
	}
	hasMore := len(rows) > limit
	if hasMore {
		rows = rows[:limit]
	}

	page := ChangesPage{
		Changes:    make([]ChangeEntry, 0, len(rows)),
		NextSeq:    *since,
		HasMore:    hasMore,
		ServerTime: formatTS(time.Now()),
	}
	for _, r := range rows {
		entry := ChangeEntry{
			Seq:       r.Seq,
			Scope:     r.Scope,
			ScopeID:   r.ScopeID,
			Entity:    r.Entity,
			EntityID:  r.EntityID,
			Op:        r.Op,
			CreatedAt: formatTS(r.CreatedAt.Time),
		}
		if len(r.Payload) > 0 {
			entry.Payload = json.RawMessage(r.Payload)
			var payload struct {
				State       string `json:"state"`
				VerifyState string `json:"verifyState"`
			}
			if err := json.Unmarshal(r.Payload, &payload); err == nil {
				entry.State = payload.State
				entry.VerifyState = payload.VerifyState
			}
		}
		page.Changes = append(page.Changes, entry)
		// 游标只按"已经取到的最大 seq"推进：跳过的行下一轮会被重新拉到，
		// 客户端按 assetId 幂等合并即可，宁可重放一次也不能漏。
		if r.Seq > page.NextSeq {
			page.NextSeq = r.Seq
		}
	}
	if len(rows) == 0 {
		page.NextSeq = *since
	}
	return page, nil
}
