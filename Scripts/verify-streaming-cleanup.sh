#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
temporary_directory=$(mktemp -d)
trap 'rm -rf "$temporary_directory"' EXIT
swiftc Sources/macino/StreamHub.swift Sources/macino/HTTPStreamServer.swift Sources/macino/Profiles.swift \
  Tests/StreamingCleanup/Stubs.swift Tests/StreamingCleanup/FrameRateChecks.swift Tests/StreamingCleanup/main.swift \
  -o "$temporary_directory/check"
"$temporary_directory/check"
