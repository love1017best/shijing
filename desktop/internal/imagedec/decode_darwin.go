//go:build darwin

package imagedec

import (
	"image"
	"runtime"
	"sync"
	"unsafe"

	"github.com/ebitengine/purego"
)

// SystemDecode 用 macOS 的 ImageIO 解码：读文件时就按目标尺寸解（JPEG 可以只解缩小后的版本），
// 比 Go 的 image/jpeg 先解出几千万像素再缩快好几倍；还会按 EXIF 方向转正、按色彩配置转成 sRGB。
// mygo 构建时关掉了 cgo（CGO_ENABLED=0），所以和 MyGo 自己一样用 purego 直接调系统框架。
// 失败返回 nil，调用方退回纯 Go 解码。
func SystemDecode(path string, width int) image.Image {
	io := loadImageIO()
	if io == nil || path == "" || width <= 0 {
		return nil
	}
	img := io.loadThumbnailCGImage(path, width)
	if img == 0 {
		return nil
	}
	defer io.safeRelease(img)

	w, h := io.imgW(img), io.imgH(img)
	if w == 0 || h == 0 || w > 65536 || h > 65536 {
		return nil
	}
	// 直接把清零的 Go RGBA 缓冲 pin 住交给 CGBitmapContext 绘制，省去一次 C 堆 calloc 和整帧 memcpy
	out := image.NewRGBA(image.Rect(0, 0, int(w), int(h)))
	var pinner runtime.Pinner
	pinner.Pin(&out.Pix[0])
	defer pinner.Unpin()
	ctx := io.ctxCreate(uintptr(unsafe.Pointer(&out.Pix[0])), w, h, 8, w*4, io.srgbCS, cgImageAlphaPremultipliedLast|cgBitmapByteOrder32Big)
	if ctx == 0 {
		return nil
	}
	io.draw(ctx, cgRect{W: float64(w), H: float64(h)}, img)
	io.safeRelease(ctx)
	runtime.KeepAlive(out)
	return out
}

// SystemEncodeJPEG 用 macOS ImageIO 直接完成「按宽度缩放 + 按 EXIF 转正 + 硬件 JPEG 编码」，
// 省去中间 RGBA 内存分配与纯 Go 软编开销。失败返回 nil, false，由调用方退回纯 Go 路径。
func SystemEncodeJPEG(path string, width, quality int) ([]byte, bool) {
	io := loadImageIO()
	if io == nil || path == "" || width <= 0 || io.destCreate == nil || io.utiJPEG == 0 {
		return nil, false
	}
	img := io.loadThumbnailCGImage(path, width)
	if img == 0 {
		return nil, false
	}
	defer io.safeRelease(img)

	props := io.jpegProps(quality)
	if props != 0 {
		defer io.safeRelease(props)
	}
	return encodeCGImage(io, img, io.utiJPEG, props)
}

// EncodeRGBAJPEG 用 macOS ImageIO 将内存中的 *image.RGBA 直接编码为 JPEG 字节，
// 供本地缩略图缓存写入复用系统硬件编码器，免去纯 Go 软编 CPU 开销。
// 失败返回 nil, false，由调用方退回纯 Go jpeg.Encode。
func EncodeRGBAJPEG(img *image.RGBA, quality int) ([]byte, bool) {
	io := loadImageIO()
	if io == nil || img == nil || io.destCreate == nil || io.ctxCreateImg == nil || io.utiJPEG == 0 {
		return nil, false
	}
	b := img.Bounds()
	w, h := b.Dx(), b.Dy()
	if w <= 0 || h <= 0 || len(img.Pix) == 0 {
		return nil, false
	}
	start := img.PixOffset(b.Min.X, b.Min.Y)
	need := (h-1)*img.Stride + w*4
	if start < 0 || img.Stride < w*4 || start+need > len(img.Pix) {
		return nil, false
	}
	var pinner runtime.Pinner
	pinner.Pin(&img.Pix[start])
	defer pinner.Unpin()

	// JPEG 不含透明通道：按 NoneSkipLast（RGBX）包装已预乘的 RGBA 缓冲，避免 ImageIO 忽略 alpha 时输出警告或额外转换
	ctx := io.ctxCreate(
		uintptr(unsafe.Pointer(&img.Pix[start])),
		uint(w), uint(h), 8, uint(img.Stride),
		io.srgbCS,
		cgImageAlphaNoneSkipLast|cgBitmapByteOrder32Big,
	)
	if ctx == 0 {
		return nil, false
	}
	defer io.safeRelease(ctx)

	cgImg := io.ctxCreateImg(ctx)
	if cgImg == 0 {
		return nil, false
	}
	defer io.safeRelease(cgImg)

	props := io.jpegProps(quality)
	if props != 0 {
		defer io.safeRelease(props)
	}
	out, ok := encodeCGImage(io, cgImg, io.utiJPEG, props)
	runtime.KeepAlive(img)
	return out, ok
}

func (io *imageIO) jpegProps(quality int) uintptr {
	if quality < 1 {
		quality = 1
	} else if quality > 100 {
		quality = 100
	}
	q := float64(quality) / 100.0
	qNum := io.numCreate(0, cfNumberFloat64, unsafe.Pointer(&q))
	if qNum == 0 {
		return 0
	}
	defer io.safeRelease(qNum)
	keys := [1]uintptr{io.kLossyQuality}
	vals := [1]uintptr{qNum}
	return io.dictCreate(0, unsafe.Pointer(&keys[0]), unsafe.Pointer(&vals[0]), 1, io.keyCallBacks, io.valCallBacks)
}

// SystemEncodePNG 用 macOS ImageIO 直接完成「原分辨率读取 + 按 EXIF 转正 + PNG 编码」，
// 供复制图片到系统剪贴板使用。失败返回 nil, false，由调用方退回纯 Go 路径。
func SystemEncodePNG(path string) ([]byte, bool) {
	io := loadImageIO()
	if io == nil || path == "" || io.destCreate == nil || io.utiPNG == 0 {
		return nil, false
	}
	img := io.loadThumbnailCGImage(path, 0)
	if img == 0 {
		return nil, false
	}
	defer io.safeRelease(img)
	return encodeCGImage(io, img, io.utiPNG, 0)
}

func encodeCGImage(io *imageIO, img, uti, props uintptr) ([]byte, bool) {
	data := io.dataCreateMutable(0, 0)
	if data == 0 {
		return nil, false
	}
	defer io.safeRelease(data)

	dest := io.destCreate(data, uti, 1, 0)
	if dest == 0 {
		return nil, false
	}
	defer io.safeRelease(dest)

	io.destAddImage(dest, img, props)
	if !io.destFinalize(dest) {
		return nil, false
	}
	n := io.dataGetLength(data)
	if n <= 0 {
		return nil, false
	}
	raw := io.dataGetBytePtr(data)
	if raw == 0 {
		return nil, false
	}
	out := make([]byte, n)
	copy(out, unsafe.Slice((*byte)(ptr(raw)), n))
	return out, true
}

func (io *imageIO) loadThumbnailCGImage(path string, width int) uintptr {
	p := []byte(path)
	url := io.urlCreate(0, &p[0], len(p), false)
	if url == 0 {
		return 0
	}
	src := io.srcCreate(url, 0)
	io.release(url)
	if src == 0 {
		return 0
	}
	defer io.release(src)

	var pw, ph, orient int32 = 0, 0, 1
	if props := io.copyProps(src, 0, 0); props != 0 {
		io.number(props, io.kWidth, &pw)
		io.number(props, io.kHeight, &ph)
		io.number(props, io.kOrient, &orient)
		io.release(props)
	}
	if pw <= 0 || ph <= 0 {
		return 0
	}
	if orient >= 5 { // 转 90° 的方向：宽高互换
		pw, ph = ph, pw
	}
	// ThumbnailMaxPixelSize 限的是长边：width <= 0 时保留完整原分辨率；否则按目标宽度换算成长边、不放大
	var maxPix int32
	if width <= 0 || int32(width) >= pw {
		maxPix = max(pw, ph)
	} else {
		maxPix = int32(width)
		if ph > pw {
			maxPix = int32(int64(width) * int64(ph) / int64(pw))
		}
	}
	num := io.numCreate(0, cfNumberSInt32, unsafe.Pointer(&maxPix))
	if num == 0 {
		return 0
	}
	defer io.safeRelease(num)
	keys := [4]uintptr{io.kAlways, io.kTransform, io.kMaxSize, io.kCacheNow}
	vals := [4]uintptr{io.kTrue, io.kTrue, num, io.kTrue}
	opts := io.dictCreate(0, unsafe.Pointer(&keys[0]), unsafe.Pointer(&vals[0]), 4, io.keyCallBacks, io.valCallBacks)
	if opts == 0 {
		return 0
	}
	img := io.thumb(src, 0, opts)
	io.safeRelease(opts)
	return img
}

const (
	cfNumberSInt32                = 3
	cfNumberFloat64               = 6
	cfStringEncodingUTF8          = 0x08000100
	cgImageAlphaPremultipliedLast = 1
	cgImageAlphaNoneSkipLast      = 5
	cgBitmapByteOrder32Big        = 4 << 12
)

type cgRect struct{ X, Y, W, H float64 }

type imageIO struct {
	urlCreate         func(alloc uintptr, buf *byte, n int, isDir bool) uintptr
	srcCreate         func(url, opts uintptr) uintptr
	copyProps         func(src uintptr, i int, opts uintptr) uintptr
	dictGet           func(d, key uintptr) uintptr
	numGet            func(n uintptr, typ int, out unsafe.Pointer) bool
	numCreate         func(alloc uintptr, typ int, v unsafe.Pointer) uintptr
	dictCreate        func(alloc uintptr, keys, vals unsafe.Pointer, n int, kcb, vcb uintptr) uintptr
	thumb             func(src uintptr, i int, opts uintptr) uintptr
	release           func(uintptr)
	imgW, imgH        func(uintptr) uint
	csCreate          func(name uintptr) uintptr
	ctxCreate         func(data uintptr, w, h, bpc, bpr uint, cs uintptr, info uint32) uintptr
	ctxCreateImg      func(ctx uintptr) uintptr
	draw              func(ctx uintptr, r cgRect, img uintptr)
	strCreateBytes    func(alloc uintptr, bytes *byte, numBytes int, enc uint32, isExternal bool) uintptr
	dataCreateMutable func(alloc uintptr, cap int) uintptr
	dataGetLength     func(data uintptr) int
	dataGetBytePtr    func(data uintptr) uintptr
	destCreate        func(data, uti uintptr, count uint, opts uintptr) uintptr
	destAddImage      func(dest, img, props uintptr)
	destFinalize      func(dest uintptr) bool

	kWidth, kHeight, kOrient                 uintptr
	kAlways, kTransform, kMaxSize, kCacheNow uintptr
	kTrue, kSRGB, kLossyQuality              uintptr
	srgbCS, utiJPEG, utiPNG                  uintptr // 进程级复用的 sRGB CGColorSpaceRef 与 "public.jpeg" / "public.png" CFStringRef
	keyCallBacks, valCallBacks               uintptr
}

func (io *imageIO) safeRelease(ref uintptr) {
	if ref != 0 {
		io.release(ref)
	}
}

// number 读字典里的一个整数，没有这一项时保持原值。
func (io *imageIO) number(d, key uintptr, out *int32) {
	if n := io.dictGet(d, key); n != 0 {
		io.numGet(n, cfNumberSInt32, unsafe.Pointer(out))
	}
}

var (
	imageIOOnce sync.Once
	imageIOLib  *imageIO
)

// loadImageIO 第一次用时打开系统框架、查好函数和常量；打不开返回 nil（只用纯 Go 解码）。
func loadImageIO() *imageIO {
	imageIOOnce.Do(func() {
		defer func() {
			if recover() != nil { // 找不到符号时 purego 会 panic
				imageIOLib = nil
			}
		}()
		open := func(path string) uintptr {
			h, err := purego.Dlopen(path, purego.RTLD_NOW|purego.RTLD_GLOBAL)
			if err != nil {
				panic(err)
			}
			return h
		}
		cf := open("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
		cg := open("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
		iio := open("/System/Library/Frameworks/ImageIO.framework/ImageIO")
		// 常量是全局变量：Dlsym 拿到的是变量的地址，要再读一次才是 CFStringRef 本身
		constant := func(lib uintptr, name string) uintptr {
			addr, err := purego.Dlsym(lib, name)
			if err != nil {
				panic(err)
			}
			return *(*uintptr)(ptr(addr))
		}
		addr := func(lib uintptr, name string) uintptr {
			a, err := purego.Dlsym(lib, name)
			if err != nil {
				panic(err)
			}
			return a
		}
		io := &imageIO{}
		purego.RegisterLibFunc(&io.urlCreate, cf, "CFURLCreateFromFileSystemRepresentation")
		purego.RegisterLibFunc(&io.dictGet, cf, "CFDictionaryGetValue")
		purego.RegisterLibFunc(&io.numGet, cf, "CFNumberGetValue")
		purego.RegisterLibFunc(&io.numCreate, cf, "CFNumberCreate")
		purego.RegisterLibFunc(&io.dictCreate, cf, "CFDictionaryCreate")
		purego.RegisterLibFunc(&io.release, cf, "CFRelease")
		purego.RegisterLibFunc(&io.srcCreate, iio, "CGImageSourceCreateWithURL")
		purego.RegisterLibFunc(&io.copyProps, iio, "CGImageSourceCopyPropertiesAtIndex")
		purego.RegisterLibFunc(&io.thumb, iio, "CGImageSourceCreateThumbnailAtIndex")
		purego.RegisterLibFunc(&io.imgW, cg, "CGImageGetWidth")
		purego.RegisterLibFunc(&io.imgH, cg, "CGImageGetHeight")
		purego.RegisterLibFunc(&io.csCreate, cg, "CGColorSpaceCreateWithName")
		purego.RegisterLibFunc(&io.ctxCreate, cg, "CGBitmapContextCreate")
		purego.RegisterLibFunc(&io.ctxCreateImg, cg, "CGBitmapContextCreateImage")
		purego.RegisterLibFunc(&io.draw, cg, "CGContextDrawImage")
		purego.RegisterLibFunc(&io.strCreateBytes, cf, "CFStringCreateWithBytes")
		purego.RegisterLibFunc(&io.dataCreateMutable, cf, "CFDataCreateMutable")
		purego.RegisterLibFunc(&io.dataGetLength, cf, "CFDataGetLength")
		purego.RegisterLibFunc(&io.dataGetBytePtr, cf, "CFDataGetBytePtr")
		purego.RegisterLibFunc(&io.destCreate, iio, "CGImageDestinationCreateWithData")
		purego.RegisterLibFunc(&io.destAddImage, iio, "CGImageDestinationAddImage")
		purego.RegisterLibFunc(&io.destFinalize, iio, "CGImageDestinationFinalize")
		io.kWidth = constant(iio, "kCGImagePropertyPixelWidth")
		io.kHeight = constant(iio, "kCGImagePropertyPixelHeight")
		io.kOrient = constant(iio, "kCGImagePropertyOrientation")
		io.kAlways = constant(iio, "kCGImageSourceCreateThumbnailFromImageAlways")
		io.kTransform = constant(iio, "kCGImageSourceCreateThumbnailWithTransform")
		io.kMaxSize = constant(iio, "kCGImageSourceThumbnailMaxPixelSize")
		io.kCacheNow = constant(iio, "kCGImageSourceShouldCacheImmediately")
		io.kLossyQuality = constant(iio, "kCGImageDestinationLossyCompressionQuality")
		io.kTrue = constant(cf, "kCFBooleanTrue")
		io.kSRGB = constant(cg, "kCGColorSpaceSRGB")
		io.srgbCS = io.csCreate(io.kSRGB)
		if io.srgbCS == 0 {
			panic("sRGB color space unavailable")
		}
		jpegUTI := []byte("public.jpeg")
		io.utiJPEG = io.strCreateBytes(0, &jpegUTI[0], len(jpegUTI), cfStringEncodingUTF8, false)
		pngUTI := []byte("public.png")
		io.utiPNG = io.strCreateBytes(0, &pngUTI[0], len(pngUTI), cfStringEncodingUTF8, false)
		io.keyCallBacks = addr(cf, "kCFTypeDictionaryKeyCallBacks")
		io.valCallBacks = addr(cf, "kCFTypeDictionaryValueCallBacks")
		imageIOLib = io
	})
	return imageIOLib
}

// ptr 把 C 那边的地址转成指针（malloc 的内存、Dlsym 查到的变量），不归 Go 的 GC 管。
func ptr(p uintptr) unsafe.Pointer { return *(*unsafe.Pointer)(unsafe.Pointer(&p)) }
