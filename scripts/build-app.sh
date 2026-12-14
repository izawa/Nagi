#!/bin/zsh
# Builds build/Nagi.app from `swift build` products (DECISIONS D12): the executable, the resource
# bundles and the icon in Contents/Resources, Info.plist, then signs inside out with Developer ID,
# Hardened Runtime and App Sandbox. The identity comes from $SIGN_IDENTITY or Config/Local.xcconfig.
# Release signing (with a secure timestamp) is scripts/release.sh's job; this build has none.
#   scripts/build-app.sh              → without moss (out of the release until its redesign)
#   scripts/build-app.sh --with-moss  → with moss (the WithMoss trait)
set -euo pipefail

traits=() moss=false
case ${1:-} in
    "") ;;
    --with-moss) traits=(--traits WithMoss) moss=true ;;
    *) echo "使い方: $0 [--with-moss]" >&2; exit 2 ;;
esac

root=${0:A:h:h}
app=$root/build/Nagi.app
identity=${SIGN_IDENTITY:-$(sed -nE 's/^SIGN_IDENTITY *= *(.+)$/\1/p' $root/Config/Local.xcconfig 2>/dev/null || true)}
[[ -n $identity ]] || { echo "SIGN_IDENTITY is not set (env or Config/Local.xcconfig)" >&2; exit 1; }
timestamp=${TIMESTAMP:---timestamp=none}

swift build -c release --package-path $root/App $traits --product Nagi
swift build -c release --package-path $root/App $traits --product NagiUpdater
products=$(swift build -c release --package-path $root/App $traits --show-bin-path)

rm -rf $app
mkdir -p $app/Contents/MacOS $app/Contents/Resources
/bin/cp -f $products/Nagi $app/Contents/MacOS/Nagi
# The products folder keeps bundles from earlier builds, so moss's may be there from a --with-moss build.
for bundle in $products/*.bundle(N); do
    [[ $moss == false && ${bundle:t} == MossEffect_MossEffect.bundle ]] && continue
    /bin/cp -R $bundle $app/Contents/Resources/
done
/bin/cp -f $root/App/AppIcon/AppIcon.icns $app/Contents/Resources/  # drawn by scripts/make-icon.py
# Info.plist (version, icon, LSUIElement) is App/Info.plist; the build number is the commit count,
# so each build can be traced to its commit.
/bin/cp -f $root/App/Info.plist $app/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(git -C $root rev-list --count HEAD)" $app/Contents/Info.plist
# The updater (DECISIONS D42): an XPC service outside the sandbox, with the app's version and build.
updater=$app/Contents/XPCServices/org.izawa.Nagi.Updater.xpc
mkdir -p $updater/Contents/MacOS
/bin/cp -f $products/NagiUpdater $updater/Contents/MacOS/NagiUpdater
/bin/cp -f $root/App/Updater/Info.plist $updater/Contents/Info.plist
for key in CFBundleShortVersionString CFBundleVersion; do
    /usr/libexec/PlistBuddy -c "Set :$key $(/usr/libexec/PlistBuddy -c "Print :$key" $app/Contents/Info.plist)" $updater/Contents/Info.plist
done
printf "APPL????" > $app/Contents/PkgInfo
for bundle in $app/Contents/Resources/*.bundle(N); do
    codesign --force --sign $identity $timestamp $bundle
done
# The updater has no entitlements: no sandbox, so it can read GitHub and write the Applications folder.
codesign --force --sign $identity $timestamp --options runtime $updater
codesign --force --sign $identity $timestamp --options runtime --entitlements $root/App/Nagi.entitlements $app
codesign --verify --strict $app
echo "built $app"
