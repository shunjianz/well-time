package contract

import (
	"bytes"
	"strings"
	"testing"
)

func TestEncodeID_KnownVectors(t *testing.T) {
	tests := []struct {
		name string
		raw  []byte
		want string
	}{
		{"全零", make([]byte, IDBytes), "0000000000000000"},
		{"全一比特", bytes.Repeat([]byte{0xff}, IDBytes), "ZZZZZZZZZZZZZZZZ"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := EncodeID(tt.raw)
			if err != nil {
				t.Fatalf("EncodeID: %v", err)
			}
			if got != tt.want {
				t.Fatalf("EncodeID = %q, want %q", got, tt.want)
			}
		})
	}
}

func TestEncodeID_WrongLength(t *testing.T) {
	if _, err := EncodeID(make([]byte, IDBytes-1)); err == nil {
		t.Fatal("长度不足时应返回错误")
	}
	if _, err := EncodeID(make([]byte, IDBytes+1)); err == nil {
		t.Fatal("长度超出时应返回错误")
	}
}

// TestEncodeID_RoundTrip 用测试内的解码器验证位序（编码器与文档示例 §7.1 一致）。
func TestEncodeID_RoundTrip(t *testing.T) {
	example := "9H4M2KXQ7T3ZP8VA" // §7.1 示例
	if !ValidID(example) {
		t.Fatalf("文档示例 %q 应合法", example)
	}
	raw := decodeID(t, example)
	got, err := EncodeID(raw)
	if err != nil {
		t.Fatalf("EncodeID: %v", err)
	}
	if got != example {
		t.Fatalf("往返编码 = %q, want %q", got, example)
	}
}

func TestGenerateID(t *testing.T) {
	seen := make(map[string]struct{}, 512)
	for i := 0; i < 512; i++ {
		id, err := GenerateID()
		if err != nil {
			t.Fatalf("GenerateID: %v", err)
		}
		if !ValidID(id) {
			t.Fatalf("生成的 ID 非法: %q", id)
		}
		if _, dup := seen[id]; dup {
			t.Fatalf("512 次生成出现重复（概率可忽略，说明随机源异常）: %q", id)
		}
		seen[id] = struct{}{}
	}
}

func TestValidID(t *testing.T) {
	cases := []struct {
		id   string
		want bool
	}{
		{"9H4M2KXQ7T3ZP8VA", true},
		{"0000000000000000", true},
		{"9h4m2kxq7t3zp8va", false},  // 小写不是规范形式
		{"9H4M2KXQ7T3ZP8V", false},   // 15 字符
		{"9H4M2KXQ7T3ZP8VAA", false}, // 17 字符
		{"9H4M2KXQ7T3ZP8VI", false},  // 含 I（字母表外）
		{"9H4M2KXQ7T3ZP8VL", false},  // 含 L
		{"9H4M2KXQ7T3ZP8VO", false},  // 含 O
		{"9H4M2KXQ7T3ZP8VU", false},  // 含 U
		{"9H4M2KXQ7T3ZP8V-", false},  // 含连字符
		{"", false},
		{"９H4M2KXQ7T3ZP8VA", false}, // 全角字符按字节比较必须拒绝
	}
	for _, c := range cases {
		if got := ValidID(c.id); got != c.want {
			t.Errorf("ValidID(%q) = %v, want %v", c.id, got, c.want)
		}
	}
}

// decodeID 是测试专用解码器（生产侧不需要把 ID 反解成字节）。
func decodeID(t *testing.T, id string) []byte {
	t.Helper()
	raw := make([]byte, IDBytes)
	for i := 0; i < IDLength; i++ {
		idx := strings.IndexByte(IDAlphabet, id[i])
		if idx < 0 {
			t.Fatalf("非法字符 %q", id[i])
		}
		for b := 0; b < idBitsPerChar; b++ {
			bit := uint32(idx>>uint(idBitsPerChar-1-b)) & 1
			pos := i*idBitsPerChar + b
			if bit == 1 {
				raw[pos/8] |= 1 << uint(7-pos%8)
			}
		}
	}
	return raw
}
