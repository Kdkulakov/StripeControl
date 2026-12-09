#!/bin/bash
set -euo pipefail

root="$(cd -- "$(dirname -- "$0")/.." && pwd)"
output="${1:-$root/release}"
if [[ $# -gt 0 ]]; then shift; fi
mkdir -p -- "$output"
output="$(cd -- "$output" && pwd)"

work="$(mktemp -d /private/tmp/stripecontrol-release.XXXXXX)"
trap 'rm -rf -- "$work"' EXIT

source_dir="$work/StripeControl"
files=(
    .gitignore
    LICENSE
    README.md
    images/stripecontrol-touch-bar.png
    StripeControl.xcodeproj/project.pbxproj
    StripeControl.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
    StripeControl.xcodeproj/xcshareddata/xcschemes/StripeControl.xcscheme
    StripeControl/AppIcon.icns
    StripeControl/Info.plist
    StripeControl/TouchBarBridge.h
    StripeControl/TouchBarBridge.m
    scripts/package-release.sh
    scripts/embed-tunnel-client.sh
)
for source in "$root"/StripeControl/*.swift; do
    files+=("${source#"$root/"}")
done
for directory in images StripeControl StripeControl.xcodeproj StripeControl.xcodeproj/xcshareddata \
    StripeControl.xcodeproj/xcshareddata/xcschemes scripts; do
    [[ -d "$root/$directory" && ! -L "$root/$directory" ]] || exit 1
done
for file in "${files[@]}"; do
    if [[ ! -f "$root/$file" || -L "$root/$file" ]]; then
        printf 'Expected a regular source file at %s\n' "$file" >&2
        exit 1
    fi
    mkdir -p -- "$source_dir/$(dirname -- "$file")"
    /bin/cp -X "$root/$file" "$source_dir/$file"
done

xcodebuild -project "$source_dir/StripeControl.xcodeproj" -scheme StripeControl \
    -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$work/DerivedData" \
    'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO \
    DEBUG_INFORMATION_FORMAT=dwarf GCC_GENERATE_DEBUGGING_SYMBOLS=NO \
    SWIFT_GENERATE_DEBUGGING_SYMBOLS=NO DEPLOYMENT_POSTPROCESSING=YES \
    STRIP_INSTALLED_PRODUCT=YES CONFIGURATION_BUILD_DIR="$work/products" \
    "$@" build

app="$work/products/StripeControl.app"
/usr/bin/codesign --verify --deep --strict "$app"
icon="$(/usr/bin/plutil -extract CFBundleIconFile raw "$app/Contents/Info.plist")"
[[ -f "$app/Contents/Resources/$icon" ]] || exit 1
for executable in "$app/Contents/MacOS/StripeControl" "$app/Contents/Helpers/tunnel-client"; do
    architectures=" $(/usr/bin/lipo -archs "$executable") "
    if [[ "$architectures" != *" arm64 "* || "$architectures" != *" x86_64 "* ]]; then
        printf '%s must contain both macOS architectures, got:%s\n' "$executable" "$architectures" >&2
        exit 1
    fi
done
version="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
source_zip="StripeControl-$version-source.zip"
app_zip="StripeControl-$version-macOS-local-test.zip"

archives="$(mktemp -d "$output/.pack.XXXXXX")"
trap 'rm -rf -- "$work" "$archives"' EXIT
(cd "$work" && /usr/bin/zip -q -X -r "$archives/$source_zip" StripeControl)
/bin/cp -X "$source_dir/LICENSE" "$work/products/LICENSE"
(cd "$work/products" && /usr/bin/zip -q -X -r "$archives/$app_zip" StripeControl.app LICENSE)
(cd "$archives" && /usr/bin/shasum -a 256 "$source_zip" "$app_zip" > SHA256SUMS)
/bin/mv -f -- "$archives/$source_zip" "$archives/$app_zip" "$archives/SHA256SUMS" "$output/"

printf 'Source and local-test archives are in %s\n' "$output"
