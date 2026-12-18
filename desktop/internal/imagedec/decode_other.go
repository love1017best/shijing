//go:build !darwin

package imagedec

import "image"

// SystemDecode 只在 macOS 上有（ImageIO），别的平台用纯 Go 解码。
func SystemDecode(string, int) image.Image { return nil }
