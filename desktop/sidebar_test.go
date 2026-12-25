package main

import (
	"image"
	"image/color"
	"runtime"
	"testing"

	"github.com/egoist/mygo/ui"
)

func TestLiquidGlassSidebarNavigationAndThemes(t *testing.T) {
	// 浅色、深色模式下渲染与侧边栏切换均正常工作
	for _, dark := range []bool{false, true} {
		f, _ := newFakeApp(t)
		f.liquidGlassSidebar = true
		tt := ui.NewTesterWith(f.view, 1040, 800, ui.TesterOptions{Dark: dark})
		tt.SetTitleBar(ui.TitleBar{Height: titleBarHeight, Left: 78})
		tt.Frame()
		click(t, tt, "设置")
		if f.page != pageSettings {
			t.Fatalf("Dark=%v: 点击设置后页面 = %q，期望 %q", dark, f.page, pageSettings)
		}
		click(t, tt, "图库")
		if f.page != pageLibrary {
			t.Fatalf("Dark=%v: 点击图库后页面 = %q，期望 %q", dark, f.page, pageLibrary)
		}
		click(t, tt, "概览")
		if f.page != pageOverview {
			t.Fatalf("Dark=%v: 点击概览后页面 = %q，期望 %q", dark, f.page, pageOverview)
		}

		// 全屏（标题栏高度为 0）与幻灯片切换不崩溃
		fs := true
		f.isFullScreen = func() bool { return fs }
		tt.SetTitleBar(ui.TitleBar{})
		tt.Frame()

		f.walls.all = []string{"/tmp/a.jpg"}
		f.openSlideshowOf("/tmp/a.jpg")
		tt.Frame()
		if !f.slideOpen {
			t.Fatalf("Dark=%v: 打开幻灯片失败", dark)
		}
		f.closeSlideshow(false)
		tt.Frame()
	}
}

func TestSidebarGlassThemeTranslucentStates(t *testing.T) {
	t.Parallel()
	for _, base := range []*ui.Theme{ui.LightTheme(), ui.DarkTheme()} {
		gt := sidebarGlassTheme(base)
		if gt.Radius != 10 {
			t.Errorf("Dark=%v: Radius = %v，期望 10", base.Dark, gt.Radius)
		}
		if gt.SurfaceHover.A == 0 || gt.SurfaceHover.A == 255 {
			t.Errorf("Dark=%v: SurfaceHover.A = %d，期望半透明", base.Dark, gt.SurfaceHover.A)
		}
		if gt.SurfacePressed.A == 0 || gt.SurfacePressed.A == 255 {
			t.Errorf("Dark=%v: SurfacePressed.A = %d，期望半透明", base.Dark, gt.SurfacePressed.A)
		}
		if gt.Surface != sidebarBg(base) {
			t.Errorf("Dark=%v: Surface = %v，期望降级底色 %v", base.Dark, gt.Surface, sidebarBg(base))
		}
	}
}

func TestSidebarTopSpace(t *testing.T) {
	f, tt := newFakeApp(t)
	var got float32

	// 旧版侧边栏始终预留完整 titleBarHeight
	f.liquidGlassSidebar = false
	tt2 := ui.NewTesterWith(func(c *ui.Context) {
		got = f.sidebarTopSpace(c)
	}, 400, 300, ui.TesterOptions{})
	tt2.SetTitleBar(ui.TitleBar{Height: titleBarHeight, Left: 78})
	tt2.Frame()
	if got != titleBarHeight {
		t.Fatalf("旧版侧边栏 topSpace = %v，期望 %v", got, float32(titleBarHeight))
	}

	// 液态玻璃悬浮侧边栏在窗口模式预留 44（给红绿灯底部留出呼吸感）
	f.liquidGlassSidebar = true
	tt2.Frame()
	if got != 44 {
		t.Fatalf("悬浮侧边栏窗口模式 topSpace = %v，期望 44", got)
	}

	// 全屏隐藏红绿灯后收紧顶部留白
	f.isFullScreen = func() bool { return true }
	tt2.SetTitleBar(ui.TitleBar{})
	tt2.Frame()
	if got != 16 {
		t.Fatalf("悬浮侧边栏全屏模式 topSpace = %v，期望 16", got)
	}
	_ = tt
}

func TestSupportsNativeLiquidGlassCallable(t *testing.T) {
	t.Parallel()
	got := supportsNativeLiquidGlass()
	if runtime.GOOS != "darwin" && got {
		t.Fatal("非 macOS 平台不应报告支持原生液态玻璃")
	}
}

func TestHeroSlideshowButtonClicksIntoSlideshow(t *testing.T) {
	f, tt := newFakeApp(t)
	bmp := ui.NewBitmap(image.NewRGBA(image.Rect(0, 0, 160, 100)))
	f.walls = wallpapers{
		dir:      f.cfg.DestDir,
		all:      []string{"/w/hero.jpg"},
		hero:     bmp,
		heroPath: "/w/hero.jpg",
	}
	f.wallsLoadedGen = f.wallsGen
	tt.Frame()

	click(t, tt, "幻灯片")
	tt.Frame()
	if !f.slideOpen {
		t.Fatal("点击概览横幅右上角「幻灯片」按钮应进入幻灯片模式")
	}
}

func TestSidebarCollapseAndFloatingTopNav(t *testing.T) {
	f, _ := newFakeApp(t)
	f.liquidGlassSidebar = true
	tt := ui.NewTesterWith(f.view, 1040, 760, ui.TesterOptions{})
	tt.SetTitleBar(ui.TitleBar{Height: titleBarHeight, Left: 78})
	tt.Frame()

	// 点击收起侧边栏 → 顶部悬浮图标导航可用
	click(t, tt, "收起侧边栏")
	tt.Frame()
	if !f.sidebarCollapsed {
		t.Fatal("点击「收起侧边栏」后 sidebarCollapsed 应为 true")
	}
	click(t, tt, "设置")
	tt.Frame()
	if f.page != pageSettings {
		t.Fatalf("折叠后点击顶部悬浮导航「设置」应切换页面，实际 %q", f.page)
	}
	click(t, tt, "图库")
	tt.Frame()
	if f.page != pageLibrary {
		t.Fatalf("折叠后点击顶部悬浮导航「图库」应切换页面，实际 %q", f.page)
	}

	// 验证状态持久化
	f2, _ := newFakeApp(t)
	f2.cfgPath = f.cfgPath
	f2.loadUIState()
	if !f2.sidebarCollapsed {
		t.Error("侧边栏折叠状态应持久化到 ui_state.json")
	}

	// 点击展开侧边栏恢复
	click(t, tt, "展开侧边栏")
	tt.Frame()
	if f.sidebarCollapsed {
		t.Fatal("点击「展开侧边栏」后 sidebarCollapsed 应为 false")
	}

	// ⌥⌘S 快捷键切换折叠与展开
	tt.Key(ui.Super|ui.Alt, ui.KeyS)
	tt.Frame()
	if !f.sidebarCollapsed {
		t.Fatal("按 ⌥⌘S 应折叠侧边栏")
	}
	tt.Key(ui.Super|ui.Alt, ui.KeyS)
	tt.Frame()
	if f.sidebarCollapsed {
		t.Fatal("再按 ⌥⌘S 应展开侧边栏")
	}
}

func TestExpandedSidebarSeamlessBackground(t *testing.T) {
	// 高饱和橘红色壁纸：若氛围层溢出到侧边栏外部或右侧主体区，像素色差会非常明显
	vivid := image.NewRGBA(image.Rect(0, 0, 64, 40))
	for y := range 40 {
		for x := range 64 {
			vivid.SetRGBA(x, y, color.RGBA{R: 245, G: 95, B: 40, A: 255})
		}
	}
	vividBmp := ui.NewBitmap(vivid)

	diff := func(a, b color.RGBA) int {
		abs := func(v int) int {
			if v < 0 {
				return -v
			}
			return v
		}
		return max(abs(int(a.R)-int(b.R)), max(abs(int(a.G)-int(b.G)), abs(int(a.B)-int(b.B))))
	}

	for _, dark := range []bool{false, true} {
		f, _ := newFakeApp(t)
		f.liquidGlassSidebar = true
		f.page = pageAbout
		f.walls = wallpapers{
			dir:      f.cfg.DestDir,
			hero:     vividBmp,
			heroBlur: vividBmp,
			heroPath: "/w/vivid.jpg",
			thumbs:   map[string]*ui.Bitmap{"/w/vivid.jpg": vividBmp},
			all:      []string{"/w/vivid.jpg"},
		}
		f.wallsLoadedGen = f.wallsGen

		tt := ui.NewTesterWith(f.view, 1040, 760, ui.TesterOptions{Dark: dark})
		tt.SetTitleBar(ui.TitleBar{Height: titleBarHeight, Left: 78})
		tt.Frame()
		tt.Frame()

		out := tt.Image()
		scale := max(out.Bounds().Dx()/1040, 1)
		// 主体区右下角远离侧边栏与卡片的纯背景基准点
		ref := out.RGBAAt(980*scale, 700*scale)

		// 检查侧边栏外围留白（上、左、下）与右侧衔接区（含顶部 ScrollEdge 区域）均与主体背景完全一致
		probes := []struct {
			name string
			x, y int
		}{
			{"侧边栏上方留白", 110, 4},
			{"侧边栏左侧留白", 4, 380},
			{"侧边栏下方留白", 110, 756},
			{"右上衔接处-顶部切线区", sidebarWidth + sidebarInset + 4, 16},
			{"右上衔接处-ScrollEdge区", sidebarWidth + sidebarInset + 20, 28},
			{"右侧紧邻主体区-中部", sidebarWidth + sidebarInset + 6, 380},
			{"右侧原延伸带中段", sidebarWidth + sidebarInset + 60, 700},
		}
		for _, p := range probes {
			got := out.RGBAAt(p.x*scale, p.y*scale)
			if d := diff(got, ref); d > 1 {
				t.Errorf("Dark=%v %s(%d,%d) 像素=%v，与主体背景基准=%v 存在色差 %d", dark, p.name, p.x, p.y, got, ref, d)
			}
		}

		// 确认悬浮侧边栏内部确实透出了壁纸氛围色调（相对背景基准有明显暖色调偏移）
		inside := out.RGBAAt(110*scale, 520*scale)
		if int(inside.R)-int(inside.B) <= int(ref.R)-int(ref.B)+4 {
			t.Errorf("Dark=%v 侧边栏内部像素=%v 未体现暖色壁纸氛围（基准=%v）", dark, inside, ref)
		}
	}
}


