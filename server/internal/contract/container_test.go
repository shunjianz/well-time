package contract

import "testing"

// TestContainerLayout 钉住容器前导段长度：magic(4) + version(1) + header(24) + chunk_size(4)。
func TestContainerLayout(t *testing.T) {
	if got, want := len(ContainerMagic), 4; got != want {
		t.Fatalf("magic 长度 = %d, want %d", got, want)
	}
	if got, want := SecretstreamHeaderLen, 24; got != want {
		t.Fatalf("secretstream header 长度 = %d, want %d", got, want)
	}
	if got, want := ContainerPreambleLen, 33; got != want {
		t.Fatalf("前导段长度 = %d, want %d", got, want)
	}
	if ContainerVersion != 1 {
		t.Fatalf("容器版本 = %d, want 1", ContainerVersion)
	}
	if ChunkSizeDefault != 65536 || ChunkSizeLowEndPhone != 8192 {
		t.Fatalf("分块大小 = %d/%d, want 65536/8192", ChunkSizeDefault, ChunkSizeLowEndPhone)
	}
}

func TestValidVariant(t *testing.T) {
	for _, v := range []string{VariantThumb, VariantPreview, VariantOriginal, VariantVideoPoster} {
		if !ValidVariant(v) {
			t.Errorf("%q 应合法", v)
		}
	}
	for _, v := range []string{"", "ORIGINAL", "raw", "live_video", "original2"} {
		if ValidVariant(v) {
			t.Errorf("%q 不应合法（asset_files.variant 只允许 thumb/preview/video_poster/original）", v)
		}
	}
}

func TestValidResourceRole(t *testing.T) {
	for _, r := range []string{RolePhoto, RoleLiveVideo, RoleRaw, RoleAdjustment, RoleDepth, RoleOther} {
		if !ValidResourceRole(r) {
			t.Errorf("%q 应合法", r)
		}
	}
	for _, r := range []string{"", "photo2", "PHOTO", "thumb"} {
		if ValidResourceRole(r) {
			t.Errorf("%q 不应合法", r)
		}
	}
}
