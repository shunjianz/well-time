package contract_test

import (
	"os"
	"regexp"
	"testing"

	"gopkg.in/yaml.v3"

	"github.com/well-time/well-time/server/internal/contract"
)

// openAPISpec 只取契约测试需要的字段。
type openAPISpec struct {
	Components struct {
		Schemas map[string]struct {
			Enum    []string `yaml:"enum"`
			Pattern string   `yaml:"pattern"`
		} `yaml:"schemas"`
	} `yaml:"components"`
}

func loadSpec(t *testing.T) openAPISpec {
	t.Helper()
	raw, err := os.ReadFile("../../openapi.yaml")
	if err != nil {
		t.Fatalf("读取 openapi.yaml 失败: %v", err)
	}
	var spec openAPISpec
	if err := yaml.Unmarshal(raw, &spec); err != nil {
		t.Fatalf("解析 openapi.yaml 失败: %v", err)
	}
	return spec
}

// TestOpenAPI_ErrorCodeEnumMatchesCatalog openapi 的错误码枚举必须与 §7.5 的 Go 常量一一对应。
func TestOpenAPI_ErrorCodeEnumMatchesCatalog(t *testing.T) {
	spec := loadSpec(t)
	schema, ok := spec.Components.Schemas["ErrorCode"]
	if !ok {
		t.Fatal("openapi.yaml 缺少 components.schemas.ErrorCode")
	}

	fromSpec := make(map[string]struct{}, len(schema.Enum))
	for _, code := range schema.Enum {
		fromSpec[code] = struct{}{}
	}
	fromGo := contract.All()
	if len(fromSpec) != len(fromGo) {
		t.Fatalf("错误码数量：openapi %d 条，Go 常量 %d 条", len(fromSpec), len(fromGo))
	}
	for _, def := range fromGo {
		if _, exists := fromSpec[string(def.Code)]; !exists {
			t.Errorf("openapi.yaml 缺少错误码 %s", def.Code)
		}
	}
	for code := range fromSpec {
		if _, ok := contract.Lookup(contract.ErrorCode(code)); !ok {
			t.Errorf("openapi.yaml 多出未登记的错误码 %s", code)
		}
	}
}

// TestOpenAPI_ResourceIdPattern openapi 的 ID 正则与 §7.1 的字母表必须一致。
func TestOpenAPI_ResourceIdPattern(t *testing.T) {
	spec := loadSpec(t)
	schema, ok := spec.Components.Schemas["ResourceId"]
	if !ok {
		t.Fatal("openapi.yaml 缺少 components.schemas.ResourceId")
	}
	re, err := regexp.Compile(schema.Pattern)
	if err != nil {
		t.Fatalf("ResourceId.pattern 不是合法正则: %v", err)
	}

	for i := 0; i < 200; i++ {
		id, err := contract.GenerateID()
		if err != nil {
			t.Fatalf("生成 ID 失败: %v", err)
		}
		if !re.MatchString(id) {
			t.Fatalf("生成的 ID %q 不匹配 openapi pattern", id)
		}
	}
	for _, bad := range []string{"9H4M2KXQ7T3ZP8V", "9H4M2KXQ7T3ZP8VAA", "9H4M2KXQ7T3ZP8VI", "9H4M2KXQ7T3ZP8VO", "9h4m2kxq7t3zp8va"} {
		if re.MatchString(bad) {
			t.Errorf("非法 ID %q 被 pattern 接受", bad)
		}
	}
}
