package mediaext

import "testing"

func TestIsMedia(t *testing.T) {
	allowed := []string{"a.JPG", "a.jpeg", "a.png", "a.heic", "a.heif", "a.gif", "a.bmp", "a.webp", "a.tiff", "a.tif", "a.raw", "a.dng", "a.mp4", "a.mov", "a.avi", "a.mkv", "a.3gp", "a.wmv", "a.flv", "a.m4v", "a.mpeg", "a.mpg"}
	for _, name := range allowed {
		if !IsMedia(name) {
			t.Fatalf("expected media: %s", name)
		}
	}
	rejected := []string{"a.svg", "a.aae", "a.xmp", "a.txt", "a.partial", "manifest.json"}
	for _, name := range rejected {
		if IsMedia(name) {
			t.Fatalf("expected rejected: %s", name)
		}
	}
}
