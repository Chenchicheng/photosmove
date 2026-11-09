package partial

import "testing"

func TestResume(t *testing.T) {
	chunk := ChunkSize
	cases := []struct {
		name      string
		partial   int64
		confirmed int64
		total     int64
		ok        bool
		offset    int64
		restart   bool
	}{
		{"continue at chunk boundary", chunk, chunk, chunk * 3, true, chunk, false},
		{"hash mismatch restarts", chunk, chunk, chunk * 3, false, 0, true},
		{"short write restarts", chunk + 10, chunk + 10, chunk * 3, true, 0, true},
		{"length mismatch restarts", chunk, chunk * 2, chunk * 3, true, 0, true},
		{"complete short file finalizes", 100, 100, 100, true, 100, false},
		{"complete file with bad hash restarts", 100, 100, 100, false, 0, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			offset, restart := Resume(tc.partial, tc.confirmed, tc.total, tc.ok)
			if offset != tc.offset || restart != tc.restart {
				t.Fatalf("got offset=%d restart=%v", offset, restart)
			}
		})
	}
}
