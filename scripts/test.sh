#!/bin/bash
# Runs the tests of the collector, heavy, Disk guard, the hooks and the app. Needs Xcode and XcodeGen.
set -euo pipefail
cd "$(dirname "$0")/.."
MAC_LOAD_HOSTS="$PWD/macload/tests/hosts.json" /usr/bin/python3 -m unittest discover -s macload/tests
(cd diskguard && /usr/bin/python3 -m unittest discover -s tests)
/usr/bin/python3 -m unittest discover -s hooks/tests
cd Mac
xcodegen generate --quiet
xcodebuild -project Fleet.xcodeproj -scheme Fleet -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/dd -quiet test
