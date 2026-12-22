package contract

// 错误码唯一来源：ARCHITECTURE §7.5。
// 与 §7.5 表格逐行对应（顺序一致），HTTP 状态与 retryable 不得在本文件之外另行定义。
// 客户端本地判定的错误（`ALBUM_PASSWORD_WRONG`）一并登记，便于双端共用同一份清单，
// 但标记 ClientOnly，服务端不会下发。

// ErrorCode 是稳定的机器可读错误码（界面文案由客户端按码映射）。
type ErrorCode string

// ErrorDef 是错误码的契约定义。
type ErrorDef struct {
	Code       ErrorCode
	HTTPStatus int
	Retryable  bool
	// ClientOnly 为 true 表示该码只由客户端本地判定产生，服务端永远不会返回。
	ClientOnly bool
	// Message 是服务端日志与排障可读的简述，不含内部代号（R24），不作为界面文案来源。
	Message string
}

// 错误码常量（§7.5）。
const (
	CodeAuthInvalid                ErrorCode = "AUTH_INVALID"
	CodeDeviceRevoked              ErrorCode = "DEVICE_REVOKED"
	CodeSMSCodeInvalid             ErrorCode = "SMS_CODE_INVALID"
	CodeSMSCodeExpired             ErrorCode = "SMS_CODE_EXPIRED"
	CodeSMSRateLimited             ErrorCode = "SMS_RATE_LIMITED"
	CodeWechatCodeInvalid          ErrorCode = "WECHAT_CODE_INVALID"
	CodeIdentityAlreadyBound       ErrorCode = "IDENTITY_ALREADY_BOUND"
	CodeLastIdentity               ErrorCode = "LAST_IDENTITY"
	CodeRegisterTokenInvalid       ErrorCode = "REGISTER_TOKEN_INVALID"
	CodeMKEnvelopeMissing          ErrorCode = "MK_ENVELOPE_MISSING"
	CodeRateLimited                ErrorCode = "RATE_LIMITED"
	CodeStorageKeyForbidden        ErrorCode = "STORAGE_KEY_FORBIDDEN"
	CodeShareItemNotInAlbum        ErrorCode = "SHARE_ITEM_NOT_IN_ALBUM"
	CodeHashAlgUnsupported         ErrorCode = "HASH_ALG_UNSUPPORTED"
	CodeQuotaExceeded              ErrorCode = "QUOTA_EXCEEDED"
	CodeVersionUnsupported         ErrorCode = "VERSION_UNSUPPORTED"
	CodeUploadExpired              ErrorCode = "UPLOAD_EXPIRED"
	CodeChecksumMismatch           ErrorCode = "CHECKSUM_MISMATCH"
	CodeAssetConflict              ErrorCode = "ASSET_CONFLICT"
	CodePreconditionFailed         ErrorCode = "PRECONDITION_FAILED"
	CodeInternal                   ErrorCode = "INTERNAL"
	CodeAlbumEpochConflict         ErrorCode = "ALBUM_EPOCH_CONFLICT"
	CodeAlbumEpochStale            ErrorCode = "ALBUM_EPOCH_STALE"
	CodeAlbumKeyPending            ErrorCode = "ALBUM_KEY_PENDING"
	CodeAlbumForbidden             ErrorCode = "ALBUM_FORBIDDEN"
	CodeAlbumFrozen                ErrorCode = "ALBUM_FROZEN"
	CodeAlbumMemberLimit           ErrorCode = "ALBUM_MEMBER_LIMIT"
	CodeAlbumInviteeNotFound       ErrorCode = "ALBUM_INVITEE_NOT_FOUND"
	CodeStoryForbidden             ErrorCode = "STORY_FORBIDDEN"
	CodeStoryNotInAlbum            ErrorCode = "STORY_NOT_IN_ALBUM"
	CodeAlbumItemLimit             ErrorCode = "ALBUM_ITEM_LIMIT"
	CodeAlbumItemForbidden         ErrorCode = "ALBUM_ITEM_FORBIDDEN"
	CodeAssetNotInLibrary          ErrorCode = "ASSET_NOT_IN_LIBRARY"
	CodeAssetDeleteConfirmRequired ErrorCode = "ASSET_DELETE_CONFIRM_REQUIRED"
	CodeAlbumPasswordRequired      ErrorCode = "ALBUM_PASSWORD_REQUIRED"
	CodeAlbumPasswordWrong         ErrorCode = "ALBUM_PASSWORD_WRONG"
	CodeAlbumPasswordLocked        ErrorCode = "ALBUM_PASSWORD_LOCKED"
	CodeAlbumRoleInsufficient      ErrorCode = "ALBUM_ROLE_INSUFFICIENT"
	CodeShareLinkLimit             ErrorCode = "SHARE_LINK_LIMIT"
	CodeShareLinkNotFound          ErrorCode = "SHARE_LINK_NOT_FOUND"
	CodeShareLinkPasswordRequired  ErrorCode = "SHARE_LINK_PASSWORD_REQUIRED"
	CodeShareLinkThrottled         ErrorCode = "SHARE_LINK_THROTTLED"
)

// errorCatalog 与 §7.5 表格逐行对应，顺序即文档顺序。
var errorCatalog = []ErrorDef{
	{CodeAuthInvalid, 401, false, false, "凭证无效，请重新登录"},
	{CodeDeviceRevoked, 401, false, false, "设备已被吊销，请重新登录"},
	{CodeSMSCodeInvalid, 422, false, false, "验证码不正确"},
	{CodeSMSCodeExpired, 410, true, false, "验证码已过期，请重新获取"},
	{CodeSMSRateLimited, 429, true, false, "验证码请求过于频繁"},
	{CodeWechatCodeInvalid, 422, false, false, "微信授权已失效，请重新授权"},
	{CodeIdentityAlreadyBound, 409, false, false, "该身份已绑定到另一个账号"},
	{CodeLastIdentity, 403, false, false, "解绑后账号将没有任何登录方式"},
	{CodeRegisterTokenInvalid, 401, false, false, "初始化票据无效或已过期"},
	{CodeMKEnvelopeMissing, 409, false, false, "账号尚未完成初始化"},
	{CodeRateLimited, 429, true, false, "请求过于频繁，请稍后重试"},
	{CodeStorageKeyForbidden, 403, false, false, "对象密钥不属于调用者或本次上传会话"},
	{CodeShareItemNotInAlbum, 403, false, false, "分享快照包含不属于该相册的条目"},
	{CodeHashAlgUnsupported, 400, false, false, "内容哈希算法与库登记不一致"},
	{CodeQuotaExceeded, 402, false, false, "空间不足，已有照片不受影响"},
	{CodeVersionUnsupported, 426, false, false, "客户端版本过低，需要升级"},
	{CodeUploadExpired, 410, true, false, "上传目标已过期，请重新申请"},
	{CodeChecksumMismatch, 409, true, false, "密文校验不一致，需要重传"},
	{CodeAssetConflict, 409, true, false, "素材标识冲突，请重试"},
	{CodePreconditionFailed, 412, false, false, "当前状态不允许该操作"},
	{CodeInternal, 500, true, false, "服务暂时不可用"},
	{CodeAlbumEpochConflict, 409, true, false, "相册密钥版本已变化，请重新拉取状态"},
	{CodeAlbumEpochStale, 409, true, false, "相册密钥版本已过期，请重新封装"},
	{CodeAlbumKeyPending, 409, true, false, "相册密钥尚未就绪"},
	{CodeAlbumForbidden, 403, false, false, "没有该相册的访问权限"},
	{CodeAlbumFrozen, 423, false, false, "相册已被冻结"},
	{CodeAlbumMemberLimit, 409, false, false, "相册成员数量已达上限"},
	{CodeAlbumInviteeNotFound, 404, false, false, "这个手机号还没有注册娓娓时光"},
	{CodeStoryForbidden, 403, false, false, "没有该故事的编辑权限"},
	{CodeStoryNotInAlbum, 409, false, false, "故事不属于该相册"},
	{CodeAlbumItemLimit, 409, false, false, "相册条目数量已达上限"},
	{CodeAlbumItemForbidden, 403, false, false, "没有移出该条目的权限"},
	{CodeAssetNotInLibrary, 403, false, false, "素材不在你的云图库中"},
	{CodeAssetDeleteConfirmRequired, 412, false, false, "删除素材需要二次确认"},
	{CodeAlbumPasswordRequired, 401, false, false, "该相册需要访问密码"},
	{CodeAlbumPasswordWrong, 422, false, true, "相册密码不正确"}, // 仅客户端本地判定（AEAD 解封失败）
	{CodeAlbumPasswordLocked, 429, true, false, "密码信封领取过于频繁"},
	{CodeAlbumRoleInsufficient, 403, false, false, "需要可上传权限"},
	{CodeShareLinkLimit, 409, false, false, "该相册的分享链接数量已达上限"},
	{CodeShareLinkNotFound, 404, false, false, "分享链接不可用"}, // 不存在/撤销/过期统一 404，防探测
	{CodeShareLinkPasswordRequired, 401, false, false, "该链接需要访问密码"},
	{CodeShareLinkThrottled, 429, true, false, "链接访问过于频繁"},
}

// All 返回全部错误码定义（按 §7.5 顺序）。
func All() []ErrorDef {
	out := make([]ErrorDef, len(errorCatalog))
	copy(out, errorCatalog)
	return out
}

// Lookup 按错误码取定义。
func Lookup(code ErrorCode) (ErrorDef, bool) {
	for _, def := range errorCatalog {
		if def.Code == code {
			return def, true
		}
	}
	return ErrorDef{}, false
}
