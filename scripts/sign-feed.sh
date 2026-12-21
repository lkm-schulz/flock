#!/bin/bash
set -euo pipefail
tools=$1
key=$2
dir=$3
tag=$4
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
prefix="https://github.com/lkm-schulz/flock/releases/download/$tag/"
"$tools/generate_appcast" --ed-key-file "$key" --maximum-deltas 0 \
    --download-url-prefix "$prefix" --embed-release-notes "$dir"
feed="$dir/appcast.xml"
"$tools/sign_update" --ed-key-file "$key" --verify "$feed"
signature=$(python3 - "$feed" "$prefix" "$dir/backend-build" <<'PY'
import re
import sys
from pathlib import Path
import xml.etree.ElementTree as ET

feed, prefix, metadata = sys.argv[1:]
build = Path(metadata).read_text().strip()
if not re.fullmatch(r"[a-f0-9]{64}", build):
    sys.exit("appcast: invalid backend build")
entry = ET.parse(feed).find("./channel/item/enclosure")
if entry is None or entry.get("url") != prefix + "Flock.dmg":
    sys.exit("appcast: unexpected download URL")
# Preserve Sparkle namespaces and CDATA when extending the first item.
path = Path(feed)
xml = path.read_text().replace("<item>", f"<item>\n            <flockBackendBuild>{build}</flockBackendBuild>", 1)
if ET.fromstring(xml).findtext("./channel/item/flockBackendBuild") != build:
    sys.exit("appcast: missing backend build")
path.write_text(xml)
print(entry.attrib["{http://www.andymatuschak.org/xml-namespaces/sparkle}edSignature"])
PY
)
"$tools/sign_update" --ed-key-file "$key" --verify "$dir/Flock.dmg" "$signature"
"$tools/sign_update" --ed-key-file "$key" "$feed"
"$tools/sign_update" --ed-key-file "$key" --verify "$feed"
