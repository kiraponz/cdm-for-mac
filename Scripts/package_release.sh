#!/bin/zsh
set -euo pipefail

script_dir=${0:A:h}
project_dir=${script_dir:h}
info_plist="$project_dir/CDMForMac/Info.plist"
derived_data="$project_dir/DerivedData"
release_app="$derived_data/Build/Products/Release/CDM for Mac.app"
dist_dir="$project_dir/dist"

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info_plist")
build_number=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info_plist")
archive_name="CDM-for-Mac-$version.zip"

cd "$project_dir"

xcodebuild \
  -project CDMForMac.xcodeproj \
  -scheme CDMForMac \
  -configuration Release \
  -derivedDataPath "$derived_data" \
  -destination 'generic/platform=macOS' \
  ARCHS='x86_64 arm64' \
  ONLY_ACTIVE_ARCH=NO \
  build

architectures=$(lipo -archs "$release_app/Contents/MacOS/CDM for Mac")
if [[ " $architectures " != *" x86_64 "* || " $architectures " != *" arm64 "* ]]; then
  print -u2 "Universal binary verification failed: $architectures"
  exit 1
fi

codesign --verify --deep --strict "$release_app"

release_temp_dir=$(mktemp -d "${TMPDIR:-/tmp}/cdm-release.XXXXXX")
trap 'rm -rf "$release_temp_dir"' EXIT

payload_dir="$release_temp_dir/CDM for Mac $version"
mkdir -p "$payload_dir" "$dist_dir"
ditto "$release_app" "$payload_dir/CDM for Mac.app"
cp "$project_dir/LICENSE" "$payload_dir/LICENSE"
cp "$project_dir/RELEASE_README.txt" "$payload_dir/README.txt"
cp "$project_dir/CDMForMac/Acknowledgements.txt" "$payload_dir/ACKNOWLEDGEMENTS.txt"

temporary_archive="$release_temp_dir/$archive_name"
ditto -c -k --sequesterRsrc --keepParent "$payload_dir" "$temporary_archive"
mv -f "$temporary_archive" "$dist_dir/$archive_name"

cd "$dist_dir"
shasum -a 256 "$archive_name" > "$archive_name.sha256"
shasum -a 256 -c "$archive_name.sha256" >/dev/null

print "Created CDM for Mac $version (Build $build_number)"
print "Architectures: $architectures"
print "Archive: $dist_dir/$archive_name"
print "Checksum: $dist_dir/$archive_name.sha256"
