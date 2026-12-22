// Package storefactory 按配置组装对象存储：生产走 S3，本地/测试走本地目录。
//
// 放在独立包里，是为了让 api 与 worker 用同一套选择逻辑——两边若不一致，
// 会出现"api 签发 S3 地址、worker 去本地目录找对象"的错位。
package storefactory

import (
	"errors"

	"github.com/well-time/well-time/server/internal/platform/config"
	"github.com/well-time/well-time/server/internal/platform/objectstore"
)

// Build 返回对象存储实现；第二个返回值非空表示用的是本地实现（api 需要额外挂直传路由）。
func Build(cfg *config.Config, signKey []byte) (objectstore.Store, *objectstore.Local, error) {
	if cfg.S3.Endpoint != "" {
		s3, err := objectstore.NewS3(objectstore.S3Config{
			Endpoint:        cfg.S3.Endpoint,
			Region:          cfg.S3.Region,
			AccessKeyID:     cfg.S3.AccessKeyID.Reveal(),
			SecretAccessKey: cfg.S3.SecretAccessKey.Reveal(),
			Bucket:          cfg.S3.BucketOriginals,
			UseSSL:          cfg.S3.UseSSL,
		})
		if err != nil {
			return nil, nil, err
		}
		return s3, nil, nil
	}
	if cfg.IsProd() {
		return nil, nil, errors.New("生产环境必须配置 S3_ENDPOINT（本地目录实现只在 dev/test 可用）")
	}
	local, err := objectstore.NewLocal(cfg.ObjectRoot, cfg.PublicBaseURL, signKey)
	if err != nil {
		return nil, nil, err
	}
	return local, local, nil
}
