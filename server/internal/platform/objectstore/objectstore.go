// Package objectstore 是对象存储的薄封装：业务侧只关心"给我一个能 PUT 的地址"，
// 不关心背后是云对象存储还是本地目录（§5.1 ⑤ 直传、§5.2 断点续传）。
//
// 两条实现：
//   - Local：本地目录 + 由 api 暴露的临时直传路由（仅 dev/test，WT_ENV!=prod）
//   - S3：SigV4 预签名（生产形态，见 s3.go）
//
// 约定：storage_key 一律由服务端生成，客户端拿到的只是"绑定了某个 key 的地址"（R33）。
package objectstore

import (
	"context"
	"crypto/hmac"
	"crypto/md5"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/well-time/well-time/server/internal/contract"
)

// Part 是一个已上传分片的回执（complete 时回传）。
type Part struct {
	N    int
	ETag string
}

// ObjectInfo 是服务端对已落地对象的校验结果。
type ObjectInfo struct {
	Size   int64
	SHA256 []byte
}

// ErrNotFound 表示对象不存在（台账与物理状态不一致时用于报警，不直接暴露给客户端）。
var ErrNotFound = errors.New("对象不存在")

// Store 是对象存储抽象。
type Store interface {
	// PresignPut 生成单 PUT 地址（小于分片阈值的对象走这条）。
	PresignPut(ctx context.Context, key string, ttl time.Duration) (string, error)
	// PresignGet 生成单对象 GET 地址（下载密文；短时效、单对象）。
	PresignGet(ctx context.Context, key string, ttl time.Duration) (string, error)
	// NewMultipart 创建分片上传，返回对象存储侧的 uploadId。
	NewMultipart(ctx context.Context, key string) (string, error)
	// PresignPart 生成第 n 片的 PUT 地址。
	PresignPart(ctx context.Context, key, uploadID string, n int, ttl time.Duration) (string, error)
	// CompleteMultipart 合并分片。
	CompleteMultipart(ctx context.Context, key, uploadID string, parts []Part) error
	// AbortMultipart 放弃分片上传。
	AbortMultipart(ctx context.Context, key, uploadID string) error
	// Stat 返回对象大小与整对象 SHA-256（服务端校验用）。
	Stat(ctx context.Context, key string) (ObjectInfo, error)
	// Delete 删除对象；对象不存在视为成功（幂等）。
	Delete(ctx context.Context, key string) error
}

// ---------------------------------------------------------------------------- 本地实现

// Local 把对象存到本地目录，并把 PUT 地址指回 api 的临时直传路由。
// 只用于 dev/test：它让"直传 → 校验 → 入账"整条链路在本地也能真跑。
type Local struct {
	root    string
	baseURL string
	secret  []byte

	mu    sync.Mutex
	multi map[string]*localMultipart
}

type localMultipart struct {
	Key   string
	Parts map[int]string // n -> 已完成分片文件名
}

// NewLocal 构造本地对象存储；baseURL 是 api 对外的地址（用于拼预签名 URL）。
func NewLocal(root, baseURL string, secret []byte) (*Local, error) {
	if root == "" {
		return nil, errors.New("本地对象存储缺少根目录")
	}
	if len(secret) == 0 {
		return nil, errors.New("本地对象存储缺少签名密钥")
	}
	if err := os.MkdirAll(root, 0o700); err != nil {
		return nil, fmt.Errorf("创建对象目录 %s 失败: %w", root, err)
	}
	return &Local{root: root, baseURL: strings.TrimRight(baseURL, "/"), secret: secret,
		multi: make(map[string]*localMultipart)}, nil
}

// SetBaseURL 在测试里用于"先起 server 再定地址"：预签名 URL 的 host 必须指向真实监听地址。
func (l *Local) SetBaseURL(u string) { l.baseURL = strings.TrimRight(u, "/") }

// PresignPut 实现 Store。
func (l *Local) PresignPut(_ context.Context, key string, ttl time.Duration) (string, error) {
	return l.signURL(http.MethodPut, key, 0, ttl)
}

// PresignGet 实现 Store。
func (l *Local) PresignGet(_ context.Context, key string, ttl time.Duration) (string, error) {
	return l.signURL(http.MethodGet, key, 0, ttl)
}

// NewMultipart 实现 Store。
func (l *Local) NewMultipart(_ context.Context, key string) (string, error) {
	id := randomID()
	l.mu.Lock()
	l.multi[id] = &localMultipart{Key: key, Parts: make(map[int]string)}
	l.mu.Unlock()
	return id, nil
}

// PresignPart 实现 Store。
func (l *Local) PresignPart(_ context.Context, key, uploadID string, n int, ttl time.Duration) (string, error) {
	l.mu.Lock()
	m, ok := l.multi[uploadID]
	l.mu.Unlock()
	if !ok || m.Key != key {
		return "", ErrNotFound
	}
	return l.signURL(http.MethodPut, key, n, ttl)
}

// CompleteMultipart 实现 Store：按分片号顺序拼接成最终对象，并计算整对象 SHA-256。
func (l *Local) CompleteMultipart(_ context.Context, key, uploadID string, parts []Part) error {
	l.mu.Lock()
	m, ok := l.multi[uploadID]
	l.mu.Unlock()
	if !ok || m.Key != key {
		return ErrNotFound
	}
	sorted := append([]Part(nil), parts...)
	sort.Slice(sorted, func(i, j int) bool { return sorted[i].N < sorted[j].N })
	if len(sorted) == 0 {
		return errors.New("分片列表为空")
	}

	final, err := l.pathOf(key)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(final), 0o700); err != nil {
		return err
	}
	out, err := os.OpenFile(final, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	defer out.Close()

	for i, p := range sorted {
		if p.N != i+1 {
			return fmt.Errorf("分片号不连续：期望 %d，实际 %d", i+1, p.N)
		}
		partPath := final + ".part." + strconv.Itoa(p.N)
		in, err := os.Open(partPath)
		if err != nil {
			return fmt.Errorf("缺少分片 %d: %w", p.N, err)
		}
		if _, err := io.Copy(out, in); err != nil {
			in.Close()
			return err
		}
		in.Close()
	}
	if err := out.Close(); err != nil {
		return err
	}
	for _, p := range sorted {
		_ = os.Remove(final + ".part." + strconv.Itoa(p.N))
	}
	l.mu.Lock()
	delete(l.multi, uploadID)
	l.mu.Unlock()
	return nil
}

// AbortMultipart 实现 Store。
func (l *Local) AbortMultipart(_ context.Context, key, uploadID string) error {
	l.mu.Lock()
	_, ok := l.multi[uploadID]
	delete(l.multi, uploadID)
	l.mu.Unlock()
	if !ok {
		return nil
	}
	final, err := l.pathOf(key)
	if err != nil {
		return err
	}
	matches, _ := filepath.Glob(final + ".part.*")
	for _, f := range matches {
		_ = os.Remove(f)
	}
	return nil
}

// Stat 实现 Store。
func (l *Local) Stat(_ context.Context, key string) (ObjectInfo, error) {
	p, err := l.pathOf(key)
	if err != nil {
		return ObjectInfo{}, err
	}
	f, err := os.Open(p)
	if err != nil {
		if os.IsNotExist(err) {
			return ObjectInfo{}, ErrNotFound
		}
		return ObjectInfo{}, err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return ObjectInfo{}, err
	}
	return ObjectInfo{Size: n, SHA256: h.Sum(nil)}, nil
}

// Delete 实现 Store。
func (l *Local) Delete(_ context.Context, key string) error {
	p, err := l.pathOf(key)
	if err != nil {
		return err
	}
	if err := os.Remove(p); err != nil && !os.IsNotExist(err) {
		return err
	}
	return nil
}

// pathOf 把对象 key 映射到本地路径，并拒绝任何越界路径。
func (l *Local) pathOf(key string) (string, error) {
	if key == "" || strings.Contains(key, "..") || strings.HasPrefix(key, "/") {
		return "", fmt.Errorf("非法对象 key: %q", key)
	}
	return filepath.Join(l.root, filepath.FromSlash(key)), nil
}

func (l *Local) signURL(method, key string, part int, ttl time.Duration) (string, error) {
	if _, err := l.pathOf(key); err != nil {
		return "", err
	}
	exp := time.Now().Add(ttl).Unix()
	sig := l.sign(method, key, exp, part)
	u := fmt.Sprintf("%s/v1/_dev/objects/%s?exp=%d&sig=%s", l.baseURL, escapeKey(key), exp, sig)
	if part > 0 {
		u += "&part=" + strconv.Itoa(part)
	}
	return u, nil
}

func (l *Local) sign(method, key string, exp int64, part int) string {
	m := hmac.New(sha256.New, l.secret)
	fmt.Fprintf(m, "%s\n%s\n%d\n%d", method, key, exp, part)
	return hex.EncodeToString(m.Sum(nil))
}

// Verify 校验一次直传/下载请求的签名（方法绑定，PUT 地址不能拿去 GET）。
func (l *Local) Verify(method, key string, exp int64, part int, sig string) bool {
	if time.Now().Unix() > exp {
		return false
	}
	want := l.sign(method, key, exp, part)
	return hmac.Equal([]byte(want), []byte(sig))
}

// HandlePut 处理一次直传 PUT（单 PUT 或某一片）。
// 返回对象大小与 etag（形如 S3 的带引号 MD5）。
func (l *Local) HandlePut(key string, part int, body io.Reader) (int64, string, error) {
	p, err := l.pathOf(key)
	if err != nil {
		return 0, "", err
	}
	if part > 0 {
		p = p + ".part." + strconv.Itoa(part)
	}
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		return 0, "", err
	}
	tmp := p + ".tmp"
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return 0, "", err
	}
	h := md5.New()
	n, err := io.Copy(io.MultiWriter(f, h), body)
	cerr := f.Close()
	if err != nil {
		_ = os.Remove(tmp)
		return 0, "", err
	}
	if cerr != nil {
		_ = os.Remove(tmp)
		return 0, "", cerr
	}
	if err := os.Rename(tmp, p); err != nil {
		return 0, "", err
	}
	etag := `"` + hex.EncodeToString(h.Sum(nil)) + `"`
	if part > 0 {
		l.mu.Lock()
		for _, m := range l.multi {
			if m.Key == key {
				m.Parts[part] = p
			}
		}
		l.mu.Unlock()
	}
	return n, etag, nil
}

// ReadObject 供 dev 直读路由使用。
func (l *Local) ReadObject(key string) (io.ReadSeeker, int64, error) {
	p, err := l.pathOf(key)
	if err != nil {
		return nil, 0, err
	}
	f, err := os.Open(p)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, 0, ErrNotFound
		}
		return nil, 0, err
	}
	st, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, 0, err
	}
	return f, st.Size(), nil
}

// PartsJSON 把"已收到哪些分片"序列化，便于客户端续传时对账。
func (l *Local) PartsJSON(uploadID string) ([]byte, bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	m, ok := l.multi[uploadID]
	if !ok {
		return nil, false
	}
	ns := make([]int, 0, len(m.Parts))
	for n := range m.Parts {
		ns = append(ns, n)
	}
	sort.Ints(ns)
	b, _ := json.Marshal(ns)
	return b, true
}

// randomID 生成 16 字符资源 ID（与 §7.1 同一规则）。
func randomID() string {
	raw := make([]byte, 10)
	if _, err := rand.Read(raw); err != nil {
		panic(err) // crypto/rand 失败属于环境级故障，没有可继续的语义
	}
	id, err := contract.EncodeID(raw)
	if err != nil {
		panic(err)
	}
	return id
}

func escapeKey(key string) string {
	segs := strings.Split(key, "/")
	for i, s := range segs {
		segs[i] = url.PathEscape(s)
	}
	return strings.Join(segs, "/")
}
