// Package ratelimit 提供固定窗口限流。
//
// MVP 的限流维度都很短（分钟级滑动窗口足够），实现两种后端：
//   - Redis：多副本共享，生产用（§2.3 "令牌桶/幂等/缓存"）；
//   - 内存：单进程，本地开发与测试用（REDIS_URL 为空时自动回退）。
package ratelimit

import (
	"context"
	"fmt"
	"sync"
	"time"
)

// Decision 是一次限流判定的结果。
type Decision struct {
	Allowed    bool
	RetryAfter time.Duration
}

// Limiter 是限流器接口。
type Limiter interface {
	// Allow 在 window 窗口内为 key 计数，超过 limit 即拒绝。
	Allow(ctx context.Context, key string, limit int, window time.Duration) (Decision, error)
}

// Memory 是单进程固定窗口计数器。
type Memory struct {
	mu      sync.Mutex
	windows map[string]*window
}

type window struct {
	count int
	start time.Time
}

// NewMemory 构造内存限流器。
func NewMemory() *Memory {
	return &Memory{windows: make(map[string]*window)}
}

// Allow 实现 Limiter。
func (m *Memory) Allow(_ context.Context, key string, limit int, win time.Duration) (Decision, error) {
	if limit <= 0 {
		return Decision{Allowed: true}, nil
	}
	now := time.Now()
	m.mu.Lock()
	defer m.mu.Unlock()

	w, ok := m.windows[key]
	if !ok || now.Sub(w.start) >= win {
		m.windows[key] = &window{count: 1, start: now}
		return Decision{Allowed: true}, nil
	}
	if w.count >= limit {
		return Decision{Allowed: false, RetryAfter: win - now.Sub(w.start)}, nil
	}
	w.count++
	return Decision{Allowed: true}, nil
}

// Redis 是共享固定窗口计数器（INCR + 首次设置过期）。
type Redis struct {
	client Cmdable
}

// Cmdable 收敛用到的 Redis 命令，便于测试替换。
type Cmdable interface {
	Incr(ctx context.Context, key string) (int64, error)
	Expire(ctx context.Context, key string, ttl time.Duration) (bool, error)
	TTL(ctx context.Context, key string) (time.Duration, error)
}

// NewRedis 构造 Redis 限流器。
func NewRedis(client Cmdable) *Redis {
	return &Redis{client: client}
}

// Allow 实现 Limiter。
func (r *Redis) Allow(ctx context.Context, key string, limit int, win time.Duration) (Decision, error) {
	if limit <= 0 {
		return Decision{Allowed: true}, nil
	}
	// 窗口键带窗口序号，避免"跨窗口污染"；过期时间略长于窗口用于兜底清理。
	bucket := fmt.Sprintf("rl:%s:%d", key, time.Now().Unix()/int64(win.Seconds()+1))
	n, err := r.client.Incr(ctx, bucket)
	if err != nil {
		return Decision{}, fmt.Errorf("限流计数: %w", err)
	}
	if n == 1 {
		if _, err := r.client.Expire(ctx, bucket, win+time.Minute); err != nil {
			return Decision{}, fmt.Errorf("限流窗口过期: %w", err)
		}
	}
	if n > int64(limit) {
		ttl, err := r.client.TTL(ctx, bucket)
		if err != nil || ttl < 0 {
			ttl = win
		}
		return Decision{Allowed: false, RetryAfter: ttl}, nil
	}
	return Decision{Allowed: true}, nil
}
