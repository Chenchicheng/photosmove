# iOS Swipe Sync Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the iPhone swipe-clean app and the LAN desktop agent so one folder and the iPhone library stay mirrored under the confirmed sync rules.

**Architecture:** The desktop Go process owns the folder, SQLite index, and port 53621. A pure `Decide` function plans every sync action. The iPhone app is the client: it pairs with a PIN, exchanges records, transfers 4 MiB chunks, and applies PhotoKit changes only after the desktop delete succeeds when connected.

**Tech Stack:** Go 1.26, `modernc.org/sqlite`, `fsnotify`, `hashicorp/mdns`, SwiftUI, PhotoKit, iOS 16.

---

### Task 1: Decision kernel

**Files:**
- Create: `desktop/internal/pathutil/path.go`
- Create: `desktop/internal/mediaext/ext.go`
- Create: `desktop/internal/partial/resume.go`
- Create: `desktop/internal/syncdecider/decide.go`
- Test: matching `*_test.go` files

- [x] Cover spec sections 5.3, 7.2, 7.3, 7.4, 7.6, and 9 with table tests.
- [x] Run: `go test ./internal/pathutil ./internal/mediaext ./internal/partial ./internal/syncdecider`
- [x] Expected: PASS

### Task 2: Index, scan, HTTP

**Files:**
- Create: `desktop/internal/index/store.go`
- Create: `desktop/internal/scan/scan.go`
- Create: `desktop/internal/server/server.go`
- Test: store, scan, and server tests

- [x] SQLite index under `.photosmove/index.sqlite`, device identity in `.photosmove/device.json`.
- [x] Connected delete renames into trash first and leaves the index unchanged when a rename fails.
- [x] PIN lockout is 5 failures and 10 minutes. Protocol mismatch returns `E_PROTOCOL`.
- [x] Run: `go test ./internal/index ./internal/scan ./internal/server`
- [x] Expected: PASS

### Task 3: Desktop program

**Files:**
- Create: `desktop/cmd/photosmove-desktop/main.go`
- Create: `desktop/internal/ui/ui.go`
- Create: `desktop/build.sh`
- Create: `desktop/build.ps1`

- [x] LAN listen `0.0.0.0:53621`, UI listen `127.0.0.1:53622`.
- [x] Bonjour service `_photosmove-sync._tcp`.
- [x] Folder choice via native dialog, with a typed path as the same operation.

### Task 4: iPhone app

**Files:**
- Create: `ios/PhotosMove/` Swift sources
- Create: `ios/PhotosMove.xcodeproj`
- Create: `ios/build-mac.sh`

- [x] Full photo access gate, Keychain token, local review marks, vertical pager, confirm sheet with the three delete sentences.
- [x] Client speaks the same `/v1` endpoints as the desktop server.
- [x] Mac `xcodebuild` is a separate verification step and does not run on Windows.

### Task 5: Verify

- [x] `go test ./...` in `desktop/`
- [x] Confirm `android/`, `server/`, and `web/` have no sync-protocol edits.
