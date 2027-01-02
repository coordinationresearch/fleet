#!/bin/bash
# Runs the tests of the collector, heavy, Disk guard, the hooks, the Pipeline's readers, the app and its launcher. Needs
# Xcode and XcodeGen. The launcher's run on macOS 26 and later; an older Mac builds the launcher and says it skipped them.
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
if [ "$(sw_vers -productVersion | cut -d. -f1)" -lt 26 ]; then
  echo "Skipped the launcher's tests: they need macOS 26, and this Mac has $(sw_vers -productVersion). Every other test passed."
  exit 0
fi
cd ../Launcher
xcodegen generate --quiet --spec public.yml
xcodebuild -project FleetLauncher.xcodeproj -scheme FleetLauncher -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/dd -quiet test
