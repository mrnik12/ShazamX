#!/usr/bin/env bash
set -euo pipefail

project=$(cd -- "$(dirname -- "$0")" && pwd)
if [[ $# != 1 ]]; then
    echo 'Usage: bash tweak/build.sh /path/to/ShazamX_0.5.0_iphoneos-arm.deb' >&2
    exit 2
fi
base=$1
version=0.6.0
output="ShazamX_${version}_iphoneos-arm.deb"
staging=$(mktemp -d)
trap 'rm -rf -- "$staging"' EXIT
export THEOS=${THEOS:-/opt/theos}
tools="$THEOS/toolchain/linux/iphone/bin"

printf '%s  %s\n' f54ad3b768f8aa833e4515532c471cddab46dfb44784c2cff5ba77225c50e599 "$base" | sha256sum -c -
make -C "$project/compat" stage FINALPACKAGE=1
dpkg-deb -R "$base" "$staging/package"

plugins=Library/MobileSubstrate/DynamicLibraries
rm -- "$staging/package/$plugins/"ShazamXPreviews.{dylib,plist}
install -m 0755 "$project/compat/.theos/_/$plugins/LegacyShazamSmoke.dylib" "$staging/package/$plugins/"
install -m 0644 "$project/compat/LegacyShazamSmoke.plist" "$staging/package/$plugins/"
sed -i -e "s/^Version: .*/Version: $version/" \
    -e 's/^Description: .*/Description: Music recognition and playback improvements for Shazam 5.1.1, 5.5.1 and 7.2.0./' \
    "$staging/package/DEBIAN/control"

dpkg-deb --root-owner-group -Zgzip -z9 --build "$staging/package" "$staging/test.deb"
dpkg-deb -R "$staging/test.deb" "$staging/verified"
diff -qr "$staging/package" "$staging/verified"
dpkg --compare-versions "$version" gt '0.6.0~rc3'
binary="$staging/verified/$plugins/LegacyShazamSmoke.dylib"
file "$binary" | grep 'Mach-O armv7 dynamically linked shared library'
"$tools/llvm-objdump" --macho --private-headers "$binary" > "$staging/headers"
grep -A3 LC_VERSION_MIN_IPHONEOS "$staging/headers" | grep -F 'version 5.0'
"$tools/llvm-nm" -m -u "$binary" > "$staging/imports"
grep -E 'weak external _NSURLIsExcludedFromBackupKey' "$staging/imports"
if grep -E 'NSURLSession|UIActivityViewController|_NSUUID|_libroot' "$staging/imports"; then exit 1; fi
test "$(find "$staging/verified/$plugins" -maxdepth 1 -type f | wc -l)" -eq 2
grep -F 'com.shazam.Shazam' "$staging/verified/$plugins/LegacyShazamSmoke.plist"

cp "$staging/test.deb" "$output"
dpkg-deb -f "$output" Package Version Architecture
sha256sum "$output"
