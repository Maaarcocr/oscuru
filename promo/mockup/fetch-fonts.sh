#!/bin/sh
# Fetches Apple's SF Pro fonts into fonts/ for the mockup. Apple licenses them for mock-ups of
# user interfaces of apps for Apple's platforms; they are not redistributed with this repository.
# On a Mac with SF Pro installed (https://developer.apple.com/fonts/) this is not needed.
# Needs curl, 7z (p7zip) and cpio.
set -eu
cd "$(dirname "$0")"
[ -f fonts/SF-Pro.ttf ] && { echo "fonts/ already has SF Pro"; exit 0; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fsSL -o "$work/SF-Pro.dmg" https://devimages-cdn.apple.com/design/resources/download/SF-Pro.dmg
7z x -y "$work/SF-Pro.dmg" -o"$work/dmg" >/dev/null
7z x -y "$work/dmg/SFProFonts.pkg" -o"$work/pkg" >/dev/null
(mkdir -p "$work/payload" && cd "$work/payload" && cpio -idm < "$work/pkg/Payload~" 2>/dev/null)
mkdir -p fonts
for f in SF-Pro.ttf SF-Pro-Rounded-Medium.otf SF-Pro-Rounded-Semibold.otf SF-Pro-Rounded-Bold.otf; do
    cp "$work/payload/Library/Fonts/$f" fonts/
done
echo "SF Pro is in fonts/"
