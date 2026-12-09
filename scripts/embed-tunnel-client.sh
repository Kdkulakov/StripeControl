#!/bin/bash
set -euo pipefail

version=v0.0.22
cache="${STRIPECONTROL_TUNNEL_CACHE_DIR:-$DERIVED_FILE_DIR/tunnel-client-$version}"
helpers="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
licenses="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/TunnelClientLicenses"
mkdir -p "$cache" "$helpers" "$licenses"
work=$(mktemp -d "$DERIVED_FILE_DIR/tunnel-client-build.XXXXXX")
trap 'rm -rf -- "$work"' EXIT

prepare() {
    local arch=$1 checksum=$2 archive="$cache/$1.zip" name="tunnel-client-$version-darwin-$1.zip"
    if ! printf '%s  %s\n' "$checksum" "$archive" | /usr/bin/shasum -a 256 -c -s 2>/dev/null; then
        /usr/bin/curl --fail --silent --show-error --location --retry 2 --connect-timeout 15 --max-time 120 \
            "https://github.com/openai/tunnel-client/releases/download/$version/$name" -o "$work/$arch.zip"
        printf '%s  %s\n' "$checksum" "$work/$arch.zip" | /usr/bin/shasum -a 256 -c -s
        mv -f "$work/$arch.zip" "$archive"
    fi
    local member
    member=$(/usr/bin/unzip -Z1 "$archive" | /usr/bin/awk '/(^|\/)tunnel-client$/ { print }')
    [[ -n "$member" && "$member" != *$'\n'* ]]
    /usr/bin/unzip -p "$archive" "$member" > "$work/tunnel-client-$arch"
}

prepare arm64 85541db39120f94203903ee81dffc941d26b1d26b3106c4c0721f1e1d44f2d6a
prepare amd64 22a3988cf5f6dd51d122a677fadc95b628256ae176be508919685ca134930b02

for notice in LICENSE NOTICE "tunnel-client-$version-darwin-arm64-licenses.txt"; do
    /usr/bin/unzip -p "$cache/arm64.zip" "$notice" > "$licenses/$notice"
done
notice="tunnel-client-$version-darwin-amd64-licenses.txt"
/usr/bin/unzip -p "$cache/amd64.zip" "$notice" > "$licenses/$notice"

/usr/bin/lipo -create "$work/tunnel-client-arm64" "$work/tunnel-client-amd64" -output "$work/tunnel-client"
chmod 755 "$work/tunnel-client"
signing=(--force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}")
if [[ "${ENABLE_HARDENED_RUNTIME:-NO}" == YES ]]; then signing+=(--options runtime); fi
/usr/bin/codesign "${signing[@]}" "$work/tunnel-client"
mv -f "$work/tunnel-client" "$helpers/tunnel-client"
