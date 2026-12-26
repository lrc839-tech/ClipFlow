#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
build_cache="${CLIPFLOW_BUILD_CACHE:-$HOME/Library/Caches/ClipFlowBuild}"
stage="${1:-m1}"
if [[ "$stage" == m0 ]]; then
  products=(ClipFlowProbe ClipFlowTarget)
  local_apps="$HOME/Applications/ClipFlow M0"
  archive="dist/ClipFlow-M0.zip"
elif [[ "$stage" == m1 ]]; then
  products=(ClipFlowApp)
  local_apps="${CLIPFLOW_INSTALL_DIR:-$HOME/Applications}"
  app_name="Mac 复制工具"
  version="0.10.5"
  archive="dist/${app_name}-${version}.zip"
else
  echo "Usage: $0 [m0|m1]" >&2
  exit 2
fi
swift build --scratch-path "$build_cache" -c release
binary_directory=$(swift build --scratch-path "$build_cache" -c release --show-bin-path)
for product in $products; do
  [[ "$stage" == m0 ]] && app_name="$product"
  bundle="$build_cache/Bundles/$stage/${app_name}.app"
  mkdir -p "$bundle/Contents/MacOS"
  cp "$binary_directory/$product" "$bundle/Contents/MacOS/$product"
  if [[ "$product" == ClipFlowProbe ]]; then
    display="ClipFlow M0"
    identifier="local.lrc.clipflow.m0"
    agent=true
    version="0.0.1"
  elif [[ "$product" == ClipFlowTarget ]]; then
    display="ClipFlow M0 Target"
    identifier="local.lrc.clipflow.m0.target"
    agent=false
    version="0.0.1"
  else
    display="$app_name"
    identifier="local.lrc.clipflow"
    agent=false
    mkdir -p "$bundle/Contents/Resources"
    # SwiftPM uses flat resources with the native engine, Contents/Resources with Swift Build.
    resources="$binary_directory/ClipFlow_ClipFlowApp.bundle"
    ui="$resources/Contents/Resources/HistoryUI"
    [[ -d "$ui" ]] || ui="$resources/HistoryUI"
    # Copy only the exact public UI files, even when the SwiftPM cache is reused.
    ui_files=(index.html app.js style.css light.png dark.png gold.png)
    ui_dest="$bundle/Contents/Resources/HistoryUI"
    mkdir -p "$ui_dest"
    for resource in "${ui_files[@]}"; do
      [[ -s "$ui/$resource" ]] || { echo "Missing HistoryUI/$resource" >&2; exit 1; }
      ditto --norsrc --noextattr "$ui/$resource" "$ui_dest/$resource"
    done
    bundled_files=("$ui_dest"/*(DN))
    if (( ${#bundled_files} != ${#ui_files} )); then
      echo "Unexpected HistoryUI files. Use a clean CLIPFLOW_BUILD_CACHE." >&2
      exit 1
    fi
    if [[ -f "Resources/AppIcon.icns" ]]; then
      cp "Resources/AppIcon.icns" "$bundle/Contents/Resources/AppIcon.icns"
    fi
  fi
  icon_plist=""
  [[ "$product" == ClipFlowApp && -f "$bundle/Contents/Resources/AppIcon.icns" ]] && icon_plist="<key>CFBundleIconFile</key><string>AppIcon</string>"
  cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$product</string>
<key>CFBundleIdentifier</key><string>$identifier</string>
<key>CFBundleName</key><string>$display</string>
<key>CFBundleDisplayName</key><string>$display</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><$agent/>
<key>NSHighResolutionCapable</key><true/>
$icon_plist
</dict></plist>
PLIST
  # File-provider folders may add Finder display metadata to generated bundles.
  # Remove only this cosmetic attribute from our build product, never quarantine/security data.
  xattr -rd com.apple.FinderInfo "$bundle" 2>/dev/null || true
  codesign --force --sign - "$bundle"
  codesign --verify --strict "$bundle"
  # A file provider reattaches FinderInfo even after stripping it, making loose bundles
  # invalid. Keep runnable apps on the local disk and deliver a ZIP in the project.
  mkdir -p "$local_apps" dist
  ditto --norsrc --noextattr "$bundle" "$local_apps/${app_name}.app"
  # Finder shows the outer directory's mtime. Both the reusable build bundle
  # and an existing ditto installation keep their old dates on an update.
  touch -m -r "$bundle/Contents/MacOS/$product" "$bundle" "$local_apps/${app_name}.app"
  codesign --verify --strict "$local_apps/${app_name}.app"
done
if [[ "$stage" == m1 ]]; then
  ditto -c -k --keepParent --norsrc "$local_apps/${app_name}.app" "$archive"
else
  ditto -c -k --keepParent --norsrc "$build_cache/Bundles/$stage" "$archive"
fi
echo "$stage apps: $local_apps (local ad-hoc signature; not notarized). ZIP: $PWD/$archive"
