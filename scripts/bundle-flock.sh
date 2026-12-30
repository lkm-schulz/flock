#!/bin/sh
# Internal staging step. Pass an installed app only for GUI-only builds.
set -eu
cd "$(dirname "$0")/.."
stage=$1
bin=$2
version=$3
build_number=$4
identity=$5
app=${6-}
install_id=${8-}
. scripts/flock-installation.sh
service=Contents/Helpers/FlockService.app
helper=$service/Contents/MacOS/flockd
plist=Contents/Library/LaunchAgents/$label.plist

sign_bundle() {
    case "$identity" in
        "Developer ID Application: "*) codesign --force --options runtime --timestamp --sign "$identity" "$1" ;;
        *) codesign --force --sign "$identity" "$1" ;;
    esac
}

inputs=${7-}
if [ -n "$app" ]; then
    backend=$(plutil -extract FlockBackendBuild raw -o - "$app/$service/Contents/Info.plist" 2>/dev/null || echo development)
elif [ -n "$inputs" ]; then
    # Rebuilding after a revert creates a different registration even with identical sources.
    backend=$(printf '%s:%s' "$inputs" "$build_number" | shasum -a 256 | cut -d' ' -f1)
else
    backend=development
fi
protocol=$("$bin/Flock" --protocol-version)
if [ -n "$app" ]; then
    if [ "$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist")" != "$bundle_id" ] ||
        [ "$(plutil -extract CFBundleIdentifier raw -o - "$app/$service/Contents/Info.plist")" != "$label" ]; then
        echo "$app: cannot reuse a background service from another installation" >&2
        exit 1
    fi
    current=$(plutil -extract FlockProtocolVersion raw -o - "$app/Contents/Info.plist" 2>/dev/null || true)
    if [ "$current" != "$protocol" ] || [ ! -x "$app/$helper" ]; then
        echo "Flock: incompatible background service, install with --manager" >&2
        exit 1
    fi
fi
bundle=$stage/Flock.app
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Library/LaunchAgents"
cp "$bin/Flock" "$bundle/Contents/MacOS/Flock"
framework=$bundle/Contents/Frameworks/Sparkle.framework
mkdir -p "$bundle/Contents/Frameworks"
ditto "$bin/Sparkle.framework" "$framework"
for component in Autoupdate Updater.app XPCServices/Downloader.xpc XPCServices/Installer.xpc; do
    sign_bundle "$framework/Versions/Current/$component"
done
sign_bundle "$framework"
mkdir -p "$bundle/Contents/Resources/bin"
cat > "$bundle/Contents/Resources/bin/flock" <<'COMMAND'
#!/bin/sh
launcher=$0
if [ -L "$launcher" ]; then launcher=$(/usr/bin/readlink "$launcher") || exit 1; fi
exec "${launcher%/*}/../../Helpers/FlockService.app/Contents/MacOS/flockd" --launch "$@"
COMMAND
chmod +x "$bundle/Contents/Resources/bin/flock"
cp -R "$bin/SwiftMath_SwiftMath.bundle" "$bin/HerdrView_HerdrViewUI.bundle" "$bundle/Contents/Resources/"
cp -R Resources/Notices Resources/FlockShell "$bundle/Contents/Resources/"
cp Resources/Sounds/*.aiff "$bundle/Contents/Resources/"
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>FlockBackendInputs</key><string>$inputs</string>
  <key>FlockProtocolVersion</key><integer>$protocol</integer>
  <key>FlockBackendBuild</key><string>$backend</string>
  <key>CFBundleName</key><string>$display_name</string>
  <key>CFBundleDisplayName</key><string>$display_name</string>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>CFBundleExecutable</key><string>Flock</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>$bundle_id.session</string>
    <key>CFBundleURLSchemes</key><array><string>$scheme</string></array>
  </dict></array>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build_number</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST

info=$bundle/Contents/Info.plist
if [ -n "$install_id" ]; then
    plutil -insert FlockInstallID -string "$install_id" "$info"
elif [ -n "${SPARKLE_PUBLIC_KEY:-}" ]; then
    plutil -insert SUPublicEDKey -string "$SPARKLE_PUBLIC_KEY" "$info"
    plutil -insert SUFeedURL -string https://github.com/lkm-schulz/flock/releases/latest/download/appcast.xml "$info"
    plutil -insert SURequireSignedFeed -bool YES "$info"
    plutil -insert SUVerifyUpdateBeforeExtraction -bool YES "$info"
    plutil -insert SUAllowsAutomaticUpdates -bool NO "$info"
fi

icon=$(plutil -extract default raw -o - Resources/AppIcons/icons.json)
xcrun actool "Resources/AppIcons/$icon.icon" --compile "$bundle/Contents/Resources" \
    --platform macosx --minimum-deployment-target 26.0 --app-icon "$icon" \
    --output-partial-info-plist "$stage/icon.plist" --output-format human-readable-text
/usr/libexec/PlistBuddy -c "Merge '$stage/icon.plist'" "$bundle/Contents/Info.plist"

if [ -z "$app" ]; then
    # A distinct bundle keeps Launch Services from routing Open Flock back to the menu process.
    mkdir -p "$bundle/$service/Contents/MacOS"
    cp "$bin/flockd" "$bundle/$helper"
    cat > "$bundle/$service/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>FlockBackendBuild</key><string>$backend</string>
  <key>CFBundleName</key><string>$display_name Service</string>
  <key>CFBundleIdentifier</key><string>$label</string>
  <key>CFBundleExecutable</key><string>flockd</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build_number</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
    if [ -n "$install_id" ]; then
        plutil -insert FlockInstallID -string "$install_id" "$bundle/$service/Contents/Info.plist"
    fi
    sign_bundle "$bundle/$service"
    plutil -create xml1 "$bundle/$plist"
    # macOS can cache an ad hoc launch constraint by job label across helper updates.
    job=$label
    if [ "$identity" = - ]; then
        hash=$(codesign -dvvv "$bundle/$helper" 2>&1 | sed -n 's/^CDHash=//p')
        test -n "$hash"
        job=$label.$hash
    fi
    plutil -insert Label -string "$job" "$bundle/$plist"
    plutil -insert BundleProgram -string "$helper" "$bundle/$plist"
    plutil -insert KeepAlive -json '{"SuccessfulExit":false}' "$bundle/$plist"
    plutil -insert MachServices -json "{\"$label\":true}" "$bundle/$plist"
else
    # Preserve the registered helper and its signature for GUI-only builds.
    mkdir -p "$bundle/Contents/Helpers"
    cp -R "$app/$service" "$bundle/$service"
    cp "$app/$plist" "$bundle/$plist"
fi
ln -s "../../$helper" "$bundle/Contents/MacOS/flockd"
sign_bundle "$bundle"
codesign --verify --deep --strict "$bundle"
