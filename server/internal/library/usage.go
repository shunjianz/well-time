// 云图库用量与配额（§7.3 #16、§8.10）。
//
// 口径一句话：**配额跟库走，引用不占空间，删相册不释放一个字节，删素材才释放**。
// 因此这里只统计 assets 行，相册引用（album_items）永不参与计算。
package library

import (
	"context"
	"errors"

	"github.com/jackc/pgx/v5"

	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
)

// UsageSlice 是一段用量分布（照片/视频、来源、设备）。
type UsageSlice struct {
	Key        string `json:"key"`
	AssetCount int64  `json:"assetCount"`
	Bytes      int64  `json:"bytes"`
}

// DeviceSummary 是筛选页"按设备"的一项（§8.0.2）。
type DeviceSummary struct {
	DeviceID    string `json:"deviceId"`
	AssetCount  int64  `json:"assetCount"`
	Bytes       int64  `json:"bytes"`
	LastTakenAt string `json:"lastTakenAt,omitempty"`
}

// Usage 是 GET /library/usage 的返回。
type Usage struct {
	// UsedBytes 与配额判定同源（libraries.used_bytes），回收站占用已含在内。
	UsedBytes  int64  `json:"usedBytes"`
	QuotaBytes int64  `json:"quotaBytes"`
	QuotaPlan  string `json:"quotaPlan"`
	FreeBytes  int64  `json:"freeBytes"`
	// OverQuota 为 true 时拒绝新上传，但已备份内容照常可读（§8.10：绝不静默删旧）。
	OverQuota bool `json:"overQuota"`
	// AssetCount 是库内素材总数（含待复核）；ActiveAssetCount 是仍在使用中的数量。
	AssetCount       int64 `json:"assetCount"`
	ActiveAssetCount int64 `json:"activeAssetCount"`
	// BackedUpCount 是"已加密备份完成"的数量（verify_state = verified）。
	// 与总量来自同一条 SQL，宫格顶部的「已备份 N / 共 M 张」直接用它，不会对不上。
	BackedUpCount int64           `json:"backedUpCount"`
	TrashedBytes  int64           `json:"trashedBytes"`
	TrashedCount  int64           `json:"trashedCount"`
	ByMediaType   []UsageSlice    `json:"byMediaType"`
	BySource      []UsageSlice    `json:"bySource"`
	ByDevice      []UsageSlice    `json:"byDevice"`
	Devices       []DeviceSummary `json:"devices"`
}

// Usage 处理 GET /library/usage。
func (s *Service) Usage(ctx context.Context, userID string) (Usage, error) {
	lib, err := s.libraryOf(ctx, userID)
	if err != nil {
		return Usage{}, err
	}
	user, err := s.q.GetUser(ctx, userID)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return Usage{}, httpkit.NewError(contract.CodeAuthInvalid, err)
		}
		return Usage{}, httpkit.NewError(contract.CodeInternal, err)
	}

	out := Usage{
		UsedBytes:  lib.UsedBytes,
		QuotaBytes: user.QuotaBytes,
		QuotaPlan:  user.QuotaPlan,
		AssetCount: int64(lib.AssetCount),
	}
	if out.QuotaBytes > out.UsedBytes {
		out.FreeBytes = out.QuotaBytes - out.UsedBytes
	}
	out.OverQuota = out.QuotaBytes > 0 && out.UsedBytes >= out.QuotaBytes

	byType, err := s.q.LibraryUsageByMediaType(ctx, lib.ID)
	if err != nil {
		return Usage{}, httpkit.NewError(contract.CodeInternal, err)
	}
	out.ByMediaType = make([]UsageSlice, 0, len(byType))
	for _, r := range byType {
		out.ByMediaType = append(out.ByMediaType, UsageSlice{Key: r.MediaType, AssetCount: r.AssetCount, Bytes: r.Bytes})
	}

	bySource, err := s.q.LibraryUsageBySource(ctx, lib.ID)
	if err != nil {
		return Usage{}, httpkit.NewError(contract.CodeInternal, err)
	}
	out.BySource = make([]UsageSlice, 0, len(bySource))
	for _, r := range bySource {
		out.BySource = append(out.BySource, UsageSlice{Key: r.Source, AssetCount: r.AssetCount, Bytes: r.Bytes})
	}

	byDevice, err := s.q.LibraryUsageByDevice(ctx, lib.ID)
	if err != nil {
		return Usage{}, httpkit.NewError(contract.CodeInternal, err)
	}
	out.ByDevice = make([]UsageSlice, 0, len(byDevice))
	for _, r := range byDevice {
		out.ByDevice = append(out.ByDevice, UsageSlice{Key: r.DeviceID.String, AssetCount: r.AssetCount, Bytes: r.Bytes})
	}

	counts, err := s.q.LibraryAssetCounts(ctx, lib.ID)
	if err != nil {
		return Usage{}, httpkit.NewError(contract.CodeInternal, err)
	}
	out.ActiveAssetCount = counts.ActiveCount
	out.BackedUpCount = counts.BackedUpCount

	trashed, err := s.q.LibraryTrashedUsage(ctx, lib.ID)
	if err != nil {
		return Usage{}, httpkit.NewError(contract.CodeInternal, err)
	}
	out.TrashedBytes = trashed.Bytes
	out.TrashedCount = trashed.AssetCount

	devices, err := s.q.ListLibraryDevices(ctx, lib.ID)
	if err != nil {
		return Usage{}, httpkit.NewError(contract.CodeInternal, err)
	}
	out.Devices = make([]DeviceSummary, 0, len(devices))
	for _, d := range devices {
		item := DeviceSummary{DeviceID: d.DeviceID.String, AssetCount: d.AssetCount, Bytes: d.Bytes}
		if d.LastTakenAt.Valid {
			item.LastTakenAt = formatTS(d.LastTakenAt.Time)
		}
		out.Devices = append(out.Devices, item)
	}
	return out, nil
}
