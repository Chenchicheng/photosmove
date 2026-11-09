package syncdecider

import (
	"sort"
	"strings"
)

const (
	KindLink              = "link"
	KindUpload            = "upload"
	KindImport            = "import"
	KindDeleteDesktop     = "delete_desktop"
	KindDeletePhone       = "delete_phone"
	KindAckDelete         = "ack_delete"
	KindConflictSplit     = "conflict_split"
	KindResurrectPhone    = "resurrect_phone"
	KindResurrectDesktop  = "resurrect_desktop"
	KindMetadata          = "metadata"
	KindReplacePhone      = "replace_phone"
	KindAlign             = "align"
)

// Resource is one file belonging to a pair.
type Resource struct {
	Role     string `json:"role"`
	SHA256   string `json:"sha256"`
	Size     int64  `json:"size"`
	Filename string `json:"filename"`
}

// Record is one side's view of a pair, or a not-yet-paired item when PairID is empty.
type Record struct {
	PairID                     string     `json:"pairId"`
	Present                    bool       `json:"present"`
	LocalGeneration            int64      `json:"localGeneration"`
	RemoteAckedLocalGeneration int64      `json:"remoteAckedLocalGeneration"`
	AppliedRemoteGeneration    int64      `json:"appliedRemoteGeneration"`
	Resources                  []Resource `json:"resources"`
	AlbumTitles                []string   `json:"albumTitles"`
	Favorite                   bool       `json:"favorite"`
	CreationDate               int64      `json:"creationDate"`
	LocalKey                   string     `json:"localKey"`
	UnackedContent             bool       `json:"unackedContent"`
	UnackedDelete              bool       `json:"unackedDelete"`
	DeletedHashes              []string   `json:"deletedHashes"`
}

// Action is one sync step. Bytes move only for upload, import, replace_phone,
// conflict_split, and resurrect actions.
type Action struct {
	Kind        string `json:"kind"`
	PairID      string `json:"pairId"`
	NewPairID   string `json:"newPairId,omitempty"`
	ReboundFrom string `json:"reboundFrom,omitempty"`
	LocalKey    string `json:"localKey,omitempty"`
	Reason      string `json:"reason"`
}

// Decide plans the next session. newID is used only when a pair identity must be created.
func Decide(phone, desktop []Record, newID func() string) []Action {
	if newID == nil {
		newID = func() string { return "" }
	}
	phone = cloneRecords(phone)
	desktop = cloneRecords(desktop)
	usedP := map[int]bool{}
	usedD := map[int]bool{}
	var actions []Action

	for i := range phone {
		if !phone[i].Present || contentKey(phone[i].Resources) == "" {
			continue
		}
		key := contentKey(phone[i].Resources)
		for j := range desktop {
			if usedD[j] || !desktop[j].Present || contentKey(desktop[j].Resources) != key {
				continue
			}
			usedP[i] = true
			usedD[j] = true
			actions = append(actions, linkActions(phone[i], desktop[j], newID)...)
			break
		}
	}

	for i := range phone {
		if usedP[i] || !phone[i].Present || phone[i].PairID != "" {
			continue
		}
		actions = append(actions, Action{Kind: KindUpload, PairID: newID(), LocalKey: phone[i].LocalKey, Reason: "phone_add"})
	}
	for j := range desktop {
		if usedD[j] || !desktop[j].Present || desktop[j].PairID != "" {
			continue
		}
		actions = append(actions, Action{Kind: KindImport, PairID: newID(), LocalKey: desktop[j].LocalKey, Reason: "desktop_add"})
	}

	phoneBy := map[string]Record{}
	desktopBy := map[string]Record{}
	for i := range phone {
		if usedP[i] || phone[i].PairID == "" {
			continue
		}
		phoneBy[phone[i].PairID] = phone[i]
	}
	for j := range desktop {
		if usedD[j] || desktop[j].PairID == "" {
			continue
		}
		desktopBy[desktop[j].PairID] = desktop[j]
	}
	ids := unionKeys(phoneBy, desktopBy)
	for _, id := range ids {
		p, pOK := phoneBy[id]
		d, dOK := desktopBy[id]
		actions = append(actions, decidePair(id, p, pOK, d, dOK, newID)...)
	}
	sort.Slice(actions, func(i, j int) bool {
		if actions[i].Kind != actions[j].Kind {
			return actions[i].Kind < actions[j].Kind
		}
		if actions[i].PairID != actions[j].PairID {
			return actions[i].PairID < actions[j].PairID
		}
		return actions[i].NewPairID < actions[j].NewPairID
	})
	return actions
}

func linkActions(phone, desktop Record, newID func() string) []Action {
	pairID := desktop.PairID
	if pairID == "" {
		pairID = phone.PairID
	}
	if pairID == "" {
		pairID = newID()
	}
	var actions []Action
	rebound := ""
	if phone.PairID != "" && phone.PairID != pairID {
		rebound = phone.PairID
	}
	if phone.PairID != pairID || desktop.PairID != pairID {
		actions = append(actions, Action{Kind: KindLink, PairID: pairID, ReboundFrom: rebound, LocalKey: phone.LocalKey, Reason: "hash_link"})
	}
	if !sameMeta(phone, desktop) {
		actions = append(actions, Action{Kind: KindMetadata, PairID: pairID, Reason: "metadata"})
	}
	if phone.UnackedContent || desktop.UnackedContent || phone.UnackedDelete || desktop.UnackedDelete {
		actions = append(actions, Action{Kind: KindAlign, PairID: pairID, Reason: "hash_match"})
	}
	return actions
}

func decidePair(id string, phone Record, pOK bool, desktop Record, dOK bool, newID func() string) []Action {
	pPresent := pOK && phone.Present
	dPresent := dOK && desktop.Present
	switch {
	case pPresent && dPresent:
		return bothPresent(id, phone, desktop, newID)
	case pPresent && !dPresent:
		if dOK && !desktop.Present {
			return deleteOrResurrect(id, phone.Resources, desktop.DeletedHashes, KindDeletePhone, KindResurrectDesktop)
		}
		return []Action{{Kind: KindUpload, PairID: id, LocalKey: phone.LocalKey, Reason: "phone_add"}}
	case !pPresent && dPresent:
		if pOK && !phone.Present {
			return deleteOrResurrect(id, desktop.Resources, phone.DeletedHashes, KindDeleteDesktop, KindResurrectPhone)
		}
		return []Action{{Kind: KindImport, PairID: id, LocalKey: desktop.LocalKey, Reason: "desktop_add"}}
	default:
		if (pOK && phone.UnackedDelete) || (dOK && desktop.UnackedDelete) {
			return []Action{{Kind: KindAckDelete, PairID: id, Reason: "both_deleted"}}
		}
		return nil
	}
}

func bothPresent(id string, phone, desktop Record, newID func() string) []Action {
	if contentKey(phone.Resources) == contentKey(desktop.Resources) {
		var actions []Action
		if !sameMeta(phone, desktop) {
			actions = append(actions, Action{Kind: KindMetadata, PairID: id, Reason: "metadata"})
		}
		if phone.UnackedContent || desktop.UnackedContent {
			actions = append(actions, Action{Kind: KindAlign, PairID: id, Reason: "hash_match"})
		}
		return actions
	}
	if phone.UnackedContent && desktop.UnackedContent {
		return []Action{{Kind: KindConflictSplit, PairID: id, NewPairID: newID(), Reason: "both_changed"}}
	}
	if phone.UnackedContent {
		return []Action{{Kind: KindUpload, PairID: id, Reason: "phone_replace"}}
	}
	if desktop.UnackedContent {
		return []Action{{Kind: KindReplacePhone, PairID: id, Reason: "desktop_replace"}}
	}
	return []Action{{Kind: KindConflictSplit, PairID: id, NewPairID: newID(), Reason: "drift"}}
}

func deleteOrResurrect(id string, remaining []Resource, deletedHashes []string, deleteKind, resurrectKind string) []Action {
	if len(deletedHashes) == 0 {
		return nil
	}
	if contentKey(remaining) != hashKey(deletedHashes) {
		reason := "delete_vs_modify"
		return []Action{{Kind: resurrectKind, PairID: id, Reason: reason}}
	}
	return []Action{{Kind: deleteKind, PairID: id, Reason: "propagate_delete"}}
}

// HashParts returns the role-qualified content identity parts stored at delete time.
func HashParts(resources []Resource) []string {
	parts := make([]string, 0, len(resources))
	for _, resource := range resources {
		if resource.SHA256 == "" {
			continue
		}
		role := resource.Role
		if role == "" {
			role = "file"
		}
		parts = append(parts, role+":"+strings.ToLower(resource.SHA256))
	}
	sort.Strings(parts)
	return parts
}

func contentKey(resources []Resource) string {
	return strings.Join(HashParts(resources), "|")
}

func hashKey(hashes []string) string {
	parts := append([]string(nil), hashes...)
	for i := range parts {
		parts[i] = strings.ToLower(parts[i])
	}
	sort.Strings(parts)
	return strings.Join(parts, "|")
}

func sameMeta(a, b Record) bool {
	if a.Favorite != b.Favorite || a.CreationDate != b.CreationDate {
		return false
	}
	left := append([]string(nil), a.AlbumTitles...)
	right := append([]string(nil), b.AlbumTitles...)
	sort.Strings(left)
	sort.Strings(right)
	if len(left) != len(right) {
		return false
	}
	for i := range left {
		if left[i] != right[i] {
			return false
		}
	}
	return true
}

func cloneRecords(in []Record) []Record {
	out := make([]Record, len(in))
	copy(out, in)
	return out
}

func unionKeys(left, right map[string]Record) []string {
	seen := map[string]bool{}
	for key := range left {
		seen[key] = true
	}
	for key := range right {
		seen[key] = true
	}
	keys := make([]string, 0, len(seen))
	for key := range seen {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	return keys
}

// ContentKey exposes the pair content identity used for hash linking.
func ContentKey(resources []Resource) string {
	return contentKey(resources)
}
