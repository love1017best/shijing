//go:build darwin

package imagedec

import (
	"bytes"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"os"
	"path/filepath"
	"testing"
)

func writeGrayPNG(t *testing.T, path string, w, h int) {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	c := color.RGBA{200, 200, 200, 255}
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetRGBA(x, y, c)
		}
	}
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := png.Encode(f, img); err != nil {
		_ = f.Close()
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
}

// 检查 ImageIO 解码的尺寸和颜色。
func TestSystemDecode(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	for _, c := range []struct{ w, h, wantW, wantH int }{
		{800, 400, 200, 100}, // 横图：按宽度缩
		{400, 800, 200, 400}, // 竖图：也是按宽度，不是按长边
		{100, 50, 100, 50},   // 比目标小：不放大
	} {
		p := filepath.Join(dir, "x.png")
		writeGrayPNG(t, p, c.w, c.h)
		img := SystemDecode(p, 200)
		if img == nil {
			t.Fatalf("%dx%d 解码失败", c.w, c.h)
		}
		if b := img.Bounds(); b.Dx() != c.wantW || b.Dy() != c.wantH {
			t.Errorf("%dx%d 缩到 200 宽应是 %dx%d，实际 %v", c.w, c.h, c.wantW, c.wantH, b)
		}
		if r, g, b, _ := img.At(c.wantW/2, c.wantH/2).RGBA(); r>>8 < 190 || r>>8 > 210 || g != r || b != r {
			t.Errorf("中间应是灰色 200，实际 %d %d %d", r>>8, g>>8, b>>8)
		}
	}
	if SystemDecode(filepath.Join(dir, "没有.jpg"), 200) != nil {
		t.Error("不存在的文件应返回 nil")
	}
}

// 检查 ImageIO 硬件直出 JPEG 的格式、尺寸与颜色。
func TestSystemEncodeJPEG(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	for _, c := range []struct{ w, h, wantW, wantH int }{
		{800, 400, 200, 100},
		{400, 800, 200, 400},
		{100, 50, 100, 50},
	} {
		p := filepath.Join(dir, "x.png")
		writeGrayPNG(t, p, c.w, c.h)
		raw, ok := SystemEncodeJPEG(p, 200, 82)
		if !ok || len(raw) < 2 || raw[0] != 0xff || raw[1] != 0xd8 {
			t.Fatalf("%dx%d SystemEncodeJPEG 失败: ok=%v len=%d", c.w, c.h, ok, len(raw))
		}
		img, err := jpeg.Decode(bytes.NewReader(raw))
		if err != nil {
			t.Fatalf("解码输出 JPEG 失败: %v", err)
		}
		if b := img.Bounds(); b.Dx() != c.wantW || b.Dy() != c.wantH {
			t.Errorf("%dx%d 缩到 200 宽应是 %dx%d，实际 %v", c.w, c.h, c.wantW, c.wantH, b)
		}
		if r, g, b, _ := img.At(c.wantW/2, c.wantH/2).RGBA(); r>>8 < 185 || r>>8 > 215 || g != r || b != r {
			t.Errorf("中间应接近灰色 200，实际 %d %d %d", r>>8, g>>8, b>>8)
		}
	}
	if raw, ok := SystemEncodeJPEG(filepath.Join(dir, "没有.jpg"), 200, 82); ok || raw != nil {
		t.Errorf("不存在的文件应返回 nil, false，实际 ok=%v len=%d", ok, len(raw))
	}
}

func BenchmarkSystemEncodeJPEG(b *testing.B) {
	dir := b.TempDir()
	p := filepath.Join(dir, "large.jpg")
	img := image.NewRGBA(image.Rect(0, 0, 3840, 2160))
	for y := 0; y < 2160; y++ {
		for x := 0; x < 3840; x++ {
			img.SetRGBA(x, y, color.RGBA{uint8(x & 255), uint8(y & 255), uint8((x + y) & 255), 255})
		}
	}
	f, err := os.Create(p)
	if err != nil {
		b.Fatal(err)
	}
	if err := jpeg.Encode(f, img, &jpeg.Options{Quality: 90}); err != nil {
		_ = f.Close()
		b.Fatal(err)
	}
	_ = f.Close()

	b.Run("ImageIO_DirectJPEG", func(b *testing.B) {
		for b.Loop() {
			raw, ok := SystemEncodeJPEG(p, 2732, 82)
			if !ok || len(raw) == 0 {
				b.Fatal("SystemEncodeJPEG failed")
			}
		}
	})
	b.Run("SystemDecode_ThenGoJPEG", func(b *testing.B) {
		for b.Loop() {
			out := SystemDecode(p, 2732)
			if out == nil {
				b.Fatal("SystemDecode failed")
			}
			var buf bytes.Buffer
			if err := jpeg.Encode(&buf, out, &jpeg.Options{Quality: 82}); err != nil {
				b.Fatal(err)
			}
		}
	})
}
