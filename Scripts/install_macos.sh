#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"
if [[ $# -gt 1 ]]; then
    echo "Usage: $0 [installation directory]" >&2
    exit 1
fi
if [[ $# -eq 1 ]]; then
    install_dir="$1"
elif [[ -w /Applications ]]; then
    install_dir=/Applications
else
    install_dir="$HOME/Applications"
fi
python3 Scripts/setup_dependencies.py --platform macos
xcodebuild build -project maxuse.xcodeproj -scheme maxuseMac \
    -configuration Release -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath .build/xcode-macos
source_app="$project_root/.build/xcode-macos/Build/Products/Release/DriveCinema.app"
codesign --verify --deep --strict "$source_app"
mkdir -p "$install_dir"
stage_dir="$(mktemp -d "$install_dir/.DriveCinema-install.XXXXXX")"
trap 'rm -rf "$stage_dir"' EXIT
ditto "$source_app" "$stage_dir/DriveCinema.app"
codesign --verify --deep --strict "$stage_dir/DriveCinema.app"
# Keep exactly one installed copy: the previous app is only held until the new one is in place.
if [[ -e "$install_dir/DriveCinema.app" ]]; then
    mv "$install_dir/DriveCinema.app" "$stage_dir/DriveCinema-previous.app"
fi
if ! mv "$stage_dir/DriveCinema.app" "$install_dir/DriveCinema.app"; then
    [[ -e "$stage_dir/DriveCinema-previous.app" ]] && mv "$stage_dir/DriveCinema-previous.app" "$install_dir/DriveCinema.app"
    exit 1
fi
# Earlier versions of this script kept every replaced app; those copies show up as extra DriveCinema apps.
rm -rf "$HOME/Library/Application Support/DriveCinema/InstallBackups"
# The Release build product is another launchable copy that Spotlight lists; the installed app replaces it.
rm -rf "$source_app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$install_dir/DriveCinema.app" >/dev/null 2>&1 || true
echo "Installed: $install_dir/DriveCinema.app"
