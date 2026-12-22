package auth

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"time"
)

func base64RawURL(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

// ErrWechatNotConfigured 表示没有配置微信开放平台凭据（该登录方式不可用）。
var ErrWechatNotConfigured = errors.New("微信登录未配置")

// ErrWechatCodeInvalid 表示授权码无效/已使用/已过期。
var ErrWechatCodeInvalid = errors.New("微信授权码无效")

// WechatIdentity 是 code 换来的身份标识（不取昵称、头像）。
type WechatIdentity struct {
	AppID   string
	OpenID  string
	UnionID string
}

// WechatProvider 把微信授权码换成身份。
type WechatProvider interface {
	Exchange(ctx context.Context, code string) (WechatIdentity, error)
}

// Wechat 是开放平台 sns/oauth2 的实现。
type Wechat struct {
	AppID    string
	Secret   string
	Endpoint string // 默认 https://api.weixin.qq.com
	Client   *http.Client
}

// NewWechat 构造微信 provider；凭据为空时返回 nil，表示该登录方式不可用。
func NewWechat(appID, secret string) *Wechat {
	if appID == "" || secret == "" {
		return nil
	}
	return &Wechat{
		AppID:    appID,
		Secret:   secret,
		Endpoint: "https://api.weixin.qq.com",
		Client:   &http.Client{Timeout: 5 * time.Second},
	}
}

type wechatTokenResponse struct {
	AccessToken string `json:"access_token"`
	OpenID      string `json:"openid"`
	UnionID     string `json:"unionid"`
	ErrCode     int    `json:"errcode"`
	ErrMsg      string `json:"errmsg"`
}

// Exchange 实现 WechatProvider。
func (w *Wechat) Exchange(ctx context.Context, code string) (WechatIdentity, error) {
	if w == nil {
		return WechatIdentity{}, ErrWechatNotConfigured
	}
	q := url.Values{}
	q.Set("appid", w.AppID)
	q.Set("secret", w.Secret)
	q.Set("code", code)
	q.Set("grant_type", "authorization_code")

	req, err := http.NewRequestWithContext(ctx, http.MethodGet,
		w.Endpoint+"/sns/oauth2/access_token?"+q.Encode(), nil)
	if err != nil {
		return WechatIdentity{}, fmt.Errorf("构造微信请求: %w", err)
	}
	resp, err := w.Client.Do(req)
	if err != nil {
		return WechatIdentity{}, fmt.Errorf("请求微信接口: %w", err)
	}
	defer resp.Body.Close()

	var body wechatTokenResponse
	if err := json.NewDecoder(resp.Body).Decode(&body); err != nil {
		return WechatIdentity{}, fmt.Errorf("解析微信响应: %w", err)
	}
	if body.ErrCode != 0 || body.OpenID == "" {
		return WechatIdentity{}, fmt.Errorf("%w (errcode=%d)", ErrWechatCodeInvalid, body.ErrCode)
	}
	return WechatIdentity{AppID: w.AppID, OpenID: body.OpenID, UnionID: body.UnionID}, nil
}
