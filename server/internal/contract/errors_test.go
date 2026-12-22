package contract

import "testing"

// TestErrorCatalog_MatchesSpec 把 §7.5 表格逐行钉在测试里：码、HTTP、retryable 任一改动都会红。
func TestErrorCatalog_MatchesSpec(t *testing.T) {
	// 直接抄自 ARCHITECTURE v2.1 §7.5。
	want := []struct {
		code      ErrorCode
		status    int
		retryable bool
	}{
		{"AUTH_INVALID", 401, false},
		{"DEVICE_REVOKED", 401, false},
		{"SMS_CODE_INVALID", 422, false},
		{"SMS_CODE_EXPIRED", 410, true},
		{"SMS_RATE_LIMITED", 429, true},
		{"WECHAT_CODE_INVALID", 422, false},
		{"IDENTITY_ALREADY_BOUND", 409, false},
		{"LAST_IDENTITY", 403, false},
		{"REGISTER_TOKEN_INVALID", 401, false},
		{"MK_ENVELOPE_MISSING", 409, false},
		{"RATE_LIMITED", 429, true},
		{"STORAGE_KEY_FORBIDDEN", 403, false},
		{"SHARE_ITEM_NOT_IN_ALBUM", 403, false},
		{"HASH_ALG_UNSUPPORTED", 400, false},
		{"QUOTA_EXCEEDED", 402, false},
		{"VERSION_UNSUPPORTED", 426, false},
		{"UPLOAD_EXPIRED", 410, true},
		{"CHECKSUM_MISMATCH", 409, true},
		{"ASSET_CONFLICT", 409, true},
		{"PRECONDITION_FAILED", 412, false},
		{"INTERNAL", 500, true},
		{"ALBUM_EPOCH_CONFLICT", 409, true},
		{"ALBUM_EPOCH_STALE", 409, true},
		{"ALBUM_KEY_PENDING", 409, true},
		{"ALBUM_FORBIDDEN", 403, false},
		{"ALBUM_FROZEN", 423, false},
		{"ALBUM_MEMBER_LIMIT", 409, false},
		{"ALBUM_INVITEE_NOT_FOUND", 404, false},
		{"STORY_FORBIDDEN", 403, false},
		{"STORY_NOT_IN_ALBUM", 409, false},
		{"ALBUM_ITEM_LIMIT", 409, false},
		{"ALBUM_ITEM_FORBIDDEN", 403, false},
		{"ASSET_NOT_IN_LIBRARY", 403, false},
		{"ASSET_DELETE_CONFIRM_REQUIRED", 412, false},
		{"ALBUM_PASSWORD_REQUIRED", 401, false},
		{"ALBUM_PASSWORD_WRONG", 422, false},
		{"ALBUM_PASSWORD_LOCKED", 429, true},
		{"ALBUM_ROLE_INSUFFICIENT", 403, false},
		{"SHARE_LINK_LIMIT", 409, false},
		{"SHARE_LINK_NOT_FOUND", 404, false},
		{"SHARE_LINK_PASSWORD_REQUIRED", 401, false},
		{"SHARE_LINK_THROTTLED", 429, true},
	}

	all := All()
	if len(all) != len(want) {
		t.Fatalf("错误码数量 = %d, want %d", len(all), len(want))
	}
	for i, w := range want {
		got := all[i]
		if got.Code != w.code {
			t.Errorf("第 %d 行 code = %q, want %q", i+1, got.Code, w.code)
			continue
		}
		if got.HTTPStatus != w.status {
			t.Errorf("%s HTTP = %d, want %d", got.Code, got.HTTPStatus, w.status)
		}
		if got.Retryable != w.retryable {
			t.Errorf("%s retryable = %v, want %v", got.Code, got.Retryable, w.retryable)
		}
	}
}

func TestErrorCatalog_UniqueAndLookup(t *testing.T) {
	seen := make(map[ErrorCode]struct{})
	for _, def := range All() {
		if _, dup := seen[def.Code]; dup {
			t.Fatalf("重复错误码: %s", def.Code)
		}
		seen[def.Code] = struct{}{}
		if def.Message == "" {
			t.Errorf("%s 缺少 message", def.Code)
		}
		if def.HTTPStatus < 400 || def.HTTPStatus > 599 {
			t.Errorf("%s 的 HTTP 状态非法: %d", def.Code, def.HTTPStatus)
		}
		for _, r := range def.Code {
			if !(r >= 'A' && r <= 'Z') && !(r >= '0' && r <= '9') && r != '_' {
				t.Errorf("%s 不是 UPPER_SNAKE 形式", def.Code)
				break
			}
		}
		got, ok := Lookup(def.Code)
		if !ok || got.Code != def.Code {
			t.Errorf("Lookup(%s) 失败", def.Code)
		}
	}
	if _, ok := Lookup("NOT_A_REAL_CODE"); ok {
		t.Error("未登记的错误码不应被查到")
	}
}

// TestErrorCatalog_ClientOnly 只有密码错误类由客户端本地判定（§7.5 末段）。
func TestErrorCatalog_ClientOnly(t *testing.T) {
	for _, def := range All() {
		wantClientOnly := def.Code == CodeAlbumPasswordWrong
		if def.ClientOnly != wantClientOnly {
			t.Errorf("%s ClientOnly = %v, want %v", def.Code, def.ClientOnly, wantClientOnly)
		}
	}
}
