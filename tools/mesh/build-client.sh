#!/bin/bash
# One endpoint per app. No daemon, root access or system VPN is required.
set -euo pipefail
cd "$(dirname "$0")/../.."
lab="$PWD/.build/mesh"
export GOPATH="$lab/go" GOMODCACHE="$lab/go/pkg/mod" GOCACHE="$lab/gocache" TMPDIR="$lab/tmp"
export GOTOOLCHAIN=go1.27.5 GOPROXY=off GOSUMDB=sum.golang.org GOENV=off GOWORK=off GOFLAGS='-mod=readonly -p=8'
mkdir -p "$TMPDIR"
cd network
case "${1:-}" in
  mac) out="$lab/touchmesh-mac"; export GOOS=darwin GOARCH=arm64 ;;
  android) out="$lab/libtouchmesh.so"; export GOOS=android GOARCH=arm64 CGO_ENABLED=0 ;;
  *) echo "Usage: $0 mac|android" >&2; exit 2 ;;
esac
go build -tags ts_omit_logtail -buildmode=pie -ldflags="-s -w" -o "$out" ./cmd/touchmesh
