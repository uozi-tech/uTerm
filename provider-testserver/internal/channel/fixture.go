package channel

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// Fixture 是画面通道回放的录像，从 -screen-fixture 目录读：
//
//	config.json         6.2 的 config 负载（codec、codecString、description、codedWidth……、source）
//	0001.key.au …       一个访问单元一个文件（4 字节长度前缀的 NAL 单元），关键帧名字里带 .key
//
// 参考 Provider 不编码，只按 maxFps 循环回放这些帧。第一帧必须是关键帧。
type Fixture struct {
	Config map[string]any
	Codec  string
	Width  int
	Height int
	Frames []FixtureFrame
}

// FixtureFrame 是一个访问单元。
type FixtureFrame struct {
	Data []byte
	Key  bool
}

// LoadFixture 读一个录像目录。
func LoadFixture(dir string) (*Fixture, error) {
	body, err := os.ReadFile(filepath.Join(dir, "config.json"))
	if err != nil {
		return nil, err
	}
	f := &Fixture{}
	if err := json.Unmarshal(body, &f.Config); err != nil {
		return nil, fmt.Errorf("config.json: %w", err)
	}
	f.Codec, _ = f.Config["codec"].(string)
	if source, ok := f.Config["source"].(map[string]any); ok {
		w, _ := source["width"].(float64)
		h, _ := source["height"].(float64)
		f.Width, f.Height = int(w), int(h)
	}
	names, err := filepath.Glob(filepath.Join(dir, "*.au"))
	if err != nil {
		return nil, err
	}
	sort.Strings(names)
	for _, name := range names {
		data, err := os.ReadFile(name)
		if err != nil {
			return nil, err
		}
		f.Frames = append(f.Frames, FixtureFrame{Data: data, Key: strings.HasSuffix(name, ".key.au")})
	}
	if f.Codec == "" || len(f.Frames) == 0 || !f.Frames[0].Key {
		return nil, errors.New("a fixture needs config.json with a codec and at least one frame, the first a key frame")
	}
	return f, nil
}
