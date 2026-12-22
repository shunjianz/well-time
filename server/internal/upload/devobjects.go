// 本地对象存储的直传路由（仅 dev/test）。
//
// 它让"预签名 → 客户端 PUT → 服务端 HEAD/校验"这条链路在本地也能真跑：
// 地址由 Local 用 HMAC 签出，这里只做验签 + 落盘/读盘，任何非法签名立即 403。
package upload

import (
	"errors"
	"io"
	"net/http"
	"strconv"
	"time"

	"github.com/go-chi/chi/v5"

	"github.com/well-time/well-time/server/internal/platform/objectstore"
)

// DevObjects 是本地直传端点。
type DevObjects struct {
	store *objectstore.Local
}

// NewDevObjects 构造本地直传端点。
func NewDevObjects(s *objectstore.Local) *DevObjects { return &DevObjects{store: s} }

// Routes 注册直传路由（挂在 /v1 下，与真实业务同源，便于客户端一套代码）。
func (d *DevObjects) Routes(r chi.Router) {
	r.Put("/_dev/objects/*", d.put)
	r.Get("/_dev/objects/*", d.get)
}

func (d *DevObjects) put(w http.ResponseWriter, r *http.Request) {
	key := chi.URLParam(r, "*")
	exp, sig, part, ok := d.parse(r)
	if !ok || !d.store.Verify(r.Method, key, exp, part, sig) {
		http.Error(w, "签名无效或已过期", http.StatusForbidden)
		return
	}
	size, etag, err := d.store.HandlePut(key, part, r.Body)
	if err != nil {
		http.Error(w, "写入失败", http.StatusInternalServerError)
		return
	}
	w.Header().Set("ETag", etag)
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte(strconv.FormatInt(size, 10)))
}

func (d *DevObjects) get(w http.ResponseWriter, r *http.Request) {
	key := chi.URLParam(r, "*")
	exp, sig, part, ok := d.parse(r)
	if !ok || !d.store.Verify(r.Method, key, exp, part, sig) {
		http.Error(w, "签名无效或已过期", http.StatusForbidden)
		return
	}
	body, size, err := d.store.ReadObject(key)
	if err != nil {
		if errors.Is(err, objectstore.ErrNotFound) {
			http.NotFound(w, r)
			return
		}
		http.Error(w, "读取失败", http.StatusInternalServerError)
		return
	}
	if closer, ok := body.(io.Closer); ok {
		defer closer.Close()
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Cache-Control", "private, max-age=300")
	http.ServeContent(w, r, "", time.Time{}, body)
	_ = size
}

func (d *DevObjects) parse(r *http.Request) (exp int64, sig string, part int, ok bool) {
	q := r.URL.Query()
	expRaw := q.Get("exp")
	sig = q.Get("sig")
	if expRaw == "" || sig == "" {
		return 0, "", 0, false
	}
	exp, err := strconv.ParseInt(expRaw, 10, 64)
	if err != nil {
		return 0, "", 0, false
	}
	if p := q.Get("part"); p != "" {
		part, err = strconv.Atoi(p)
		if err != nil || part < 0 {
			return 0, "", 0, false
		}
	}
	return exp, sig, part, true
}
