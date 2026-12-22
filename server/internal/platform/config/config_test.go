package config

import (
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
)

// TestSecret_Redacted 密钥不得出现在日志与 JSON 里（R3）。
func TestSecret_Redacted(t *testing.T) {
	s := Secret("super-secret-value")
	if strings.Contains(s.String(), "super-secret") {
		t.Error("Secret.String() 泄漏了明文")
	}
	raw, err := json.Marshal(map[string]any{"key": s})
	if err != nil {
		t.Fatalf("序列化失败: %v", err)
	}
	if strings.Contains(string(raw), "super-secret") {
		t.Errorf("JSON 序列化泄漏了明文: %s", raw)
	}
	if s.Reveal() != "super-secret-value" {
		t.Error("Reveal() 应返回明文，供建立连接时使用")
	}
}

func TestSecret_Bytes(t *testing.T) {
	raw := strings.Repeat("k", 32)
	s := Secret(base64.StdEncoding.EncodeToString([]byte(raw)))

	got, err := s.Bytes(32, "WT_TEST_KEY")
	if err != nil {
		t.Fatalf("解码失败: %v", err)
	}
	if string(got) != raw {
		t.Error("解码结果与原值不一致")
	}
	if _, err := s.Bytes(16, "WT_TEST_KEY"); err == nil {
		t.Error("长度不符时应报错")
	}
	if _, err := Secret("不是base64").Bytes(32, "WT_TEST_KEY"); err == nil {
		t.Error("非法 base64 时应报错")
	}
	if _, err := Secret("").Bytes(32, "WT_TEST_KEY"); err == nil {
		t.Error("空值时应报错")
	}
}

func TestLoad_MissingDatabaseURL(t *testing.T) {
	t.Setenv("WT_ENV", "dev")
	t.Setenv("DATABASE_URL", "")
	if _, err := Load(); err == nil {
		t.Fatal("缺少 DATABASE_URL 时应加载失败，而不是带着空配置启动")
	}
}

func TestLoad_InvalidEnv(t *testing.T) {
	t.Setenv("WT_ENV", "staging")
	t.Setenv("DATABASE_URL", "postgres://localhost/db")
	if _, err := Load(); err == nil {
		t.Fatal("非法 WT_ENV 应加载失败")
	}
}

func TestLoad_ProdRequiresSecrets(t *testing.T) {
	t.Setenv("WT_ENV", "prod")
	t.Setenv("DATABASE_URL", "postgres://localhost/db")
	t.Setenv("S3_ENDPOINT", "https://s3.example.com")
	for _, key := range []string{"WT_JWT_ED25519_SEED", "WT_PHONE_HMAC_KEY", "WT_IP_HASH_PEPPER", "S3_ACCESS_KEY_ID", "S3_SECRET_ACCESS_KEY"} {
		t.Setenv(key, "")
	}
	if _, err := Load(); err == nil {
		t.Fatal("生产环境缺少密钥应加载失败")
	}
}

func TestLoad_DevDefaults(t *testing.T) {
	t.Setenv("WT_ENV", "dev")
	t.Setenv("DATABASE_URL", "postgres://localhost/db")
	cfg, err := Load()
	if err != nil {
		t.Fatalf("开发环境最小配置应可加载: %v", err)
	}
	if cfg.HTTPAddr != ":8080" {
		t.Errorf("默认监听地址 = %q, want :8080", cfg.HTTPAddr)
	}
	if cfg.S3.BucketOriginals != "wt-originals" || cfg.S3.BucketAudit != "wt-audit" {
		t.Errorf("默认桶名不符: %+v", cfg.S3)
	}
	if cfg.IsProd() {
		t.Error("dev 不应被判定为生产环境")
	}
}
