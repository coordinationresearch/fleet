#!/bin/bash
# Runs the tests of the collector, heavy, Disk guard, the hooks, the Pipeline's readers and the app. Needs Xcode
# and XcodeGen.
set -euo pipefail
cd "$(dirname "$0")/.."
MAC_LOAD_HOSTS="$PWD/macload/tests/hosts.json" /usr/bin/python3 -m unittest discover -s macload/tests
(cd diskguard && /usr/bin/python3 -m unittest discover -s tests)
/usr/bin/python3 -m unittest discover -s hooks/tests
/usr/bin/python3 -m unittest discover -s scripts/tests
/usr/bin/python3 -m unittest discover -s cloudboard/tests
cd Mac
xcodegen generate --quiet
# The iPhone app's logic, then the app itself, built for the simulator.
swift test --package-path FleetPhone/FleetPhoneKit
xcodebuild -project Fleet.xcodeproj -scheme FleetPhone -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build/dd -quiet CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Fleet.xcodeproj -scheme Fleet -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/dd -quiet test
