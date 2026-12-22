package auth

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
	"fmt"
	"log/slog"
	"regexp"
	"strings"
)

// SMSSender 是短信通道抽象：生产接合规供应商，本地用日志通道。
type SMSSender interface {
	Send(ctx context.Context, phoneE164, code string) error
}

// LogSender 只在没有真实通道时使用：**不打印验证码**（R3 的日志红线），只打印脱敏号码与结果。
type LogSender struct{ Logger *slog.Logger }

// Send 实现 SMSSender。
func (s LogSender) Send(_ context.Context, phoneE164, _ string) error {
	s.Logger.Info("短信已提交（未打印验证码）", slog.String("phone", MaskPhone(phoneE164)))
	return nil
}

var cnMobile = regexp.MustCompile(`^1[3-9]\d{9}$`)

// NormalizePhone 把用户输入的号码归一成 E.164（MVP 只支持境内号码）。
func NormalizePhone(raw string) (string, bool) {
	digits := strings.TrimSpace(raw)
	digits = strings.ReplaceAll(digits, " ", "")
	digits = strings.ReplaceAll(digits, "-", "")
	digits = strings.TrimPrefix(digits, "+86")
	digits = strings.TrimPrefix(digits, "0086")
	if !cnMobile.MatchString(digits) {
		return "", false
	}
	return "+86" + digits, true
}

// MaskPhone 输出 138****8000 形式；任何对外文案与日志都只允许用这个形式（R27）。
func MaskPhone(phoneE164 string) string {
	digits := strings.TrimPrefix(phoneE164, "+86")
	if len(digits) != 11 {
		return "***"
	}
	return digits[:3] + "****" + digits[7:]
}

// GenerateSMSCode 生成 6 位数字验证码（crypto/rand，均匀分布）。
func GenerateSMSCode() (string, error) {
	var buf [4]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "", fmt.Errorf("生成验证码: %w", err)
	}
	n := binary.BigEndian.Uint32(buf[:]) % 1000000
	return fmt.Sprintf("%06d", n), nil
}

// hmacSum 计算 HMAC-SHA256。
func hmacSum(key, msg []byte) []byte {
	m := hmac.New(sha256.New, key)
	m.Write(msg)
	return m.Sum(nil)
}

// PhoneHash 计算库内唯一索引用的 phone_hash = HMAC(k_phone, E.164)。
func PhoneHash(kPhone []byte, phoneE164 string) []byte {
	return hmacSum(kPhone, []byte(phoneE164))
}

// SMSPepper 从 k_phone 派生验证码专用子键（域分离：同一个根密钥不同用途）。
func SMSPepper(kPhone []byte) []byte {
	return hmacSum(kPhone, []byte("sms-code-pepper-v1"))
}

// CodeHash 计算 code_hash = HMAC(pepper, code)。
func CodeHash(pepper []byte, code string) []byte {
	return hmacSum(pepper, []byte(code))
}

// EqualHash 做常量时间比较，避免用长度或前缀泄露信息。
func EqualHash(a, b []byte) bool {
	return subtle.ConstantTimeCompare(a, b) == 1
}

// IPHash 计算 ip_hash = HMAC(pepper, ip)。
func IPHash(pepper []byte, ip string) []byte {
	return hmacSum(pepper, []byte(ip))
}

// GenerateRefreshToken 生成 32 字节不透明刷新令牌。
func GenerateRefreshToken() (string, error) {
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", fmt.Errorf("生成刷新令牌: %w", err)
	}
	return base64RawURL(buf), nil
}

// HashRefreshToken 只存哈希，不存令牌本身（§6.5.3）。
func HashRefreshToken(token string) []byte {
	sum := sha256.Sum256([]byte(token))
	return sum[:]
}
