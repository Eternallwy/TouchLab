#!/bin/bash
# Local-only preview. Device binaries and system networking are untouched.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../.."
root="$PWD"
lab="$root/.build/mesh"
export GOPATH="$lab/go" GOMODCACHE="$lab/go/pkg/mod" GOCACHE="$lab/gocache"
export GOTOOLCHAIN=go1.27.5 GOSUMDB=sum.golang.org GOENV=off GOWORK=off GOFLAGS='-mod=readonly -p=8'
mkdir -p "$GOPATH" "$GOCACHE" "$lab/tmp"
case "${1:-all}" in
    --prepare)
        python3 -B tools/mesh/headscale.py --prepare
        tools/android/build.sh --prepare
        export GOPROXY='https://proxy.golang.org|https://goproxy.cn'
        (cd network && go mod download && go mod verify)
        exit 0 ;;
    all|direct|relay|unit) selection="${1:-all}" ;;
    *) echo "Usage: $0 [--prepare|unit|direct|relay|all]" >&2; exit 2 ;;
esac

# Do not fetch missing dependencies while validating a local setup.
export GOPROXY=off
(
    cd network
    export TMPDIR="$lab/tmp"
    go mod verify
    go test -tags ts_omit_logtail -count=1 ./...
    go vet -tags ts_omit_logtail ./...
    go build -tags ts_omit_logtail -o "$lab/netlab" ./cmd/netlab
    GOOS=android GOARCH=arm64 CGO_ENABLED=0 go build -tags ts_omit_logtail -o "$lab/android-arm64.a" .
)
[[ "$selection" != unit ]] || exit 0
tools/mesh/build-probes.sh
for path in direct relay; do
    [[ "$selection" == all || "$selection" == "$path" ]] || continue
    echo "Testing $path"
    python3 -B tools/mesh/headscale.py --outage -- "$lab/netlab" -path "$path" -outage gesture video pointer burst
done
