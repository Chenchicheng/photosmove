package pathutil

import "testing"

func TestSanitizeAlbum(t *testing.T) {
	cases := map[string]string{
		"  Trip  ": "Trip",
		".hidden":  "hidden",
		"...":      "Album",
		"":         "Album",
		"a/b":      "a_b",
		"a\\b:c":   "a_b_c",
		"li\nne":    "li_ne",
	}
	for in, want := range cases {
		if got := SanitizeAlbum(in); got != want {
			t.Fatalf("SanitizeAlbum(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestPrimaryAlbum(t *testing.T) {
	if got := PrimaryAlbum(nil); got != "Recents" {
		t.Fatalf("empty primary = %q", got)
	}
	if got := PrimaryAlbum([]string{"Zoo", "Alpha"}); got != "Alpha" {
		t.Fatalf("primary = %q", got)
	}
}

func TestRejectTraversal(t *testing.T) {
	if _, err := SanitizeFilename("../x.jpg"); err == nil {
		t.Fatal("accepted traversal")
	}
	if _, err := SanitizeFilename("a/b.jpg"); err == nil {
		t.Fatal("accepted separator")
	}
	if _, err := JoinRelative("Trip", "../x.jpg"); err == nil {
		t.Fatal("join accepted traversal")
	}
	rel, err := JoinRelative("Trip", "img.jpg")
	if err != nil || rel != "Trip/img.jpg" {
		t.Fatalf("join = %q, %v", rel, err)
	}
}

func TestCollisionAndConflictNames(t *testing.T) {
	if got := CollisionName("img.jpg", "abcdef123456"); got != "img-abcdef12.jpg" {
		t.Fatalf("collision = %q", got)
	}
	if got := PhoneConflictName("img.jpg", "0123456789abcdef"); got != "img.phone-01234567.jpg" {
		t.Fatalf("conflict = %q", got)
	}
	if got := CollisionName("noext", "abcdef123456"); got != "noext-abcdef12" {
		t.Fatalf("collision no ext = %q", got)
	}
}
