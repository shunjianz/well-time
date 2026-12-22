package contract

import (
	"bytes"
	"testing"
)

// TestAAD_Encoding 钉住 P1-1 的五种 AAD 字节序列（双端必须一致，改一个字节即解不开旧信封）。
func TestAAD_Encoding(t *testing.T) {
	cases := []struct {
		name string
		got  []byte
		want []byte
	}{
		{
			name: "mk 信封",
			got:  AADMkEnvelope("9H4M2KXQ7T3ZP8VA", "recovery"),
			want: []byte("mk\x009H4M2KXQ7T3ZP8VA\x00recovery"),
		},
		{
			name: "lk 封装",
			got:  AADLibraryKey("9H4M2KXQ7T3ZP8VA", "K7Q2M9XZ4T8V1PNB"),
			want: []byte("lk\x009H4M2KXQ7T3ZP8VA\x00K7Q2M9XZ4T8V1PNB"),
		},
		{
			name: "ak 信封",
			got:  AADAlbumKey("M2KXQ7T3ZP8VA9H4", 3, "K7Q2M9XZ4T8V1PNB"),
			want: []byte("ak\x00M2KXQ7T3ZP8VA9H4\x003\x00K7Q2M9XZ4T8V1PNB"),
		},
		{
			name: "uk 私钥信封",
			got:  AADUKPrivate("9H4M2KXQ7T3ZP8VA"),
			want: []byte("uk\x009H4M2KXQ7T3ZP8VA"),
		},
		{
			name: "item 引用信封",
			got:  AADAlbumItem("M2KXQ7T3ZP8VA9H4", "9H4M2KXQ7T3ZP8VA", 7),
			want: []byte("item\x00M2KXQ7T3ZP8VA9H4\x009H4M2KXQ7T3ZP8VA\x007"),
		},
		{
			name: "link 快照信封",
			got:  AADShareLinkItem("7T3ZP8VA9H4M2KXQ", "9H4M2KXQ7T3ZP8VA", VariantPreview),
			want: []byte("link\x007T3ZP8VA9H4M2KXQ\x009H4M2KXQ7T3ZP8VA\x00preview"),
		},
		{
			name: "story 标题",
			got:  AADStoryTitle("M2KXQ7T3ZP8VA9H4", "0KXQ7T3ZP8VA9H4M", 3),
			want: []byte("story-title\x00M2KXQ7T3ZP8VA9H4\x000KXQ7T3ZP8VA9H4M\x003"),
		},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if !bytes.Equal(c.got, c.want) {
				t.Fatalf("AAD = %q, want %q", c.got, c.want)
			}
		})
	}
}

// TestAAD_DomainSeparated 五种 AAD 互不相同，且换任一字段都会变（防跨作用域挪用）。
func TestAAD_DomainSeparated(t *testing.T) {
	base := [][]byte{
		AADMkEnvelope("u", "recovery"),
		AADLibraryKey("u", "l"),
		AADAlbumKey("a", 1, "u"),
		AADAlbumItem("a", "s", 1),
		AADShareLinkItem("k", "s", VariantThumb),
		AADStoryTitle("a", "s", 1),
	}
	for i := range base {
		for j := range base {
			if i != j && bytes.Equal(base[i], base[j]) {
				t.Fatalf("第 %d 与第 %d 个 AAD 相同", i, j)
			}
		}
	}

	if bytes.Equal(AADAlbumItem("a", "s", 1), AADAlbumItem("a", "s", 2)) {
		t.Fatal("epoch 变化必须改变 AAD")
	}
	if bytes.Equal(AADShareLinkItem("k", "s", VariantThumb), AADShareLinkItem("k", "s", VariantPreview)) {
		t.Fatal("variant 变化必须改变 AAD")
	}
	if bytes.Equal(AADStoryTitle("a", "s", 1), AADStoryTitle("a", "t", 1)) {
		t.Fatal("storyId 变化必须改变 AAD")
	}
	if bytes.Equal(AADAlbumKey("a", 1, "u"), AADAlbumKey("a", 1, "v")) {
		t.Fatal("userId 变化必须改变 AAD")
	}
}

// TestAAD_NoAmbiguousConcatenation 变长字段（epoch）不会与相邻字段产生歧义。
func TestAAD_NoAmbiguousConcatenation(t *testing.T) {
	if bytes.Equal(AADAlbumKey("a", 12, "3u"), AADAlbumKey("a", 1, "23u")) {
		t.Fatal("AAD 拼接存在歧义")
	}
}
