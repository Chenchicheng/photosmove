package index

import (
	"testing"

	"photosmove/desktop/internal/syncdecider"
)

func TestSaveAndReload(t *testing.T) {
	store, err := Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	rec := syncdecider.Record{
		PairID: "p", Present: true, LocalGeneration: 1, RemoteAckedLocalGeneration: 1, AppliedRemoteGeneration: 1,
		AlbumTitles: []string{"Trip"}, Favorite: true, CreationDate: 20,
		Resources:   []syncdecider.Resource{{Role: "file", SHA256: "abc", Size: 3, Filename: "a.jpg"}},
	}
	err = store.SavePair(rec, []SavedResource{{Role: "file", SHA256: "abc", Size: 3, Filename: "a.jpg", RelativePath: "Trip/a.jpg"}}, true)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.SetToken("abcd"); err != nil {
		t.Fatal(err)
	}
	loaded, err := store.Records()
	if err != nil {
		t.Fatal(err)
	}
	if len(loaded) != 1 || loaded[0].PairID != "p" || !loaded[0].Favorite || loaded[0].AlbumTitles[0] != "Trip" {
		t.Fatalf("loaded %#v", loaded)
	}
	device, err := store.Device()
	if err != nil || device.Token != "abcd" || device.Protocol != 1 || device.FolderID == "" {
		t.Fatalf("device %#v %v", device, err)
	}
}
