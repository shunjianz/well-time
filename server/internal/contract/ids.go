// Package contract 收纳服务端与客户端共享的接口契约常量：
// 资源 ID 规则（§7.1）、错误码（§7.5）、信封 AAD（§8.16.2 P1-1）、
// 密文容器格式与算法套件标识（§5.4、§4.4）。
//
// 这里的值属于"数据形状"级别，改动等于改契约：必须先改 ARCHITECTURE，再改本包。
package contract

import (
	"crypto/rand"
	"errors"
	"fmt"
)

// ID 规则（ARCHITECTURE §7.1）：80 bit CSPRNG + Crockford Base32，固定 16 字符，无类型前缀。
const (
	// IDBytes 是资源 ID 的熵长度：10 字节 = 80 bit。
	IDBytes = 10
	// IDLength 是资源 ID 的编码长度：16 字符。
	IDLength = 16
	// IDAlphabet 是 Crockford Base32 字母表：去掉了 I、L、O、U，避免与 1/0 混淆。
	IDAlphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
)

// ErrInvalidID 表示入参不是合法的 16 字符资源 ID。
var ErrInvalidID = errors.New("invalid resource id")

// idBitsPerChar 是 Base32 每字符承载的比特数。
const idBitsPerChar = 5

// EncodeID 把 10 字节随机值编码成 16 字符的 Crockford Base32 资源 ID。
func EncodeID(raw []byte) (string, error) {
	if len(raw) != IDBytes {
		return "", fmt.Errorf("%w: want %d bytes, got %d", ErrInvalidID, IDBytes, len(raw))
	}
	// 80 bit 恰好是 16 个 5 bit 分组：按高位在前逐组取值。
	out := make([]byte, 0, IDLength)
	for i := 0; i < IDLength; i++ {
		bitPos := i * idBitsPerChar
		var v uint32
		for b := 0; b < idBitsPerChar; b++ {
			pos := bitPos + b
			byteIdx := pos / 8
			bitIdx := uint(7 - pos%8)
			bit := (raw[byteIdx] >> bitIdx) & 1
			v = v<<1 | uint32(bit)
		}
		out = append(out, IDAlphabet[v])
	}
	return string(out), nil
}

// GenerateID 生成一个新的 16 字符资源 ID。客户端与服务端共用同一规则（§7.1）。
func GenerateID() (string, error) {
	var raw [IDBytes]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("generate id: %w", err)
	}
	return EncodeID(raw[:])
}

// ValidID 判断 s 是否为合法的资源 ID：长度 16、字符全部落在 Crockford 字母表、且为大写规范形式。
func ValidID(s string) bool {
	if len(s) != IDLength {
		return false
	}
	for i := 0; i < len(s); i++ {
		if !isAlphabetChar(s[i]) {
			return false
		}
	}
	return true
}

func isAlphabetChar(c byte) bool {
	for i := 0; i < len(IDAlphabet); i++ {
		if IDAlphabet[i] == c {
			return true
		}
	}
	return false
}
