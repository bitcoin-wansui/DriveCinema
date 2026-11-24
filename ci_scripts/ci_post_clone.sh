#!/bin/sh
set -eu
cd "$CI_PRIMARY_REPOSITORY_PATH"
# Both local binary packages are resolved by Xcode, including the Mac target.
python3 Scripts/setup_dependencies.py --platform ios
python3 Scripts/setup_dependencies.py --platform macos
/usr/bin/plutil -lint Config/Info.plist maxuse/PrivacyInfo.xcprivacy
test -f maxuse.xcodeproj/xcshareddata/xcschemes/maxuse.xcscheme
printf '%s\n' 'DriveCinema dependencies and release configuration are ready.'
