$ErrorActionPreference = "Stop"
$go = "C:\Users\10291\AppData\Local\mise\installs\go\1.26.5\bin\go.exe"
if (-not (Test-Path $go)) { $go = "go" }
& $go test ./...
& $go build -o photosmove-desktop.exe ./cmd/photosmove-desktop
