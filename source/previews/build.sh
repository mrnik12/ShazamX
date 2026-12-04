#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 ]]; then
    echo 'Usage: bash source/previews/build.sh /path/to/ShazamX_0.5.0_iphoneos-arm.deb' >&2
    exit 2
fi

project=$(cd -- "$(dirname -- "$0")" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
base="$scratch/ShazamX_0.4.1_iphoneos-arm.deb"
curl -fsSL https://mrnik12.github.io/repo/debs/org.legacyshazam.smoke_0.4.1_iphoneos-arm.deb -o "$base"
export THEOS=${THEOS:-/opt/theos}

printf '%s  %s\n' 071c5a9aad8e293c3f0dea24c23f302a228fdc897664218dbd9f78867633f918 "$base" | sha256sum -c -
mkdir "$scratch/tweak"
cp "$project/"{Makefile,Previews.xm,ShazamXPreviews.plist} "$scratch/tweak/"
make -C "$scratch/tweak" stage FINALPACKAGE=1
dpkg-deb -R "$base" "$scratch/package"

settings="$scratch/package/Library/PreferenceLoader/Preferences/ShazamX.plist"
python3 - "$settings" <<'PY'
from pathlib import Path
import plistlib
import sys

path = Path(sys.argv[1])
preferences = plistlib.loads(path.read_bytes())
items = preferences["items"]
if items[-1].get("key") != "RecognitionServer" or "Netrun" not in items[-2].get("footerText", ""):
    raise ValueError("Unexpected server picker in the 0.4.1 preferences")
del items[-2:]
path.write_bytes(plistlib.dumps(preferences, sort_keys=False))
PY

plugins=Library/MobileSubstrate/DynamicLibraries
install -m 0755 "$scratch/tweak/.theos/_/$plugins/ShazamXPreviews.dylib" "$scratch/package/$plugins/"
install -m 0644 "$scratch/tweak/.theos/_/$plugins/ShazamXPreviews.plist" "$scratch/package/$plugins/"
install -m 0644 "$project/control" "$scratch/package/DEBIAN/control"
dpkg-deb --root-owner-group -Zgzip -z9 --build "$scratch/package" "$scratch/rebuilt.deb"
cp "$scratch/rebuilt.deb" "$1"
