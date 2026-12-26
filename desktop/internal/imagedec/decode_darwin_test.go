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

// 检查 ImageIO 直出 PNG 的格式、原分辨率保留与 EXIF 方向转正。
func TestSystemEncodePNG(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()

	// 普通 JPEG：保留完整原分辨率并转成合法 PNG
	jpgPath := filepath.Join(dir, "sample.jpg")
	src := image.NewRGBA(image.Rect(0, 0, 320, 180))
	for y := 0; y < 180; y++ {
		for x := 0; x < 320; x++ {
			src.SetRGBA(x, y, color.RGBA{40, 120, 200, 255})
		}
	}
	var jpgBuf bytes.Buffer
	if err := jpeg.Encode(&jpgBuf, src, &jpeg.Options{Quality: 92}); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(jpgPath, jpgBuf.Bytes(), 0o644); err != nil {
		t.Fatal(err)
	}
	raw, ok := SystemEncodePNG(jpgPath)
	if !ok || len(raw) < 8 || string(raw[:8]) != "\x89PNG\r\n\x1a\n" {
		t.Fatalf("SystemEncodePNG 失败: ok=%v len=%d", ok, len(raw))
	}
	out, err := png.Decode(bytes.NewReader(raw))
	if err != nil {
		t.Fatalf("解码输出 PNG 失败: %v", err)
	}
	if b := out.Bounds(); b.Dx() != 320 || b.Dy() != 180 {
		t.Errorf("应保持原分辨率 320x180，实际 %v", b)
	}
	if r, g, b, _ := out.At(160, 90).RGBA(); r>>8 < 30 || r>>8 > 55 || g>>8 < 110 || g>>8 > 135 || b>>8 < 185 || b>>8 > 215 {
		t.Errorf("颜色偏离预期: %d %d %d", r>>8, g>>8, b>>8)
	}

	// 带 EXIF Orientation=8（逆时针 90°）的 320x180 JPEG：输出 PNG 应转正为 180x320
	rotPath := filepath.Join(dir, "orient8.jpg")
	app1 := []byte{
		0xFF, 0xE1, 0x00, 0x22, // APP1 marker + length (34 bytes)
		'E', 'x', 'i', 'f', 0x00, 0x00,
		'I', 'I', 0x2A, 0x00, // Little-endian TIFF
		0x08, 0x00, 0x00, 0x00, // IFD0 offset = 8
		0x01, 0x00, // 1 entry
		0x12, 0x01, // Tag Orientation (0x0112)
		0x03, 0x00, // Type SHORT (3)
		0x01, 0x00, 0x00, 0x00, // Count 1
		0x08, 0x00, 0x00, 0x00, // Value 8
		0x00, 0x00, 0x00, 0x00, // Next IFD = 0
	}
	jpgBytes := jpgBuf.Bytes()
	rotBytes := append(append([]byte{}, jpgBytes[:2]...), app1...)
	rotBytes = append(rotBytes, jpgBytes[2:]...)
	if err := os.WriteFile(rotPath, rotBytes, 0o644); err != nil {
		t.Fatal(err)
	}
	rotPNG, ok := SystemEncodePNG(rotPath)
	if !ok {
		t.Fatalf("带 EXIF 旋转的 JPEG 编码 PNG 失败")
	}
	rotImg, err := png.Decode(bytes.NewReader(rotPNG))
	if err != nil {
		t.Fatalf("解码转正后的 PNG 失败: %v", err)
	}
	if b := rotImg.Bounds(); b.Dx() != 180 || b.Dy() != 320 {
		t.Errorf("EXIF Orientation=8 应转正为 180x320，实际 %v", b)
	}

	if raw, ok := SystemEncodePNG(filepath.Join(dir, "没有.jpg")); ok || raw != nil {
		t.Errorf("不存在的文件应返回 nil, false，实际 ok=%v len=%d", ok, len(raw))
	}
}

// 检查 ImageIO 将内存 *image.RGBA 直接硬件编码为 JPEG 的尺寸、颜色、SubImage 兼容性与边界检查。
func TestEncodeRGBAJPEG(t *testing.T) {
	t.Parallel()
	src := image.NewRGBA(image.Rect(0, 0, 320, 180))
	for y := 0; y < 180; y++ {
		for x := 0; x < 320; x++ {
			src.SetRGBA(x, y, color.RGBA{40, 140, 220, 255})
		}
	}

	raw, ok := EncodeRGBAJPEG(src, 82)
	if !ok || len(raw) < 2 || raw[0] != 0xff || raw[1] != 0xd8 {
		t.Fatalf("EncodeRGBAJPEG 失败: ok=%v len=%d", ok, len(raw))
	}
	dec, err := jpeg.Decode(bytes.NewReader(raw))
	if err != nil {
		t.Fatalf("解码输出 JPEG 失败: %v", err)
	}
	if b := dec.Bounds(); b.Dx() != 320 || b.Dy() != 180 {
		t.Fatalf("期望 320x180，实际 %v", b)
	}
	if r, g, b, _ := dec.At(160, 90).RGBA(); r>>8 < 30 || r>>8 > 55 || g>>8 < 130 || g>>8 > 155 || b>>8 < 205 || b>>8 > 235 {
		t.Fatalf("颜色偏离预期: %d %d %d", r>>8, g>>8, b>>8)
	}

	// 非零原点子图（Stride > width*4）应正确裁剪编码
	sub := src.SubImage(image.Rect(20, 10, 180, 110)).(*image.RGBA)
	subRaw, ok := EncodeRGBAJPEG(sub, 85)
	if !ok || len(subRaw) < 2 {
		t.Fatalf("SubImage EncodeRGBAJPEG 失败")
	}
	subDec, err := jpeg.Decode(bytes.NewReader(subRaw))
	if err != nil || subDec.Bounds().Dx() != 160 || subDec.Bounds().Dy() != 100 {
		t.Fatalf("SubImage 输出尺寸应为 160x100，实际 %v err=%v", subDec.Bounds(), err)
	}

	// 边界：nil 或空图应安全返回 false
	if raw, ok := EncodeRGBAJPEG(nil, 82); ok || raw != nil {
		t.Fatalf("nil 图像应返回 nil, false")
	}
	if raw, ok := EncodeRGBAJPEG(image.NewRGBA(image.Rect(0, 0, 0, 0)), 82); ok || raw != nil {
		t.Fatalf("空图像应返回 nil, false")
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
