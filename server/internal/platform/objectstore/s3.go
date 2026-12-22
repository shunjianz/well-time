package objectstore

// S3 是 S3 兼容（MinIO 优先）的实现：需要凭证的动作（建/并/弃分片、校验、删除）走头部签名，
// 真正的数据上传走预签名 URL 直传，服务端不中转对象字节（§5.1 ⑤ 直传、§5.2 断点续传）。
//
// 地址固定 path-style：{scheme}://{host}/{bucket}/{key}。MinIO 只认这种形式，
// AWS 也支持，一套拼法两边都能用，不必区分 virtual-hosted 风格的域名规则。
// 签名只用标准库手写：为了一组 HMAC 引一个 SDK 依赖不值得。

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"
)

const (
	sigAlgorithm = "AWS4-HMAC-SHA256"
	sigService   = "s3"
	// 预签名时服务端不知道客户端会 PUT 什么内容，S3 要求用这个常量占位。
	sigUnsignedPayload = "UNSIGNED-PAYLOAD"
	// 预签名 URL 最长 7 天：受签名密钥有效期限制，超过必然被拒。
	maxPresignTTL int64 = 7 * 24 * 60 * 60

	amzTimeFormat = "20060102T150405Z"
	amzDateFormat = "20060102"

	// 只有这些头参与签名，顺序即规范化头的顺序。
	signedHeaderSet = "host;x-amz-content-sha256;x-amz-date"
	// MinIO 在上传请求带校验和（或开启相应配置）时才回填该头。
	headerChecksumSHA256 = "x-amz-checksum-sha256"
)

// S3Config 是构造 S3 所需的配置。
type S3Config struct {
	Endpoint        string
	Region          string
	AccessKeyID     string
	SecretAccessKey string
	Bucket          string
	UseSSL          bool
}

// S3 实现 Store。
type S3 struct {
	scheme string
	host   string
	bucket string
	region string
	ak     string
	sk     string

	client *http.Client
	// now 抽出来是为了让签名结果可测（SigV4 完全由时间戳决定，测试不能依赖真实时钟）。
	now func() time.Time
}

// NewS3 构造 S3 客户端；Endpoint 可以带也可以不带 scheme，缺失时按 UseSSL 补。
func NewS3(cfg S3Config) (*S3, error) {
	bucket := strings.TrimSpace(cfg.Bucket)
	if bucket == "" {
		return nil, errors.New("对象存储缺少 bucket")
	}
	if cfg.AccessKeyID == "" || cfg.SecretAccessKey == "" {
		return nil, errors.New("对象存储缺少访问密钥")
	}
	endpoint := strings.TrimSpace(cfg.Endpoint)
	if endpoint == "" {
		return nil, errors.New("对象存储缺少 endpoint")
	}
	if !strings.Contains(endpoint, "://") {
		scheme := "https"
		if !cfg.UseSSL {
			scheme = "http"
		}
		endpoint = scheme + "://" + endpoint
	}
	u, err := url.Parse(endpoint)
	if err != nil {
		return nil, fmt.Errorf("解析对象存储 endpoint %q 失败: %w", cfg.Endpoint, err)
	}
	if u.Host == "" {
		return nil, fmt.Errorf("对象存储 endpoint %q 缺少主机名", cfg.Endpoint)
	}
	region := strings.TrimSpace(cfg.Region)
	if region == "" {
		// MinIO 不校验 region，但 AWS 必须有；us-east-1 是 S3 的传统默认值。
		region = "us-east-1"
	}
	return &S3{
		scheme: u.Scheme,
		host:   u.Host,
		bucket: bucket,
		region: region,
		ak:     cfg.AccessKeyID,
		sk:     cfg.SecretAccessKey,
		client: &http.Client{Timeout: 30 * time.Second},
		now:    time.Now,
	}, nil
}

// PresignPut 实现 Store：单 PUT 直传。
func (s *S3) PresignPut(_ context.Context, key string, ttl time.Duration) (string, error) {
	return s.presign(http.MethodPut, key, nil, ttl)
}

// PresignPart 实现 Store：某一片的直传（query 里带 partNumber / uploadId）。
// PresignGet 生成单对象 GET 预签名地址（只读、短时效）。
func (s *S3) PresignGet(_ context.Context, key string, ttl time.Duration) (string, error) {
	return s.presign(http.MethodGet, key, nil, ttl)
}

func (s *S3) PresignPart(_ context.Context, key, uploadID string, n int, ttl time.Duration) (string, error) {
	if uploadID == "" {
		return "", errors.New("缺少 uploadId")
	}
	if n <= 0 {
		return "", fmt.Errorf("非法分片号: %d", n)
	}
	q := url.Values{}
	q.Set("partNumber", strconv.Itoa(n))
	q.Set("uploadId", uploadID)
	return s.presign(http.MethodPut, key, q, ttl)
}

// presign 生成 query 签名的 URL；extra 是对象存储要求的额外查询参数。
func (s *S3) presign(method, key string, extra url.Values, ttl time.Duration) (string, error) {
	if err := checkS3Key(key); err != nil {
		return "", err
	}
	expires := int64(ttl / time.Second)
	if expires < 1 {
		expires = 1 // 0 或负数会被 S3 直接判为非法
	}
	if expires > maxPresignTTL {
		expires = maxPresignTTL // 截断总比给客户端一个必然被拒的地址好
	}
	now := s.now().UTC()

	q := url.Values{}
	for k, vs := range extra {
		q[k] = append([]string(nil), vs...)
	}
	q.Set("X-Amz-Algorithm", sigAlgorithm)
	q.Set("X-Amz-Credential", s.ak+"/"+s.scope(now))
	q.Set("X-Amz-Date", now.Format(amzTimeFormat))
	q.Set("X-Amz-Expires", strconv.FormatInt(expires, 10))
	q.Set("X-Amz-SignedHeaders", "host")

	uri := s.objectURI(key)
	// 签名时用不含 X-Amz-Signature 的规范化查询串，签完再把它拼进最终 URL。
	canonicalQuery := canonicalQueryString(q)
	sig := s.signCanonical(canonicalRequest(method, uri, canonicalQuery,
		"host:"+s.host+"\n", "host", sigUnsignedPayload), now)
	q.Set("X-Amz-Signature", sig)

	return s.scheme + "://" + s.host + uri + "?" + canonicalQueryString(q), nil
}

// NewMultipart 实现 Store：POST ?uploads，从响应 XML 里取 UploadId。
func (s *S3) NewMultipart(ctx context.Context, key string) (string, error) {
	q := url.Values{}
	q.Set("uploads", "")
	resp, err := s.do(ctx, http.MethodPost, key, q, nil, "")
	if err != nil {
		return "", err
	}
	if resp.Status/100 != 2 {
		return "", s3Error("创建分片上传", resp)
	}
	var out struct {
		UploadID string `xml:"UploadId"`
	}
	if err := xml.Unmarshal(resp.Body, &out); err != nil {
		return "", fmt.Errorf("解析 InitiateMultipartUploadResult 失败: %w", err)
	}
	if out.UploadID == "" {
		return "", errors.New("对象存储未返回 uploadId")
	}
	return out.UploadID, nil
}

// CompleteMultipart 实现 Store：POST ?uploadId=...，请求体是 CompleteMultipartUpload XML。
func (s *S3) CompleteMultipart(ctx context.Context, key, uploadID string, parts []Part) error {
	if uploadID == "" {
		return errors.New("缺少 uploadId")
	}
	if len(parts) == 0 {
		return errors.New("分片列表为空")
	}
	sorted := append([]Part(nil), parts...)
	// S3 要求分片号升序且从 1 连续；乱序传上去会 500，不如在本地先挡掉。
	sort.Slice(sorted, func(i, j int) bool { return sorted[i].N < sorted[j].N })

	body := struct {
		XMLName xml.Name `xml:"CompleteMultipartUpload"`
		Parts   []struct {
			PartNumber int    `xml:"PartNumber"`
			ETag       string `xml:"ETag"`
		} `xml:"Part"`
	}{}
	for i, p := range sorted {
		if p.N != i+1 {
			return fmt.Errorf("分片号不连续：期望 %d，实际 %d", i+1, p.N)
		}
		item := struct {
			PartNumber int    `xml:"PartNumber"`
			ETag       string `xml:"ETag"`
		}{PartNumber: p.N, ETag: quoteETag(p.ETag)}
		body.Parts = append(body.Parts, item)
	}
	raw, err := xml.Marshal(body)
	if err != nil {
		return err
	}
	raw = append([]byte(xml.Header), raw...)

	q := url.Values{}
	q.Set("uploadId", uploadID)
	resp, err := s.do(ctx, http.MethodPost, key, q, raw, "application/xml")
	if err != nil {
		return err
	}
	if resp.Status/100 != 2 {
		return s3Error("合并分片", resp)
	}
	return nil
}

// AbortMultipart 实现 Store：DELETE ?uploadId=...。
func (s *S3) AbortMultipart(ctx context.Context, key, uploadID string) error {
	if uploadID == "" {
		return errors.New("缺少 uploadId")
	}
	q := url.Values{}
	q.Set("uploadId", uploadID)
	resp, err := s.do(ctx, http.MethodDelete, key, q, nil, "")
	if err != nil {
		return err
	}
	// NoSuchUpload 说明已经没有残留分片了，按幂等成功处理。
	if resp.Status/100 != 2 && resp.Status != http.StatusNotFound {
		return s3Error("放弃分片上传", resp)
	}
	return nil
}

// Stat 实现 Store：HEAD 对象。
//
// SHA-256 取自响应头 x-amz-checksum-sha256（base64）。MinIO 默认不上报该头，
// 这时返回的 ObjectInfo.SHA256 为 nil——是否退化成"只校验大小"由调用方决定，
// 这里不擅自把"没拿到"当成"校验失败"。
func (s *S3) Stat(ctx context.Context, key string) (ObjectInfo, error) {
	resp, err := s.do(ctx, http.MethodHead, key, nil, nil, "")
	if err != nil {
		return ObjectInfo{}, err
	}
	switch {
	case resp.Status == http.StatusNotFound:
		return ObjectInfo{}, ErrNotFound
	case resp.Status/100 != 2:
		return ObjectInfo{}, s3Error("查询对象", resp)
	}
	info := ObjectInfo{Size: resp.ContentLength}
	if raw := resp.Header.Get(headerChecksumSHA256); raw != "" {
		if sum, derr := base64.StdEncoding.DecodeString(raw); derr == nil && len(sum) == sha256.Size {
			info.SHA256 = sum
		}
	}
	return info, nil
}

// Delete 实现 Store：DELETE；对象不存在视为成功（幂等）。
func (s *S3) Delete(ctx context.Context, key string) error {
	resp, err := s.do(ctx, http.MethodDelete, key, nil, nil, "")
	if err != nil {
		return err
	}
	if resp.Status == http.StatusNotFound {
		return nil
	}
	if resp.Status/100 != 2 {
		return s3Error("删除对象", resp)
	}
	return nil
}

// s3Response 是内部调用需要的响应切片：状态、响应头、正文、内容长度。
type s3Response struct {
	Status        int
	Header        http.Header
	Body          []byte
	ContentLength int64
}

// do 发一次头部签名（header auth）请求。
func (s *S3) do(ctx context.Context, method, key string, query url.Values, body []byte, contentType string) (s3Response, error) {
	if err := checkS3Key(key); err != nil {
		return s3Response{}, err
	}
	uri := s.objectURI(key)
	// 直接用规范化查询串当 RawQuery，保证线上字节与参与签名的字节完全一致
	// （url.Values.Encode 会把空格写成 '+'，S3 会因签名不匹配拒掉）。
	rawQuery := canonicalQueryString(query)
	rawURL := s.scheme + "://" + s.host + uri
	if rawQuery != "" {
		rawURL += "?" + rawQuery
	}

	var rdr io.Reader
	if body != nil {
		rdr = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, rawURL, rdr)
	if err != nil {
		return s3Response{}, err
	}

	now := s.now().UTC()
	payloadHash := hexSHA256(body)
	stamp := now.Format(amzTimeFormat)
	req.Header.Set("x-amz-content-sha256", payloadHash)
	req.Header.Set("x-amz-date", stamp)
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	canonicalHeaders := "host:" + s.host + "\n" +
		"x-amz-content-sha256:" + payloadHash + "\n" +
		"x-amz-date:" + stamp + "\n"
	sig := s.signCanonical(canonicalRequest(method, uri, rawQuery,
		canonicalHeaders, signedHeaderSet, payloadHash), now)
	req.Header.Set("Authorization", fmt.Sprintf("%s Credential=%s/%s, SignedHeaders=%s, Signature=%s",
		sigAlgorithm, s.ak, s.scope(now), signedHeaderSet, sig))

	resp, err := s.client.Do(req)
	if err != nil {
		return s3Response{}, fmt.Errorf("%s %s 失败: %w", method, uri, err)
	}
	defer resp.Body.Close()
	// 对象存储的错误正文就是一小段 XML，读满了也没意义，限个上限防止异常响应撑爆内存。
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return s3Response{}, fmt.Errorf("读取 %s %s 响应失败: %w", method, uri, err)
	}
	return s3Response{Status: resp.StatusCode, Header: resp.Header, Body: raw, ContentLength: resp.ContentLength}, nil
}

// objectURI 返回 path-style 的规范化 URI：/bucket/key，key 按 path segment 做 RFC3986 编码并保留 '/'。
func (s *S3) objectURI(key string) string {
	return "/" + uriEncode(s.bucket+"/"+key, false)
}

// scope 是凭证作用域：日期/区域/服务/终结符。
func (s *S3) scope(t time.Time) string {
	return t.Format(amzDateFormat) + "/" + s.region + "/" + sigService + "/aws4_request"
}

// signCanonical 由规范化请求算出最终签名（string to sign → 派生签名密钥 → HMAC）。
func (s *S3) signCanonical(canonicalReq string, t time.Time) string {
	stringToSign := strings.Join([]string{
		sigAlgorithm,
		t.Format(amzTimeFormat),
		s.scope(t),
		hexSHA256([]byte(canonicalReq)),
	}, "\n")
	key := signingKey(s.sk, t.Format(amzDateFormat), s.region, sigService)
	return hex.EncodeToString(hmacSHA256(key, stringToSign))
}

// canonicalRequest 按 SigV4 规则拼规范化请求；canonicalHeaders 需自带结尾换行。
func canonicalRequest(method, uri, canonicalQuery, canonicalHeaders, signedHeaders, payloadHash string) string {
	return strings.Join([]string{
		method,
		uri,
		canonicalQuery,
		canonicalHeaders,
		signedHeaders,
		payloadHash,
	}, "\n")
}

// signingKey 派生签名密钥：AWS4+secret → 日期 → 区域 → 服务 → aws4_request。
func signingKey(secret, date, region, service string) []byte {
	k := hmacSHA256([]byte("AWS4"+secret), date)
	k = hmacSHA256(k, region)
	k = hmacSHA256(k, service)
	return hmacSHA256(k, "aws4_request")
}

func hmacSHA256(key []byte, msg string) []byte {
	m := hmac.New(sha256.New, key)
	_, _ = io.WriteString(m, msg)
	return m.Sum(nil)
}

func hexSHA256(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// canonicalQueryString 构造规范化查询串：名与值都按 RFC3986 编码后按名字、值排序。
func canonicalQueryString(v url.Values) string {
	if len(v) == 0 {
		return ""
	}
	type pair struct{ k, v string }
	pairs := make([]pair, 0, len(v))
	for k, vs := range v {
		ek := uriEncode(k, true)
		if len(vs) == 0 {
			pairs = append(pairs, pair{ek, ""})
			continue
		}
		for _, val := range vs {
			pairs = append(pairs, pair{ek, uriEncode(val, true)})
		}
	}
	sort.Slice(pairs, func(i, j int) bool {
		if pairs[i].k != pairs[j].k {
			return pairs[i].k < pairs[j].k
		}
		return pairs[i].v < pairs[j].v
	})
	var b strings.Builder
	for i, p := range pairs {
		if i > 0 {
			b.WriteByte('&')
		}
		b.WriteString(p.k)
		b.WriteByte('=')
		b.WriteString(p.v)
	}
	return b.String()
}

// uriEncode 是 SigV4 要求的编码：只放过非保留字符，其余按 UTF-8 字节转 %XX（大写），
// 空格必须是 %20 而不是 '+'。encodeSlash 为 false 时保留 '/'，用于对象 key。
func uriEncode(s string, encodeSlash bool) string {
	const hexUpper = "0123456789ABCDEF"
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case 'A' <= c && c <= 'Z', 'a' <= c && c <= 'z', '0' <= c && c <= '9',
			c == '-', c == '.', c == '_', c == '~':
			b.WriteByte(c)
		case c == '/' && !encodeSlash:
			b.WriteByte('/')
		default:
			b.WriteByte('%')
			b.WriteByte(hexUpper[c>>4])
			b.WriteByte(hexUpper[c&0x0f])
		}
	}
	return b.String()
}

// checkS3Key 挡住空 key、前导 '/' 和 ".."：这些会拼出越界或需要代理不做规范化的路径。
func checkS3Key(key string) error {
	if key == "" || strings.HasPrefix(key, "/") || strings.Contains(key, "..") {
		return fmt.Errorf("非法对象 key: %q", key)
	}
	return nil
}

// quoteETag 让 ETag 带上 S3 要求的引号（调用方可能已经带了）。
func quoteETag(etag string) string {
	etag = strings.TrimSpace(etag)
	if etag == "" {
		return etag
	}
	if strings.HasPrefix(etag, `"`) && strings.HasSuffix(etag, `"`) {
		return etag
	}
	return `"` + etag + `"`
}

// s3Error 把非 2xx 响应转成错误，正文里的错误 XML 只留一小段便于定位。
func s3Error(op string, resp s3Response) error {
	msg := strings.TrimSpace(string(resp.Body))
	if len(msg) > 256 {
		msg = strings.ToValidUTF8(msg[:256], "") + "…"
	}
	if msg == "" {
		return fmt.Errorf("%s失败: HTTP %d", op, resp.Status)
	}
	return fmt.Errorf("%s失败: HTTP %d: %s", op, resp.Status, msg)
}
