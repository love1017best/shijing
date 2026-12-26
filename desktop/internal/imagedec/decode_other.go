//go:build !darwin

package imagedec

import "image"

// SystemDecode 只在 macOS 上有（ImageIO），别的平台用纯 Go 解码。
func SystemDecode(string, int) image.Image { return nil }

// SystemEncodeJPEG 只在 macOS 上有（ImageIO），别的平台返回 false 退回纯 Go 编码。
func SystemEncodeJPEG(string, int, int) ([]byte, bool) { return nil, false }

// EncodeRGBAJPEG 只在 macOS 上有（ImageIO），别的平台返回 false 退回纯 Go 编码。
func EncodeRGBAJPEG(*image.RGBA, int) ([]byte, bool) { return nil, false }

// SystemEncodePNG 只在 macOS 上有（ImageIO），别的平台返回 false 退回纯 Go 编码。
func SystemEncodePNG(string) ([]byte, bool) { return nil, false }
