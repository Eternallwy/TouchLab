#!/bin/bash
# Local isolated TL5 pilot. Does not read the user's Keychain or SSH settings.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../.."
lab="$PWD/.build/mesh"
mkdir -p "$lab/tmp"
export GOPATH="$lab/go" GOMODCACHE="$lab/go/pkg/mod" GOCACHE="$lab/gocache" TMPDIR="$lab/tmp"
export GOTOOLCHAIN=go1.27.5 GOPROXY=off GOSUMDB=sum.golang.org GOENV=off GOWORK=off GOFLAGS='-mod=readonly -p=8'
(cd network && go test -c -tags ts_omit_logtail,mesh_sessionlab -o "$lab/sessionlab.test" ./cmd/touchmesh)
xcrun swiftc -swift-version 5 -target arm64-apple-macosx15.0 -module-cache-path "$lab/pairing-swift-cache" \
    -D PAIRING_SERVICE_TEST mac/Sources/PairingServiceClient.swift tools/mesh/PairingServiceCheck.swift \
    -o "$lab/pairinghost-test"
python3 -B tools/mesh/pairing_check.py
