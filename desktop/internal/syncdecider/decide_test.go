package syncdecider

import "testing"

func res(role, hash string) Resource {
	return Resource{Role: role, SHA256: hash, Size: 10, Filename: role + ".bin"}
}

func ids() func() string {
	n := 0
	return func() string {
		n++
		return "new-id"
	}
}

func has(actions []Action, kind, pairID, reason string) bool {
	for _, action := range actions {
		if action.Kind == kind && action.PairID == pairID && (reason == "" || action.Reason == reason) {
			return true
		}
	}
	return false
}

func TestHashLinkDoesNotTransfer(t *testing.T) {
	phone := []Record{{Present: true, Resources: []Resource{res("file", "aaa")}, AlbumTitles: []string{"Trip"}}}
	desktop := []Record{{PairID: "p1", Present: true, Resources: []Resource{res("file", "aaa")}}}
	actions := Decide(phone, desktop, ids())
	if has(actions, KindUpload, "p1", "") || has(actions, KindImport, "p1", "") {
		t.Fatalf("transferred linked bytes: %#v", actions)
	}
	if !has(actions, KindLink, "p1", "hash_link") {
		t.Fatalf("missing link: %#v", actions)
	}
}

func TestLivePhotoNeedsBothHashes(t *testing.T) {
	phone := []Record{{PairID: "live", Present: true, Resources: []Resource{res("image", "aaa"), res("pairedVideo", "bbb")}}}
	desktop := []Record{{PairID: "still", Present: true, Resources: []Resource{res("file", "aaa")}}}
	actions := Decide(phone, desktop, ids())
	if has(actions, KindLink, "still", "") || has(actions, KindLink, "live", "") {
		t.Fatalf("linked incomplete live photo: %#v", actions)
	}
}

func TestConvertedHEICDoesNotLink(t *testing.T) {
	phone := []Record{{Present: true, Resources: []Resource{res("file", "heic-hash")}}}
	desktop := []Record{{Present: true, Resources: []Resource{res("file", "jpg-hash")}}}
	actions := Decide(phone, desktop, ids())
	if has(actions, KindLink, "new-id", "") {
		t.Fatalf("fuzzy linked different bytes: %#v", actions)
	}
	uploads := 0
	imports := 0
	for _, action := range actions {
		if action.Kind == KindUpload {
			uploads++
		}
		if action.Kind == KindImport {
			imports++
		}
	}
	if uploads != 1 || imports != 1 {
		t.Fatalf("want one upload and one import, got %#v", actions)
	}
}

func TestPhoneAddAndDesktopAdd(t *testing.T) {
	actions := Decide(
		[]Record{{PairID: "p-phone", Present: true, Resources: []Resource{res("file", "aaa")}}},
		[]Record{{PairID: "p-desk", Present: true, Resources: []Resource{res("file", "bbb")}}},
		ids(),
	)
	if !has(actions, KindUpload, "p-phone", "phone_add") {
		t.Fatalf("missing phone add: %#v", actions)
	}
	if !has(actions, KindImport, "p-desk", "desktop_add") {
		t.Fatalf("missing desktop add: %#v", actions)
	}
}

func TestPropagateDeleteAndAckBoth(t *testing.T) {
	phoneDeleted := Record{PairID: "p", Present: false, UnackedDelete: true, DeletedHashes: []string{"file:aaa"}}
	desktopSame := Record{PairID: "p", Present: true, Resources: []Resource{res("file", "aaa")}}
	actions := Decide([]Record{phoneDeleted}, []Record{desktopSame}, ids())
	if !has(actions, KindDeleteDesktop, "p", "propagate_delete") {
		t.Fatalf("delete desktop: %#v", actions)
	}

	desktopDeleted := Record{PairID: "q", Present: false, UnackedDelete: true, DeletedHashes: []string{"file:bbb"}}
	phoneSame := Record{PairID: "q", Present: true, Resources: []Resource{res("file", "bbb")}}
	actions = Decide([]Record{phoneSame}, []Record{desktopDeleted}, ids())
	if !has(actions, KindDeletePhone, "q", "propagate_delete") {
		t.Fatalf("delete phone: %#v", actions)
	}

	actions = Decide(
		[]Record{{PairID: "r", Present: false, UnackedDelete: true, DeletedHashes: []string{"file:ccc"}}},
		[]Record{{PairID: "r", Present: false, UnackedDelete: true, DeletedHashes: []string{"file:ccc"}}},
		ids(),
	)
	if !has(actions, KindAckDelete, "r", "both_deleted") {
		t.Fatalf("ack both: %#v", actions)
	}
}

func TestBothChangedKeepsBoth(t *testing.T) {
	phone := Record{PairID: "p", Present: true, UnackedContent: true, Resources: []Resource{res("file", "phone")}}
	desktop := Record{PairID: "p", Present: true, UnackedContent: true, Resources: []Resource{res("file", "desk")}}
	actions := Decide([]Record{phone}, []Record{desktop}, ids())
	if !has(actions, KindConflictSplit, "p", "both_changed") {
		t.Fatalf("conflict: %#v", actions)
	}
	if actions[0].NewPairID == "" || actions[0].NewPairID == "p" {
		t.Fatalf("new pair id not assigned: %#v", actions)
	}
}

func TestDeleteVersusModify(t *testing.T) {
	phoneDeleted := Record{PairID: "p", Present: false, UnackedDelete: true, DeletedHashes: []string{"file:old"}}
	desktopEdited := Record{PairID: "p", Present: true, UnackedContent: true, Resources: []Resource{res("file", "new")}}
	actions := Decide([]Record{phoneDeleted}, []Record{desktopEdited}, ids())
	if !has(actions, KindResurrectPhone, "p", "delete_vs_modify") {
		t.Fatalf("resurrect phone: %#v", actions)
	}
	if has(actions, KindDeleteDesktop, "p", "") {
		t.Fatalf("deleted modified desktop copy: %#v", actions)
	}

	desktopDeleted := Record{PairID: "q", Present: false, UnackedDelete: true, DeletedHashes: []string{"file:old"}}
	phoneEdited := Record{PairID: "q", Present: true, UnackedContent: true, Resources: []Resource{res("file", "new")}}
	actions = Decide([]Record{phoneEdited}, []Record{desktopDeleted}, ids())
	if !has(actions, KindResurrectDesktop, "q", "delete_vs_modify") {
		t.Fatalf("resurrect desktop: %#v", actions)
	}
}

func TestMissingDeleteHashDoesNotDeleteOtherSide(t *testing.T) {
	actions := Decide(
		[]Record{{PairID: "p", Present: false, UnackedDelete: true}},
		[]Record{{PairID: "p", Present: true, Resources: []Resource{res("file", "aaa")}}},
		ids(),
	)
	if len(actions) != 0 {
		t.Fatalf("deleted without hashes: %#v", actions)
	}
}

func TestMetadataPhoneWinsWithoutBytes(t *testing.T) {
	phone := Record{PairID: "p", Present: true, Favorite: true, Resources: []Resource{res("file", "aaa")}, AlbumTitles: []string{"Trip"}}
	desktop := Record{PairID: "p", Present: true, Resources: []Resource{res("file", "aaa")}}
	actions := Decide([]Record{phone}, []Record{desktop}, ids())
	if !has(actions, KindMetadata, "p", "metadata") {
		t.Fatalf("metadata: %#v", actions)
	}
	for _, action := range actions {
		if action.Kind == KindUpload || action.Kind == KindImport || action.Kind == KindReplacePhone {
			t.Fatalf("metadata moved bytes: %#v", actions)
		}
	}
}

func TestRepeatDecideIsEmpty(t *testing.T) {
	record := Record{
		PairID: "p", Present: true, LocalGeneration: 1, RemoteAckedLocalGeneration: 1, AppliedRemoteGeneration: 1,
		Resources: []Resource{res("file", "aaa")}, AlbumTitles: []string{"Trip"}, CreationDate: 10,
	}
	actions := Decide([]Record{record}, []Record{record}, ids())
	if len(actions) != 0 {
		t.Fatalf("repeat produced work: %#v", actions)
	}
}

func TestDesktopReplaceKeepsPairID(t *testing.T) {
	phone := Record{PairID: "p", Present: true, Resources: []Resource{res("file", "old")}}
	desktop := Record{PairID: "p", Present: true, UnackedContent: true, Resources: []Resource{res("file", "new")}}
	actions := Decide([]Record{phone}, []Record{desktop}, ids())
	if !has(actions, KindReplacePhone, "p", "desktop_replace") {
		t.Fatalf("replace phone: %#v", actions)
	}
}

func TestRebindUsesDesktopPairID(t *testing.T) {
	phone := Record{PairID: "phone-id", Present: true, Resources: []Resource{res("file", "aaa")}}
	desktop := Record{PairID: "desk-id", Present: true, Resources: []Resource{res("file", "aaa")}}
	actions := Decide([]Record{phone}, []Record{desktop}, ids())
	if !has(actions, KindLink, "desk-id", "hash_link") {
		t.Fatalf("rebind: %#v", actions)
	}
	if actions[0].ReboundFrom != "phone-id" && !containsRebound(actions, "phone-id") {
		t.Fatalf("rebound from missing: %#v", actions)
	}
}

func containsRebound(actions []Action, from string) bool {
	for _, action := range actions {
		if action.ReboundFrom == from {
			return true
		}
	}
	return false
}

func TestUnpairedDesktopFileImportsWithoutDeleting(t *testing.T) {
	actions := Decide(nil, []Record{{PairID: "old", Present: true, Resources: []Resource{res("file", "aaa")}}}, ids())
	if !has(actions, KindImport, "old", "desktop_add") {
		t.Fatalf("import existing desktop file: %#v", actions)
	}
	if has(actions, KindDeleteDesktop, "old", "") {
		t.Fatalf("deleted desktop file the new phone does not have: %#v", actions)
	}
}
