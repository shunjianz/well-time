package objectstore

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/xml"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// 测试统一用固定时钟：SigV4 的结果完全由时间戳决定，不能依赖真实时间。
var testNow = time.Date(2013, 5, 24, 0, 0, 0, 0, time.UTC)

const (
	testAccessKey = "AKIAIOSFODNN7EXAMPLE"
	// 与 AWS 文档示例严格一致（K7MDENG/bPxRfi 中间是斜杠），否则算不出文档给出的签名。
	testSecretKey = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
)

func newTestS3(t *testing.T, endpoint, bucket string) *S3 {
	t.Helper()
	s, err := NewS3(S3Config{
		Endpoint:        endpoint,
		Region:          "us-east-1",
		AccessKeyID:     testAccessKey,
		SecretAccessKey: testSecretKey,
		Bucket:          bucket,
		UseSSL:          false,
	})
	if err != nil {
		t.Fatalf("NewS3: %v", err)
	}
	s.now = func() time.Time { return testNow }
	return s
}

// TestS3SignDocumentVector 用 AWS 官方文档（sigv4-query-string-auth）的示例向量校验签名核心：
// 期望值取自文档的 CanonicalRequest 哈希与最终 Signature 两处。
// 文档示例是 virtual-hosted 风格（bucket 在 host 里），本实现固定 path-style，
// 所以这里把文档的 host 与规范化 URI 直接喂给签名核心，绕开 URL 拼装。
func TestS3SignDocumentVector(t *testing.T) {
	s := &S3{region: "us-east-1", ak: testAccessKey, sk: testSecretKey}

	q := url.Values{}
	q.Set("X-Amz-Algorithm", "AWS4-HMAC-SHA256")
	q.Set("X-Amz-Credential", testAccessKey+"/20130524/us-east-1/s3/aws4_request")
	q.Set("X-Amz-Date", "20130524T000000Z")
	q.Set("X-Amz-Expires", "86400")
	q.Set("X-Amz-SignedHeaders", "host")

	cr := canonicalRequest(http.MethodGet, "/test.txt", canonicalQueryString(q),
		"host:examplebucket.s3.amazonaws.com\n", "host", sigUnsignedPayload)

	const (
		wantCanonicalHash = "3bfa292879f6447bbcda7001decf97f4a54dc650c8942174ae0a9121cf58ad04"
		wantSignature     = "aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"
	)
	if got := hexSHA256([]byte(cr)); got != wantCanonicalHash {
		t.Fatalf("规范化请求哈希不符：\n got %s\nwant %s\n规范化请求：\n%s", got, wantCanonicalHash, cr)
	}
	if got := s.signCanonical(cr, testNow); got != wantSignature {
		t.Fatalf("签名不符：got %s want %s", got, wantSignature)
	}
}

// TestS3PresignPutURL 校验预签名 URL 的形状与编码。
func TestS3PresignPutURL(t *testing.T) {
	s := newTestS3(t, "127.0.0.1:9000", "bkt")
	key := "目录/中文 文件+a.txt"

	raw, err := s.PresignPut(context.Background(), key, time.Hour)
	if err != nil {
		t.Fatalf("PresignPut: %v", err)
	}
	const prefix = "http://127.0.0.1:9000"
	if !strings.HasPrefix(raw, prefix+"/bkt/") {
		t.Fatalf("不是 path-style 地址：%s", raw)
	}

	// 路径必须是 RFC3986 编码：空格 → %20、'+' → %2B、中文按 UTF-8 字节转义。
	rawPath := strings.SplitN(strings.TrimPrefix(raw, prefix), "?", 2)[0]
	if want := "/bkt/" + uriEncode(key, false); rawPath != want {
		t.Fatalf("路径编码不符：got %s want %s", rawPath, want)
	}
	if strings.ContainsAny(rawPath, " +") {
		t.Fatalf("路径里出现了未编码的空格或 '+'：%s", rawPath)
	}

	u, err := url.Parse(raw)
	if err != nil {
		t.Fatalf("解析预签名 URL: %v", err)
	}
	if u.Host != "127.0.0.1:9000" {
		t.Fatalf("host 不符：%s", u.Host)
	}
	if u.Path != "/bkt/"+key {
		t.Fatalf("解码后的 key 不符：%q", u.Path)
	}

	qs := u.Query()
	gotKeys := make([]string, 0, len(qs))
	for k := range qs {
		gotKeys = append(gotKeys, k)
	}
	sort.Strings(gotKeys)
	wantKeys := []string{
		"X-Amz-Algorithm", "X-Amz-Credential", "X-Amz-Date",
		"X-Amz-Expires", "X-Amz-Signature", "X-Amz-SignedHeaders",
	}
	if strings.Join(gotKeys, ",") != strings.Join(wantKeys, ",") {
		t.Fatalf("查询参数集合不符：got %v want %v", gotKeys, wantKeys)
	}
	if got := qs.Get("X-Amz-Algorithm"); got != sigAlgorithm {
		t.Fatalf("X-Amz-Algorithm 不符：%s", got)
	}
	if got, want := qs.Get("X-Amz-Credential"), testAccessKey+"/20130524/us-east-1/s3/aws4_request"; got != want {
		t.Fatalf("X-Amz-Credential 不符：got %s want %s", got, want)
	}
	if got := qs.Get("X-Amz-Date"); got != "20130524T000000Z" {
		t.Fatalf("X-Amz-Date 不符：%s", got)
	}
	if got := qs.Get("X-Amz-Expires"); got != "3600" {
		t.Fatalf("X-Amz-Expires 不符：%s", got)
	}
	if got := qs.Get("X-Amz-SignedHeaders"); got != "host" {
		t.Fatalf("X-Amz-SignedHeaders 不符：%s", got)
	}
	if got := qs.Get("X-Amz-Signature"); len(got) != 64 || strings.Trim(got, "0123456789abcdef") != "" {
		t.Fatalf("X-Amz-Signature 不是 64 位小写十六进制：%q", got)
	}
}

// TestS3PresignPartAndTTL 校验分片预签名参数与 ttl 上限截断。
func TestS3PresignPartAndTTL(t *testing.T) {
	s := newTestS3(t, "minio.local:9000", "bkt")

	raw, err := s.PresignPart(context.Background(), "a/b.bin", "UPL+ID/9", 3, time.Hour)
	if err != nil {
		t.Fatalf("PresignPart: %v", err)
	}
	u, err := url.Parse(raw)
	if err != nil {
		t.Fatalf("解析预签名 URL: %v", err)
	}
	qs := u.Query()
	if got := qs.Get("partNumber"); got != "3" {
		t.Fatalf("partNumber 不符：%s", got)
	}
	if got := qs.Get("uploadId"); got != "UPL+ID/9" {
		t.Fatalf("uploadId 编码/解码不符：%s", got)
	}
	if got := qs.Get("X-Amz-Signature"); got == "" {
		t.Fatal("分片地址缺少签名")
	}

	// 超过 7 天的 ttl 必须截断到 604800，否则签出来的地址必然是废的。
	raw, err = s.PresignPut(context.Background(), "a.bin", 30*24*time.Hour)
	if err != nil {
		t.Fatalf("PresignPut: %v", err)
	}
	u, err = url.Parse(raw)
	if err != nil {
		t.Fatalf("解析预签名 URL: %v", err)
	}
	if got := u.Query().Get("X-Amz-Expires"); got != strconv.FormatInt(maxPresignTTL, 10) {
		t.Fatalf("X-Amz-Expires 未截断：%s", got)
	}

	if _, err := s.PresignPart(context.Background(), "a.bin", "", 1, time.Hour); err == nil {
		t.Fatal("空 uploadId 应报错")
	}
}

// TestNewS3Endpoint 校验 endpoint 的 scheme 补全与必填项。
func TestNewS3Endpoint(t *testing.T) {
	cases := []struct {
		name       string
		endpoint   string
		useSSL     bool
		wantScheme string
		wantHost   string
	}{
		{"无 scheme 不加密", "127.0.0.1:9000", false, "http", "127.0.0.1:9000"},
		{"无 scheme 加密", "127.0.0.1:9000", true, "https", "127.0.0.1:9000"},
		{"显式 scheme 优先", "https://minio.local:9000/", false, "https", "minio.local:9000"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			s, err := NewS3(S3Config{
				Endpoint:        c.endpoint,
				AccessKeyID:     testAccessKey,
				SecretAccessKey: testSecretKey,
				Bucket:          "bkt",
				UseSSL:          c.useSSL,
			})
			if err != nil {
				t.Fatalf("NewS3: %v", err)
			}
			if s.scheme != c.wantScheme || s.host != c.wantHost {
				t.Fatalf("got %s://%s want %s://%s", s.scheme, s.host, c.wantScheme, c.wantHost)
			}
			if s.region != "us-east-1" {
				t.Fatalf("region 缺省值不符：%s", s.region)
			}
		})
	}

	if _, err := NewS3(S3Config{Endpoint: "127.0.0.1:9000", AccessKeyID: testAccessKey, SecretAccessKey: testSecretKey}); err == nil {
		t.Fatal("缺 bucket 应报错")
	}
}

// captured 记录假 S3 收到的一次请求。
type captured struct {
	Method string
	Path   string
	Query  url.Values
	Auth   string
	AmzSHA string
	Body   []byte
}

// TestS3MultipartAndObjectOps 用假 S3 验证需要凭证的几个动作：方法、query、Authorization 头。
func TestS3MultipartAndObjectOps(t *testing.T) {
	const bucket = "bkt"
	const hello = "hello"
	helloSum := sha256.Sum256([]byte(hello))

	var (
		mu   sync.Mutex
		seen []captured
	)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		// 处理函数跑在 server 的 goroutine 里，加锁避免 -race 下报数据竞争。
		mu.Lock()
		seen = append(seen, captured{
			Method: r.Method,
			Path:   r.URL.Path,
			Query:  r.URL.Query(),
			Auth:   r.Header.Get("Authorization"),
			AmzSHA: r.Header.Get("x-amz-content-sha256"),
			Body:   body,
		})
		mu.Unlock()
		switch {
		case r.Method == http.MethodPost && r.URL.Query().Has("uploads"):
			w.Header().Set("Content-Type", "application/xml")
			_, _ = io.WriteString(w, `<InitiateMultipartUploadResult><Bucket>bkt</Bucket><Key>obj.bin</Key><UploadId>UPLOAD-1</UploadId></InitiateMultipartUploadResult>`)
		case r.Method == http.MethodPost && r.URL.Query().Get("uploadId") != "":
			_, _ = io.WriteString(w, `<CompleteMultipartUploadResult/>`)
		case r.Method == http.MethodHead:
			if r.URL.Path == "/"+bucket+"/missing.bin" {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			w.Header().Set("Content-Length", strconv.Itoa(len(hello)))
			w.Header().Set(headerChecksumSHA256, base64.StdEncoding.EncodeToString(helloSum[:]))
			w.WriteHeader(http.StatusOK)
		case r.Method == http.MethodDelete:
			if r.URL.Path == "/"+bucket+"/missing.bin" {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			w.WriteHeader(http.StatusNoContent)
		default:
			w.WriteHeader(http.StatusBadRequest)
		}
	}))
	defer srv.Close()

	s := newTestS3(t, srv.URL, bucket)
	ctx := context.Background()

	uploadID, err := s.NewMultipart(ctx, "obj.bin")
	if err != nil {
		t.Fatalf("NewMultipart: %v", err)
	}
	if uploadID != "UPLOAD-1" {
		t.Fatalf("uploadId 解析不符：%s", uploadID)
	}

	// 乱序传入，实现应按 1、2 升序提交，并补齐 ETag 引号。
	err = s.CompleteMultipart(ctx, "obj.bin", uploadID, []Part{{N: 2, ETag: `"etag2"`}, {N: 1, ETag: "etag1"}})
	if err != nil {
		t.Fatalf("CompleteMultipart: %v", err)
	}
	if err := s.AbortMultipart(ctx, "obj.bin", uploadID); err != nil {
		t.Fatalf("AbortMultipart: %v", err)
	}
	info, err := s.Stat(ctx, "obj.bin")
	if err != nil {
		t.Fatalf("Stat: %v", err)
	}
	if info.Size != int64(len(hello)) {
		t.Fatalf("Stat 大小不符：%d", info.Size)
	}
	if string(info.SHA256) != string(helloSum[:]) {
		t.Fatalf("x-amz-checksum-sha256 解析不符：%x want %x", info.SHA256, helloSum)
	}
	if _, err := s.Stat(ctx, "missing.bin"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("HEAD 404 应返回 ErrNotFound，实际：%v", err)
	}
	if err := s.Delete(ctx, "obj.bin"); err != nil {
		t.Fatalf("Delete: %v", err)
	}
	if err := s.Delete(ctx, "missing.bin"); err != nil {
		t.Fatalf("Delete 404 应幂等成功，实际：%v", err)
	}

	mu.Lock()
	got := append([]captured(nil), seen...)
	mu.Unlock()

	// 建分片、合并、放弃、两次 HEAD、两次 DELETE
	if len(got) != 7 {
		t.Fatalf("假 S3 收到的请求数不符：%d", len(got))
	}
	for i, req := range got {
		if !strings.HasPrefix(req.Auth, sigAlgorithm+" ") {
			t.Fatalf("第 %d 个请求 Authorization 头缺失或算法不符：%q", i, req.Auth)
		}
		if !strings.Contains(req.Auth, "Credential="+testAccessKey+"/20130524/us-east-1/s3/aws4_request") {
			t.Fatalf("第 %d 个请求 Credential 不符：%q", i, req.Auth)
		}
		if !strings.Contains(req.Auth, "SignedHeaders="+signedHeaderSet) {
			t.Fatalf("第 %d 个请求 SignedHeaders 不符：%q", i, req.Auth)
		}
		if req.AmzSHA == "" || len(req.AmzSHA) != 64 {
			t.Fatalf("第 %d 个请求缺少 x-amz-content-sha256：%q", i, req.AmzSHA)
		}
		if req.Path != "/"+bucket+"/obj.bin" && req.Path != "/"+bucket+"/missing.bin" {
			t.Fatalf("第 %d 个请求 path 不符：%s", i, req.Path)
		}
	}

	// 1: POST ?uploads
	if got[0].Method != http.MethodPost || !got[0].Query.Has("uploads") {
		t.Fatalf("创建分片请求不符：%s %v", got[0].Method, got[0].Query)
	}
	// 2: POST ?uploadId=UPLOAD-1，正文是 CompleteMultipartUpload
	if got[1].Method != http.MethodPost || got[1].Query.Get("uploadId") != "UPLOAD-1" {
		t.Fatalf("合并分片请求不符：%s %v", got[1].Method, got[1].Query)
	}
	var complete struct {
		XMLName xml.Name `xml:"CompleteMultipartUpload"`
		Parts   []struct {
			PartNumber int    `xml:"PartNumber"`
			ETag       string `xml:"ETag"`
		} `xml:"Part"`
	}
	if err := xml.Unmarshal(got[1].Body, &complete); err != nil {
		t.Fatalf("解析 CompleteMultipartUpload 正文失败: %v（正文 %s）", err, got[1].Body)
	}
	if len(complete.Parts) != 2 || complete.Parts[0].PartNumber != 1 || complete.Parts[0].ETag != `"etag1"` ||
		complete.Parts[1].PartNumber != 2 {
		t.Fatalf("合并分片正文不符：%+v", complete.Parts)
	}
	// 3: DELETE ?uploadId=UPLOAD-1
	if got[2].Method != http.MethodDelete || got[2].Query.Get("uploadId") != "UPLOAD-1" {
		t.Fatalf("放弃分片请求不符：%s %v", got[2].Method, got[2].Query)
	}
	// 4、5: HEAD
	if got[3].Method != http.MethodHead || got[4].Method != http.MethodHead {
		t.Fatalf("Stat 应使用 HEAD：%s %s", got[3].Method, got[4].Method)
	}
	if got[3].Path != "/"+bucket+"/obj.bin" || got[4].Path != "/"+bucket+"/missing.bin" {
		t.Fatalf("HEAD 路径不符：%s %s", got[3].Path, got[4].Path)
	}
	// 6、7: DELETE（第二次是 404，按幂等成功处理）
	if got[5].Method != http.MethodDelete || len(got[5].Query) != 0 {
		t.Fatalf("Delete 请求不符：%s %v", got[5].Method, got[5].Query)
	}
	if got[6].Method != http.MethodDelete {
		t.Fatalf("Delete 应使用 DELETE：%s", got[6].Method)
	}
}
