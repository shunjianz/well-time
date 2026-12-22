// Package redisx 提供 Redis 客户端的建立与最小适配（限流等用途）。
package redisx

import (
	"context"
	"fmt"
	"time"

	"github.com/redis/go-redis/v9"
)

// Client 是 redis 客户端的最小适配层：把 *Cmd 的结果拍平成值，
// 便于限流器等调用方依赖窄接口做测试替换。
type Client struct {
	rdb *redis.Client
}

// New 建立连接并 Ping；url 为空时返回 (nil, nil)，表示不使用 Redis。
func New(ctx context.Context, url string) (*Client, error) {
	if url == "" {
		return nil, nil
	}
	opts, err := redis.ParseURL(url)
	if err != nil {
		return nil, fmt.Errorf("解析 REDIS_URL: %w", err)
	}
	rdb := redis.NewClient(opts)
	pingCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	if err := rdb.Ping(pingCtx).Err(); err != nil {
		_ = rdb.Close()
		return nil, fmt.Errorf("Redis 不可达: %w", err)
	}
	return &Client{rdb: rdb}, nil
}

// Close 关闭连接。
func (c *Client) Close() error { return c.rdb.Close() }

// Incr 自增。
func (c *Client) Incr(ctx context.Context, key string) (int64, error) {
	return c.rdb.Incr(ctx, key).Result()
}

// Expire 设置过期。
func (c *Client) Expire(ctx context.Context, key string, ttl time.Duration) (bool, error) {
	return c.rdb.Expire(ctx, key, ttl).Result()
}

// TTL 查询剩余过期时间。
func (c *Client) TTL(ctx context.Context, key string) (time.Duration, error) {
	return c.rdb.TTL(ctx, key).Result()
}
