#!/bin/sh
# Builds a release binary and wraps it into an ad-hoc signed app bundle; prints the bundle path.
# Usage: scripts/bundle.sh [--channel dev|release] [--icon <id>] [--no-icon]
#
# Channels (Info.plist key HerdrViewChannel, read by the composition root):
#   dev      default; build/dev/HerdrView Dev.app, bundle id dev.herdrview.HerdrView.dev, no herdrview:// scheme,
#            state in ~/Library/Application Support/HerdrView Dev unless HERDR_VIEW_DIR is set. For agents and tests.
#   release  build/release/HerdrView.app, bundle id dev.herdrview.HerdrView, herdrview:// scheme, hook default
#            directory. Installed by scripts/install.sh only.
# Icons: ids and default in Resources/AppIcons/icons.json; the dev channel adds a DEV badge. Their PNG renderings ship in Resources/AppIcons for the Settings picker.
# CFBundleVersion = commit count of HEAD; HerdrViewCommit = short SHA, suffix -dirty with uncommitted changes.
set -eu
cd "$(dirname "$0")/.."

icon=1
icon_id=$(plutil -extract default raw -o - Resources/AppIcons/icons.json)
channel=dev
while [ $# -gt 0 ]; do
  case $1 in
  --no-icon) icon=0 ;;
  --icon)
    icon_id=${2:-}
    shift
    ;;
  --channel)
    channel=${2:-}
    shift
    ;;
  *)
    echo "bundle.sh: unknown argument $1" >&2
    exit 2
    ;;
  esac
  shift
done
case $channel in
release)
  name=HerdrView
  bundle_id=dev.herdrview.HerdrView
  url_types="<key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>$bundle_id.link</string>
      <key>CFBundleURLSchemes</key><array><string>herdrview</string></array>
    </dict>
  </array>"
  ;;
dev)
  name="HerdrView Dev"
  bundle_id=dev.herdrview.HerdrView.dev
  # herdrview:// links always open the release build.
  url_types=""
  ;;
*)
  echo "bundle.sh: --channel must be dev or release" >&2
  exit 2
  ;;
esac

build_number=$(git rev-list --count HEAD)
commit=$(git rev-parse --short HEAD)
[ -z "$(git status --porcelain --untracked-files=no)" ] || commit="$commit-dirty"

# App product only: the ChatHarness tool fails to resolve HerdrViewUI in release builds and is not shipped.
swift build -c release --product HerdrView
app="build/$channel/$name.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/HerdrView "$app/Contents/MacOS/HerdrView"

# SwiftPM resource bundles (SwiftMath fonts); Bundle.module looks for them in Contents/Resources.
for bundle in .build/release/*.bundle; do cp -R "$bundle" "$app/Contents/Resources/"; done

# Alert sounds, flat in Contents/Resources: UNNotificationSound(named:) looks in the bundle resources, not in subfolders.
cp Resources/Sounds/*.aiff "$app/Contents/Resources/"

# Hook scripts and their installer, so Settings > Integrations works outside the source checkout.
cp -R hooks "$app/Contents/Resources/hooks"
if [ -f scripts/install-hooks.sh ]; then
  mkdir -p "$app/Contents/Resources/scripts"
  cp scripts/install-hooks.sh "$app/Contents/Resources/scripts/"
fi

# App icon: Icon Composer bundle compiled by actool into Assets.car + AppIcon.icns. The bundle is staged as
# AppIcon.icon because actool derives the icon name from the file name. The dev channel gets the amber DEV badge
# (Resources/AppIcons/dev-badge.svg) as the top layer of the front group so both builds stay distinguishable in Dock and Cmd-Tab.
# Every icon of icons.json is also rendered to Resources/AppIcons/<id>.png (ictool, badge included) for the runtime
# picker in Settings; icons.json is copied next to them. Info.plist key HerdrViewIcon names the installed icon.
icon_key=""
# Copies Resources/AppIcons/$1.icon to $2/AppIcon.icon, with the DEV badge on the dev channel.
stage_icon() {
  [ -d "Resources/AppIcons/$1.icon" ] || { echo "bundle.sh: unknown icon $1; see Resources/AppIcons/icons.json" >&2; exit 2; }
  cp -R "Resources/AppIcons/$1.icon" "$2/AppIcon.icon"
  if [ "$channel" = dev ]; then
    cp Resources/AppIcons/dev-badge.svg "$2/AppIcon.icon/Assets/dev-badge.svg"
    python3 -I - "$2/AppIcon.icon/icon.json" <<'PY'
import json, sys
path = sys.argv[1]
spec = json.load(open(path))
# actool allows four groups at most and terminal-night has four, so the badge joins the front group as its top layer.
spec["groups"][0]["layers"].insert(0, {"image-name": "dev-badge.svg", "name": "dev-badge", "glass": False})
json.dump(spec, open(path, "w"), indent=2)
PY
  fi
}
if [ "$icon" = 1 ]; then
  work=$(mktemp -d)
  stage_icon "$icon_id" "$work"
  mkdir "$work/out"
  xcrun actool "$work/AppIcon.icon" --compile "$work/out" --platform macosx --minimum-deployment-target 26.0 \
    --app-icon AppIcon --output-partial-info-plist "$work/partial.plist" >"$work/actool.log" 2>&1 ||
    { cat "$work/actool.log" >&2; exit 1; }
  [ -f "$work/out/Assets.car" ] || { echo "bundle.sh: actool produced no Assets.car" >&2; cat "$work/actool.log" >&2; exit 1; }
  cp "$work"/out/* "$app/Contents/Resources/"
  rm -rf "$work"
  icon_key="<key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>HerdrViewIcon</key><string>$icon_id</string>"

  ictool=$(xcode-select -p)/../Applications/"Icon Composer.app"/Contents/Executables/ictool
  [ -x "$ictool" ] || { echo "bundle.sh: Icon Composer ictool not found at $ictool" >&2; exit 1; }
  mkdir -p "$app/Contents/Resources/AppIcons"
  cp Resources/AppIcons/icons.json "$app/Contents/Resources/AppIcons/"
  for id in $(python3 -I -c 'import json,sys; print(" ".join(i["id"] for i in json.load(open(sys.argv[1]))["icons"]))' Resources/AppIcons/icons.json); do
    work=$(mktemp -d)
    stage_icon "$id" "$work"
    "$ictool" "$work/AppIcon.icon" --export-image --output-file "$app/Contents/Resources/AppIcons/$id.png" \
      --platform macOS --rendition Default --width 512 --height 512 --scale 1 >"$work/ictool.log" 2>&1 ||
      { cat "$work/ictool.log" >&2; exit 1; }
    [ -s "$app/Contents/Resources/AppIcons/$id.png" ] || { echo "bundle.sh: ictool rendered no image for $id" >&2; exit 1; }
    rm -rf "$work"
  done
fi

cat >"$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundleDisplayName</key><string>$name</string>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>CFBundleExecutable</key><string>HerdrView</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>$build_number</string>
  <key>HerdrViewCommit</key><string>$commit</string>
  <key>HerdrViewChannel</key><string>$channel</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  $url_types
  $icon_key
</dict>
</plist>
EOF

# Ad-hoc signature over the whole bundle (resources included); Apple silicon refuses unsigned code.
codesign --force --deep --sign - "$app"
echo "$app"
