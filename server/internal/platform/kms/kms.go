// Package kms 收敛"服务端可见的少量敏感字段"的封装加密。
//
// 与内容加密（端到端）无关：这里只处理 `account_identities.phone_enc` 这类
// 客服/DLT 场景需要解密、且读取要审计的字段（§6.6）。生产环境应换成云 KMS 的
// AEAD 接口（实例角色短期凭证），本地/compose 用本包的密钥实现。
package kms

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"errors"
	"fmt"
)

// AEAD 是最小封装接口：Seal 返回 nonce‖ciphertext，Open 反向。
type AEAD interface {
	Seal(plaintext, aad []byte) ([]byte, error)
	Open(sealed, aad []byte) ([]byte, error)
}

// nonceLen 是 AES-GCM 的标准 nonce 长度。
const nonceLen = 12

// Local 是基于 AES-256-GCM 的本地实现（密钥来自 WT_PHONE_ENC_KEY）。
type Local struct {
	aead cipher.AEAD
}

// NewLocal 用 32 字节密钥构造。
func NewLocal(key []byte) (*Local, error) {
	if len(key) != 32 {
		return nil, fmt.Errorf("kms 密钥长度应为 32 字节，实际 %d", len(key))
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, fmt.Errorf("初始化 AES: %w", err)
	}
	aead, err := cipher.NewGCM(block)
	if err != nil {
		return nil, fmt.Errorf("初始化 GCM: %w", err)
	}
	return &Local{aead: aead}, nil
}

// Seal 加密并前置随机 nonce。
func (l *Local) Seal(plaintext, aad []byte) ([]byte, error) {
	nonce := make([]byte, nonceLen)
	if _, err := rand.Read(nonce); err != nil {
		return nil, fmt.Errorf("生成 nonce: %w", err)
	}
	return l.aead.Seal(nonce, nonce, plaintext, aad), nil
}

// Open 解密 nonce‖ciphertext。
func (l *Local) Open(sealed, aad []byte) ([]byte, error) {
	if len(sealed) <= nonceLen {
		return nil, errors.New("密文长度不足")
	}
	return l.aead.Open(nil, sealed[:nonceLen], sealed[nonceLen:], aad)
}

// PhoneAAD 是 phone_enc 的附加认证数据：把密文绑定到"这是手机号字段"，
// 防止与其它字段的密文互换。
var PhoneAAD = []byte("phone\x00")
