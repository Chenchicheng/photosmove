package mediaext

import "strings"

var imageExt = map[string]bool{
	".jpg": true, ".jpeg": true, ".png": true, ".heic": true, ".heif": true,
	".gif": true, ".bmp": true, ".webp": true, ".tiff": true, ".tif": true,
	".raw": true, ".dng": true,
}

var videoExt = map[string]bool{
	".mp4": true, ".mov": true, ".avi": true, ".mkv": true, ".3gp": true,
	".wmv": true, ".flv": true, ".m4v": true, ".mpeg": true, ".mpg": true,
}

// IsMedia reports whether name has a syncable photo or video extension.
func IsMedia(name string) bool {
	ext := strings.ToLower(extension(name))
	return imageExt[ext] || videoExt[ext]
}

func extension(name string) string {
	dot := strings.LastIndex(name, ".")
	if dot < 0 {
		return ""
	}
	return name[dot:]
}
