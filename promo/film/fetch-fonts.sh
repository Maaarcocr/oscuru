#!/bin/sh
# Inter (SIL Open Font License), for the film's words: into fonts/ (not kept in git).
set -e
cd "$(dirname "$0")"
mkdir -p fonts
tmp=$(mktemp -d)
curl -fsSL -o "$tmp/inter.zip" https://github.com/rsms/inter/releases/download/v4.1/Inter-4.1.zip
unzip -q -o "$tmp/inter.zip" -d "$tmp/inter"
for f in InterDisplay-Bold InterDisplay-SemiBold InterDisplay-Medium Inter-Medium Inter-SemiBold; do
  cp "$tmp/inter/extras/ttf/$f.ttf" fonts/
done
cp "$tmp/inter/LICENSE.txt" fonts/Inter-LICENSE.txt
rm -rf "$tmp"
echo "Inter: $(ls fonts | tr '\n' ' ')"
