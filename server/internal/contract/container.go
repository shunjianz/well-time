package contract

// 密文容器、变体、资源角色与算法套件标识（ARCHITECTURE §5.4、§4.4、§6.3.1）。
//
// 服务端只做长度/哈希/存在性校验，永不解析容器内部（R1）。这里登记的是契约常量，
// 供上传校验、导出与双端共用；不在服务端做任何解密。

// 密文容器格式（P0-2，写死）：
//
//	[magic(4) | version(1) | header(24) | chunk_size(4) | chunks…]
//
// header 为 libsodium secretstream 的随机 24 字节头部，每个对象一份，随密文存储；
// ciphertext_sha256 覆盖整个容器（含 header 与 chunk_size），服务端校验才有意义。
const (
	// ContainerMagic 是容器前 4 字节。文档未指定具体取值，此处取 "WTCT"（well-time ciphertext）。
	ContainerMagic = "WTCT"
	// ContainerVersion 是当前容器版本号。
	ContainerVersion uint8 = 1
	// SecretstreamHeaderLen 是 secretstream 头部长度（XChaCha20-Poly1305 的 24 字节 nonce 前缀）。
	SecretstreamHeaderLen = 24
	// ContainerPreambleLen 是前导段长度：magic(4) + version(1) + header(24) + chunk_size(4)。
	ContainerPreambleLen = len(ContainerMagic) + 1 + SecretstreamHeaderLen + 4
)

// 分块大小（§6.3.1）：默认 64 KB，弱设备 8 KB。
const (
	ChunkSizeDefault     = 64 * 1024
	ChunkSizeLowEndPhone = 8 * 1024
)

// 派生变体名（§4.4）。`original` 只用于原始资源，不作为 asset_files.variant 落库。
const (
	VariantThumb       = "thumb"
	VariantPreview     = "preview"
	VariantOriginal    = "original"
	VariantVideoPoster = "video_poster"
)

// 原始资源角色（P0-6）：一个素材可含多个原始资源。
const (
	RolePhoto      = "photo"
	RoleLiveVideo  = "live_video"
	RoleRaw        = "raw"
	RoleAdjustment = "adjustment"
	RoleDepth      = "depth"
	RoleOther      = "other"
)

// 算法套件标识（§6.3.1），落库字段 `alg` 的取值。
const (
	AlgXChaCha20Poly1305 = "xchacha20p1305-1"
	AlgECIESX25519HKDF   = "ecies-x25519-hkdf-1"
)

// 内容哈希算法标识（P0-3，固定、运行期无回退）：落库字段 `hash_alg`。
const HashAlgBLAKE3256 = "blake3-256-1"

// ValidVariant 判断变体名是否在契约范围内。
func ValidVariant(v string) bool {
	switch v {
	case VariantThumb, VariantPreview, VariantOriginal, VariantVideoPoster:
		return true
	}
	return false
}

// ValidResourceRole 判断原始资源角色是否在契约范围内。
func ValidResourceRole(r string) bool {
	switch r {
	case RolePhoto, RoleLiveVideo, RoleRaw, RoleAdjustment, RoleDepth, RoleOther:
		return true
	}
	return false
}
