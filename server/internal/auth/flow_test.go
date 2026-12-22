package auth_test

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"github.com/go-chi/chi/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/well-time/well-time/server/db/dbtest"
	"github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/auth"
	"github.com/well-time/well-time/server/internal/contract"
	"github.com/well-time/well-time/server/internal/keys"
	"github.com/well-time/well-time/server/internal/platform/kms"
	"github.com/well-time/well-time/server/internal/platform/ratelimit"
)

const testCode = "135790"

// clock 是可推进的假时钟：短信冷却等时间逻辑不靠 sleep。
type clock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *clock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *clock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = c.t.Add(d)
}

// captureSender 记录下发的验证码，供测试断言（生产用真实短信通道）。
type captureSender struct {
	mu    sync.Mutex
	last  string
	phone string
	sends int
}

func (c *captureSender) Send(_ context.Context, phone, code string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.phone, c.last = phone, code
	c.sends++
	return nil
}

// fakeWechat 模拟微信授权码交换。
type fakeWechat struct {
	identity auth.WechatIdentity
	err      error
}

func (f fakeWechat) Exchange(context.Context, string) (auth.WechatIdentity, error) {
	return f.identity, f.err
}

type fixture struct {
	svc    *auth.Service
	q      *dbgen.Queries
	pool   *pgxpool.Pool
	router http.Handler
	sender *captureSender
	clock  *clock
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	pool, q := dbtest.New(t)
	clk := &clock{t: time.Now()}
	sender := &captureSender{}

	seed := bytes.Repeat([]byte{0x11}, 32)
	tokens, err := auth.NewTokenIssuer(seed, 15*time.Minute)
	if err != nil {
		t.Fatalf("签发器构造失败: %v", err)
	}
	cipher, err := kms.NewLocal(bytes.Repeat([]byte{0x22}, 32))
	if err != nil {
		t.Fatalf("KMS 构造失败: %v", err)
	}
	svc, err := auth.NewService(auth.Deps{
		Pool:            pool,
		Queries:         q,
		Limiter:         ratelimit.NewMemory(),
		Tokens:          tokens,
		Sender:          sender,
		Wechat:          fakeWechat{identity: auth.WechatIdentity{AppID: "wx-test", OpenID: "openid-1", UnionID: "union-1"}},
		PhoneCipher:     cipher,
		PhoneKey:        bytes.Repeat([]byte{0x33}, 32),
		IPPepper:        bytes.Repeat([]byte{0x44}, 32),
		RefreshTTL:      30 * 24 * time.Hour,
		DevSMSFixedCode: testCode,
		Now:             clk.Now,
	})
	if err != nil {
		t.Fatalf("auth 服务构造失败: %v", err)
	}

	r := chi.NewRouter()
	r.Route("/v1", func(sub chi.Router) {
		auth.NewHTTP(svc).Routes(sub)
		keys.NewHTTP(keys.NewService(q), svc.RequireUser).Routes(sub)
	})
	return &fixture{svc: svc, q: q, pool: pool, router: r, sender: sender, clock: clk}
}

// do 发一个 JSON 请求并返回状态码与解析后的响应体。
func (f *fixture) do(t *testing.T, method, path, bearer string, body any) (int, map[string]any) {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("编码请求失败: %v", err)
		}
	}
	req := httptest.NewRequest(method, path, &buf)
	req.Header.Set("Content-Type", "application/json")
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	rec := httptest.NewRecorder()
	f.router.ServeHTTP(rec, req)

	var out map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
		t.Fatalf("解析响应失败: %v，原文 %s", err, rec.Body.String())
	}
	return rec.Code, out
}

func data[T any](t *testing.T, body map[string]any) T {
	t.Helper()
	raw, err := json.Marshal(body["data"])
	if err != nil {
		t.Fatalf("取 data 失败: %v", err)
	}
	var out T
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatalf("解析 data 失败: %v", err)
	}
	return out
}

func errorCode(t *testing.T, body map[string]any) string {
	t.Helper()
	errObj, ok := body["error"].(map[string]any)
	if !ok {
		t.Fatalf("响应不是错误外壳: %v", body)
	}
	code, _ := errObj["code"].(string)
	return code
}

type loginDTO struct {
	Registered             bool   `json:"registered"`
	AccessToken            string `json:"accessToken"`
	RefreshToken           string `json:"refreshToken"`
	RegisterToken          string `json:"registerToken"`
	RegisterTokenExpiresAt string `json:"registerTokenExpiresAt"`
	MaskedPhone            string `json:"maskedPhone"`
}

func (f *fixture) sendAndVerify(t *testing.T, phone, deviceID string) loginDTO {
	t.Helper()
	code, body := f.do(t, http.MethodPost, "/v1/auth/sms:send", "", map[string]any{"phone": phone})
	if code != http.StatusOK {
		t.Fatalf("sms:send 状态 = %d, body=%v", code, body)
	}
	wantMasked := phone[:3] + "****" + phone[7:]
	if got := data[struct {
		MaskedPhone string `json:"maskedPhone"`
	}](t, body).MaskedPhone; got != wantMasked {
		t.Errorf("脱敏号码 = %q, want %q", got, wantMasked)
	}

	f.clock.Advance(61 * time.Second)
	code, body = f.do(t, http.MethodPost, "/v1/auth/sms:verify", "", map[string]any{
		"phone": phone, "code": testCode,
		"device": map[string]any{"id": deviceID, "name": "iPhone 15", "platform": "ios"},
	})
	if code != http.StatusOK {
		t.Fatalf("sms:verify 状态 = %d, body=%v", code, body)
	}
	return data[loginDTO](t, body)
}

// testDeviceID 生成稳定的设备 ID（同一测试内多次登录复用同一台设备）。
func testDeviceID(t *testing.T) string {
	t.Helper()
	id, err := contract.GenerateID()
	if err != nil {
		t.Fatalf("生成设备 ID 失败: %v", err)
	}
	return id
}

func registerBody(userID, libraryID, deviceID string) map[string]any {
	return map[string]any{
		"userId": userID,
		"keys": map[string]any{
			"mkSalt":             base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0xA1}, 32)),
			"argon2Params":       map[string]any{"alg": "argon2id", "m": 131072, "t": 4, "p": 1},
			"mkEnvelopeRecovery": base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0xB2}, 48)),
			"ukPub":              base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0xC3}, 32)),
			"ukPrivWrapped":      base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0xD4}, 48)),
		},
		"library": map[string]any{
			"id":         libraryID,
			"lkWrapped":  base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0xE5}, 48)),
			"alg":        "xchacha20p1305-1",
			"keyVersion": 1,
		},
		"device": map[string]any{"id": deviceID, "name": "iPhone 15", "platform": "ios"},
	}
}

// TestFlow_SMSToRegisterToKeys 覆盖 §7.3 #1/#2/#5/#6/#7 的主链。
func TestFlow_SMSToRegisterToKeys(t *testing.T) {
	f := newFixture(t)
	phone := "13800138000"
	deviceID := testDeviceID(t)

	// 1) 发码 → 校验：未注册，只拿到注册票据
	first := f.sendAndVerify(t, phone, deviceID)
	if first.Registered || first.RegisterToken == "" || first.AccessToken != "" {
		t.Fatalf("未注册号码应只返回注册票据，实际 %+v", first)
	}

	// 2) 完成初始化
	userID, libraryID := testDeviceID(t), testDeviceID(t)
	code, body := f.do(t, http.MethodPost, "/v1/auth/register:complete", first.RegisterToken,
		registerBody(userID, libraryID, deviceID))
	if code != http.StatusOK {
		t.Fatalf("register:complete 状态 = %d, body=%v", code, body)
	}
	reg := data[loginDTO](t, body)
	if reg.AccessToken == "" || reg.RefreshToken == "" {
		t.Fatalf("注册完成应返回令牌，实际 %+v", reg)
	}

	// 3) keys/me：信封原样返回，且不含任何明文/可解材料
	code, body = f.do(t, http.MethodGet, "/v1/keys/me", reg.AccessToken, nil)
	if code != http.StatusOK {
		t.Fatalf("keys/me 状态 = %d, body=%v", code, body)
	}
	me := data[struct {
		UserID             string `json:"userId"`
		MKEnvelopeRecovery string `json:"mkEnvelopeRecovery"`
		UKPub              string `json:"ukPub"`
		RecoveryKdf        struct {
			Salt   string          `json:"salt"`
			Params json.RawMessage `json:"params"`
		} `json:"recoveryKdf"`
		Devices []struct {
			ID       string `json:"id"`
			Platform string `json:"platform"`
		} `json:"devices"`
	}](t, body)
	if me.UserID != userID {
		t.Errorf("userId = %q, want %q", me.UserID, userID)
	}
	if me.MKEnvelopeRecovery != base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0xB2}, 48)) {
		t.Error("mkEnvelopeRecovery 未原样返回")
	}
	if me.UKPub != base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0xC3}, 32)) {
		t.Error("ukPub 未原样返回")
	}
	if me.RecoveryKdf.Salt == "" || len(me.RecoveryKdf.Params) == 0 {
		t.Error("recoveryKdf 参数缺失")
	}
	if len(me.Devices) != 1 || me.Devices[0].ID != deviceID {
		t.Errorf("设备列表不符: %+v", me.Devices)
	}

	// 4) 同一号码再次登录：走已注册分支
	second := f.sendAndVerify(t, phone, deviceID)
	if !second.Registered || second.AccessToken == "" || second.RegisterToken != "" {
		t.Fatalf("已注册号码应直接返回令牌，实际 %+v", second)
	}

	// 5) 刷新令牌轮换：旧刷新令牌立即失效
	code, body = f.do(t, http.MethodPost, "/v1/auth/refresh", "", map[string]any{"refreshToken": second.RefreshToken})
	if code != http.StatusOK {
		t.Fatalf("refresh 状态 = %d, body=%v", code, body)
	}
	rotated := data[loginDTO](t, body)
	if rotated.RefreshToken == second.RefreshToken || rotated.AccessToken == "" {
		t.Fatal("刷新后应换发新令牌")
	}
	code, body = f.do(t, http.MethodPost, "/v1/auth/refresh", "", map[string]any{"refreshToken": second.RefreshToken})
	if code != http.StatusUnauthorized || errorCode(t, body) != "AUTH_INVALID" {
		t.Fatalf("旧刷新令牌应失效，实际 %d/%v", code, body)
	}

	// 6) 吊销设备：该设备的 access token 与刷新令牌都立即失效
	code, body = f.do(t, http.MethodPost, "/v1/devices/"+deviceID+"/revoke", rotated.AccessToken, nil)
	if code != http.StatusOK {
		t.Fatalf("吊销设备状态 = %d, body=%v", code, body)
	}
	code, body = f.do(t, http.MethodGet, "/v1/keys/me", rotated.AccessToken, nil)
	if code != http.StatusUnauthorized || errorCode(t, body) != "DEVICE_REVOKED" {
		t.Fatalf("吊销后应返回 DEVICE_REVOKED，实际 %d/%v", code, body)
	}
	code, body = f.do(t, http.MethodPost, "/v1/auth/refresh", "", map[string]any{"refreshToken": rotated.RefreshToken})
	if code != http.StatusUnauthorized || errorCode(t, body) != "DEVICE_REVOKED" {
		t.Fatalf("吊销后刷新应返回 DEVICE_REVOKED，实际 %d/%v", code, body)
	}
}

// TestFlow_SMSCooldown 单号 60s 冷却（§6.5.5）。
func TestFlow_SMSCooldown(t *testing.T) {
	f := newFixture(t)
	code, body := f.do(t, http.MethodPost, "/v1/auth/sms:send", "", map[string]any{"phone": "13900139000"})
	if code != http.StatusOK {
		t.Fatalf("第一次发码应成功，实际 %d/%v", code, body)
	}
	code, body = f.do(t, http.MethodPost, "/v1/auth/sms:send", "", map[string]any{"phone": "13900139000"})
	if code != http.StatusTooManyRequests || errorCode(t, body) != "SMS_RATE_LIMITED" {
		t.Fatalf("60s 内重发应被限流，实际 %d/%v", code, body)
	}
	details, _ := body["error"].(map[string]any)["details"].(map[string]any)
	if details == nil || details["retryAfterSeconds"] == nil {
		t.Errorf("限流应带 retryAfterSeconds，实际 %v", body)
	}

	f.clock.Advance(61 * time.Second)
	code, body = f.do(t, http.MethodPost, "/v1/auth/sms:send", "", map[string]any{"phone": "13900139000"})
	if code != http.StatusOK {
		t.Fatalf("冷却后应可重发，实际 %d/%v", code, body)
	}
}

// TestFlow_SMSAttemptLimit 同一验证码最多 5 次尝试，超限作废（§6.5.5）。
func TestFlow_SMSAttemptLimit(t *testing.T) {
	f := newFixture(t)
	phone := "13700137000"
	if code, body := f.do(t, http.MethodPost, "/v1/auth/sms:send", "", map[string]any{"phone": phone}); code != http.StatusOK {
		t.Fatalf("发码失败: %d/%v", code, body)
	}
	device := testDeviceID(t)
	for i := 0; i < 5; i++ {
		code, body := f.do(t, http.MethodPost, "/v1/auth/sms:verify", "", map[string]any{
			"phone": phone, "code": "000000",
			"device": map[string]any{"id": device, "name": "Pixel", "platform": "android"},
		})
		if code != http.StatusUnprocessableEntity || errorCode(t, body) != "SMS_CODE_INVALID" {
			t.Fatalf("第 %d 次错误验证码应返回 SMS_CODE_INVALID，实际 %d/%v", i+1, code, body)
		}
	}
	// 第 6 次即使输入正确验证码也应作废
	code, body := f.do(t, http.MethodPost, "/v1/auth/sms:verify", "", map[string]any{
		"phone": phone, "code": testCode,
		"device": map[string]any{"id": device, "name": "Pixel", "platform": "android"},
	})
	if code != http.StatusUnprocessableEntity || errorCode(t, body) != "SMS_CODE_INVALID" {
		t.Fatalf("超限后正确验证码也应作废，实际 %d/%v", code, body)
	}
}

// TestFlow_RegisterRejectsBadShape 结构不合法时拒绝，且不留下半成品账号。
func TestFlow_RegisterRejectsBadShape(t *testing.T) {
	f := newFixture(t)
	first := f.sendAndVerify(t, "13600136000", testDeviceID(t))

	body := registerBody(testDeviceID(t), testDeviceID(t), testDeviceID(t))
	keysPart := body["keys"].(map[string]any)
	keysPart["mkEnvelopeRecovery"] = base64.StdEncoding.EncodeToString([]byte("too-short"))

	code, resp := f.do(t, http.MethodPost, "/v1/auth/register:complete", first.RegisterToken, body)
	if code != http.StatusPreconditionFailed || errorCode(t, resp) != "PRECONDITION_FAILED" {
		t.Fatalf("非法信封应被拒绝，实际 %d/%v", code, resp)
	}
	var users int
	if err := f.pool.QueryRow(context.Background(), `SELECT count(*) FROM users`).Scan(&users); err != nil {
		t.Fatalf("统计账号失败: %v", err)
	}
	if users != 0 {
		t.Errorf("失败请求不应留下账号，实际 %d 个", users)
	}
}

// TestFlow_RegisterRequiresRegisterToken 用户令牌不能用来完成初始化（作用域隔离）。
func TestFlow_RegisterRequiresRegisterToken(t *testing.T) {
	f := newFixture(t)
	first := f.sendAndVerify(t, "13500135000", testDeviceID(t))
	userID, libraryID, deviceID := testDeviceID(t), testDeviceID(t), testDeviceID(t)
	code, resp := f.do(t, http.MethodPost, "/v1/auth/register:complete", first.RegisterToken, registerBody(userID, libraryID, deviceID))
	if code != http.StatusOK {
		t.Fatalf("注册失败: %d/%v", code, resp)
	}
	access := data[loginDTO](t, resp).AccessToken

	code, resp = f.do(t, http.MethodPost, "/v1/auth/register:complete", access,
		registerBody(testDeviceID(t), testDeviceID(t), testDeviceID(t)))
	if code != http.StatusUnauthorized || errorCode(t, resp) != "REGISTER_TOKEN_INVALID" {
		t.Fatalf("用户令牌不应能完成初始化，实际 %d/%v", code, resp)
	}
}

// TestFlow_WechatLogin 微信：首次返回注册票据，注册后再次交换直接登录。
func TestFlow_WechatLogin(t *testing.T) {
	f := newFixture(t)
	deviceID := testDeviceID(t)

	code, body := f.do(t, http.MethodPost, "/v1/auth/wechat:exchange", "", map[string]any{
		"code": "wx-code", "device": map[string]any{"id": deviceID, "name": "iPhone", "platform": "ios"},
	})
	if code != http.StatusOK {
		t.Fatalf("微信交换失败: %d/%v", code, body)
	}
	first := data[loginDTO](t, body)
	if first.Registered || first.RegisterToken == "" {
		t.Fatalf("未注册微信应返回注册票据，实际 %+v", first)
	}

	userID, libraryID := testDeviceID(t), testDeviceID(t)
	code, body = f.do(t, http.MethodPost, "/v1/auth/register:complete", first.RegisterToken, registerBody(userID, libraryID, deviceID))
	if code != http.StatusOK {
		t.Fatalf("微信注册失败: %d/%v", code, body)
	}

	code, body = f.do(t, http.MethodPost, "/v1/auth/wechat:exchange", "", map[string]any{
		"code": "wx-code", "device": map[string]any{"id": deviceID, "name": "iPhone", "platform": "ios"},
	})
	if code != http.StatusOK {
		t.Fatalf("二次微信登录失败: %d/%v", code, body)
	}
	if second := data[loginDTO](t, body); !second.Registered || second.AccessToken == "" {
		t.Fatalf("已注册微信应直接登录，实际 %+v", second)
	}
}

// TestFlow_DeviceIDOwnedByOthers 设备 ID 被别人占用时不得串号。
func TestFlow_DeviceIDOwnedByOthers(t *testing.T) {
	f := newFixture(t)
	// 账号 A 用设备 X 登录
	userA, libA, deviceX := testDeviceID(t), testDeviceID(t), testDeviceID(t)
	first := f.sendAndVerify(t, "13300133000", deviceX)
	if code, body := f.do(t, http.MethodPost, "/v1/auth/register:complete", first.RegisterToken,
		registerBody(userA, libA, deviceX)); code != http.StatusOK {
		t.Fatalf("账号 A 注册失败: %d/%v", code, body)
	}

	// 账号 B 试图复用同一设备 ID
	firstB := f.sendAndVerify(t, "13300133001", testDeviceID(t))
	body := registerBody(testDeviceID(t), testDeviceID(t), deviceX)
	code, resp := f.do(t, http.MethodPost, "/v1/auth/register:complete", firstB.RegisterToken, body)
	if code != http.StatusPreconditionFailed || errorCode(t, resp) != "PRECONDITION_FAILED" {
		t.Fatalf("复用他人设备 ID 应被拒绝，实际 %d/%v", code, resp)
	}
}

// TestFlow_AuthRequired 无令牌访问受保护接口一律 AUTH_INVALID。
func TestFlow_AuthRequired(t *testing.T) {
	f := newFixture(t)
	for _, tc := range []struct{ method, path string }{
		{http.MethodGet, "/v1/keys/me"},
		{http.MethodPost, "/v1/devices/" + fmt.Sprintf("%016d", 1) + "/revoke"},
	} {
		code, body := f.do(t, tc.method, tc.path, "", nil)
		if code != http.StatusUnauthorized || errorCode(t, body) != "AUTH_INVALID" {
			t.Errorf("%s %s 未鉴权应返回 AUTH_INVALID，实际 %d/%v", tc.method, tc.path, code, body)
		}
	}
	// 伪造令牌
	code, body := f.do(t, http.MethodGet, "/v1/keys/me", "not-a-jwt", nil)
	if code != http.StatusUnauthorized || errorCode(t, body) != "AUTH_INVALID" {
		t.Errorf("伪造令牌应返回 AUTH_INVALID，实际 %d/%v", code, body)
	}
}
