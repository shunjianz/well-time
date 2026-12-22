package contract

import "strconv"

// AAD 绑定（ARCHITECTURE §8.16.2 P1-1，强制口径）。
//
// 每个信封在 AEAD 解封时都要把下列 AAD 作为附加认证数据传回，解封失败即视为
// 投毒/挪用（客户端错误 `AEAD_MISMATCH`，只由客户端判定）。
//
// 编码规则：`tag ‖ 0x00 ‖ field0 ‖ 0x00 ‖ field1 …`。
// 说明：文档写法为 "mk\x00"‖userId‖kdfId，字段之间未画出分隔符；这里统一用 0x00 分隔，
// 使 epoch 这类变长字段与后续字段之间不存在拼接歧义（ID 为定长 16 字符，两种写法兼容）。

const aadSep byte = 0x00

func buildAAD(tag string, fields ...string) []byte {
	n := len(tag) + 1
	for _, f := range fields {
		n += len(f) + 1
	}
	out := make([]byte, 0, n)
	out = append(out, tag...)
	out = append(out, aadSep)
	for i, f := range fields {
		if i > 0 {
			out = append(out, aadSep)
		}
		out = append(out, f...)
	}
	return out
}

// AADMkEnvelope 用于 `users.mk_envelope_recovery`（及独立口令封装）。
// 形式：`mk\x00<userId>\x00<kdfId>`；kdfId 标识派生路径（如 `recovery` / `pass`）。
func AADMkEnvelope(userID, kdfID string) []byte {
	return buildAAD("mk", userID, kdfID)
}

// AADLibraryKey 用于 `libraries.lk_wrapped`：`lk\x00<userId>\x00<libraryId>`。
func AADLibraryKey(userID, libraryID string) []byte {
	return buildAAD("lk", userID, libraryID)
}

// AADUKPrivate 用于 `users.uk_priv_wrapped`：`uk\x00<userId>`。
//
// 相册成员信封（`ecies-x25519-hkdf-1`）用成员的 `UK` 公钥封装，所以接收方必须先
// 用自己的 `UK` 私钥解封；服务端只中转密文，从不参与这条链。
func AADUKPrivate(userID string) []byte {
	return buildAAD("uk", userID)
}

// AADAlbumKey 用于 `album_key_envelopes.wrapped_ak`：`ak\x00<albumId>\x00<epoch>\x00<userId>`。
func AADAlbumKey(albumID string, epoch int, userID string) []byte {
	return buildAAD("ak", albumID, strconv.Itoa(epoch), userID)
}

// AADAlbumItem 用于 `album_items.wrapped_fk`：`item\x00<albumId>\x00<assetId>\x00<epoch>`。
func AADAlbumItem(albumID, assetID string, epoch int) []byte {
	return buildAAD("item", albumID, assetID, strconv.Itoa(epoch))
}

// AADShareLinkItem 用于 `share_link_items.wrapped_fk`：`link\x00<linkId>\x00<assetId>\x00<variant>`。
func AADShareLinkItem(linkID, assetID, variant string) []byte {
	return buildAAD("link", linkID, assetID, variant)
}

// AADStoryTitle 用于 `stories.title_ct`：`story-title\x00<albumId>\x00<storyId>\x00<epoch>`。
//
// 服务端只存密文，不参与标题加解密；这里保留是为了让客户端与服务端各一份的 AAD
// 口径始终对得上（标题不能被搬到别的故事里用，也不能换 epoch 复用）。
func AADStoryTitle(albumID, storyID string, epoch int) []byte {
	return buildAAD("story-title", albumID, storyID, strconv.Itoa(epoch))
}
