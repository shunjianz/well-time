// Package config 负责进程配置与密钥注入。
//
// 约定（ARCHITECTURE §11.3、§12.2）：
//   - 配置只从环境变量读取，不读代码里的默认密钥；
//   - 任何密钥类配置都支持 `<NAME>_FILE` 形式（容器 secret 以文件挂载），优先于直接赋值；
//   - 密钥值一律用 Secret 类型包裹，日志与 JSON 序列化自动脱敏（R3）。
package config

import (
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"
)

// Env 是运行环境。
type Env string

const (
	EnvDev  Env = "dev"
	EnvTest Env = "test"
	EnvProd Env = "prod"
)

// Secret 是脱敏字符串：误打到日志里只会看到 [redacted]。
type Secret string

func (s Secret) String() string { return "[redacted]" }

// MarshalJSON 保证密钥不会被 json 序列化带出去。
func (s Secret) MarshalJSON() ([]byte, error) { return []byte(`"[redacted]"`), nil }

// Reveal 取真实值，仅允许在建立连接/签名的一瞬间调用。
func (s Secret) Reveal() string { return string(s) }

// Bytes 把 base64 编码的密钥解成字节，并校验长度。
func (s Secret) Bytes(wantLen int, name string) ([]byte, error) {
	raw := strings.TrimSpace(s.Reveal())
	if raw == "" {
		return nil, fmt.Errorf("缺少配置 %s", name)
	}
	b, err := base64.StdEncoding.DecodeString(raw)
	if err != nil {
		return nil, fmt.Errorf("配置 %s 不是合法的 base64: %w", name, err)
	}
	if wantLen > 0 && len(b) != wantLen {
		return nil, fmt.Errorf("配置 %s 长度应为 %d 字节，实际 %d", name, wantLen, len(b))
	}
	return b, nil
}

// S3 是对象存储配置。桶一律私有、无版本控制（R6）。
type S3 struct {
	Endpoint        string
	Region          string
	AccessKeyID     Secret
	SecretAccessKey Secret
	BucketOriginals string
	BucketAudit     string
	UseSSL          bool
}

// Config 是三个进程（api/worker/admin）共用的配置。
type Config struct {
	Env         Env
	HTTPAddr    string
	DatabaseURL Secret
	RedisURL    string

	JWTEd25519Seed Secret // access token（EdDSA）签名种子，32 字节
	PhoneHMACKey   Secret // 手机号 HMAC 索引键 k_phone，32 字节
	IPHashPepper   Secret // IP / 管理员标识哈希 pepper，32 字节
	PhoneEncKey    Secret // phone_enc 字段的 AEAD 密钥（本地 KMS 实现），32 字节

	WechatAppID     string // 微信开放平台 AppID；未配置则微信登录不可用
	WechatAppSecret Secret

	// DevSMSFixedCode 只在 WT_ENV=dev 时生效：本地联调无需真实短信通道。
	// 生产环境该字段恒为空，且不会被任何代码路径读取。
	DevSMSFixedCode string

	AccessTokenTTL  time.Duration
	RefreshTokenTTL time.Duration

	// PublicBaseURL 是 api 的对外地址：本地对象存储拼预签名 URL 用（生产走 S3，不读它）。
	PublicBaseURL string
	// ObjectRoot 是本地对象存储根目录（仅 dev/test）。
	ObjectRoot string

	S3 S3
}

// IsProd 表示生产环境（密钥与外部依赖缺一不可）。
func (c *Config) IsProd() bool { return c.Env == EnvProd }

// Load 从环境变量装配配置并做完整性校验。
func Load() (*Config, error) {
	env := Env(strings.ToLower(getenv("WT_ENV", string(EnvDev))))
	switch env {
	case EnvDev, EnvTest, EnvProd:
	default:
		return nil, fmt.Errorf("WT_ENV 取值非法: %q（可选 dev|test|prod）", env)
	}

	cfg := &Config{
		Env:             env,
		HTTPAddr:        getenv("WT_HTTP_ADDR", ":8080"),
		RedisURL:        getenv("REDIS_URL", ""),
		WechatAppID:     getenv("WT_WECHAT_APP_ID", ""),
		AccessTokenTTL:  getenvDuration("WT_ACCESS_TOKEN_TTL", 15*time.Minute),
		RefreshTokenTTL: getenvDuration("WT_REFRESH_TOKEN_TTL", 30*24*time.Hour),
		PublicBaseURL:   getenv("WT_PUBLIC_BASE_URL", "http://127.0.0.1:8080"),
		ObjectRoot:      getenv("WT_OBJECT_ROOT", "./var/objects"),
		S3: S3{
			Endpoint:        getenv("S3_ENDPOINT", ""),
			Region:          getenv("S3_REGION", "us-east-1"),
			BucketOriginals: getenv("S3_BUCKET_ORIGINALS", "wt-originals"),
			BucketAudit:     getenv("S3_BUCKET_AUDIT", "wt-audit"),
			UseSSL:          getenv("S3_USE_SSL", "false") == "true",
		},
	}
	if env == EnvDev {
		cfg.DevSMSFixedCode = getenv("WT_DEV_SMS_FIXED_CODE", "")
	}

	secretKeys := []struct {
		name string
		dst  *Secret
	}{
		{"DATABASE_URL", &cfg.DatabaseURL},
		{"WT_JWT_ED25519_SEED", &cfg.JWTEd25519Seed},
		{"WT_PHONE_HMAC_KEY", &cfg.PhoneHMACKey},
		{"WT_IP_HASH_PEPPER", &cfg.IPHashPepper},
		{"WT_PHONE_ENC_KEY", &cfg.PhoneEncKey},
		{"WT_WECHAT_APP_SECRET", &cfg.WechatAppSecret},
		{"S3_ACCESS_KEY_ID", &cfg.S3.AccessKeyID},
		{"S3_SECRET_ACCESS_KEY", &cfg.S3.SecretAccessKey},
	}

	var errs []error
	for _, sk := range secretKeys {
		v, err := getenvSecret(sk.name)
		if err != nil {
			errs = append(errs, err)
			continue
		}
		*sk.dst = Secret(v)
	}

	if cfg.DatabaseURL == "" {
		errs = append(errs, errors.New("缺少配置 DATABASE_URL（示例见 deploy/.env.example，可用 make env 生成）"))
	}
	if cfg.IsProd() {
		if cfg.S3.Endpoint == "" {
			errs = append(errs, errors.New("生产环境必须配置 S3_ENDPOINT"))
		}
		if cfg.S3.AccessKeyID == "" || cfg.S3.SecretAccessKey == "" {
			errs = append(errs, errors.New("生产环境必须配置 S3_ACCESS_KEY_ID 与 S3_SECRET_ACCESS_KEY"))
		}
		if cfg.WechatAppID != "" && cfg.WechatAppSecret == "" {
			errs = append(errs, errors.New("配置了 WT_WECHAT_APP_ID 却缺少 WT_WECHAT_APP_SECRET"))
		}
		for _, sk := range secretKeys[1:] {
			if sk.name == "WT_WECHAT_APP_SECRET" {
				continue // 微信登录是可选项，未配置时该登录方式不可用，不阻止启动
			}
			if _, err := sk.dst.Bytes(32, sk.name); err != nil {
				errs = append(errs, err)
			}
		}
	}
	if err := errors.Join(errs...); err != nil {
		return nil, fmt.Errorf("配置校验失败: %w", err)
	}
	return cfg, nil
}

// getenv 读取环境变量，未设置或为空白时返回默认值。
func getenv(key, fallback string) string {
	if v, ok := os.LookupEnv(key); ok && strings.TrimSpace(v) != "" {
		return strings.TrimSpace(v)
	}
	return fallback
}

// getenvDuration 读取时长（如 15m、720h），解析失败时用默认值并由启动日志暴露。
func getenvDuration(key string, fallback time.Duration) time.Duration {
	raw := getenv(key, "")
	if raw == "" {
		return fallback
	}
	d, err := time.ParseDuration(raw)
	if err != nil || d <= 0 {
		return fallback
	}
	return d
}

// getenvSecret 读取密钥：优先 `<KEY>_FILE`（容器 secret 文件），其次直接赋值。
func getenvSecret(key string) (string, error) {
	if path := os.Getenv(key + "_FILE"); path != "" {
		b, err := os.ReadFile(path)
		if err != nil {
			return "", fmt.Errorf("读取密钥文件 %s 失败: %w", path, err)
		}
		return strings.TrimSpace(string(b)), nil
	}
	return strings.TrimSpace(os.Getenv(key)), nil
}
