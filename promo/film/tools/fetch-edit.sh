#!/bin/sh
# Brings the engine's renders of the film's edit from the latest successful run of the Promo film
# edit workflow on this branch into photos/: original.jpg, step1.jpg, step2.jpg (JPEG, quality 95,
# no chroma subsampling, from the workflow's 16-bit PNGs) and steps.json (each step's settings).
# Needs gh, with access to the repository.
set -e
cd "$(dirname "$0")/.."
repo=$(gh api repos/:owner/:repo --jq .full_name)
branch=$(git rev-parse --abbrev-ref HEAD)
run=$(gh api "repos/$repo/actions/workflows/promo-film.yml/runs?branch=$branch&status=success&per_page=1" --jq '.workflow_runs[0].id')
artifact=$(gh api "repos/$repo/actions/runs/$run/artifacts" --jq '.artifacts[] | select(.name=="promo-film-edit") | .id')
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
gh api "repos/$repo/actions/artifacts/$artifact/zip" > "$tmp/edit.zip"
(cd "$tmp" && unzip -q edit.zip)
mkdir -p photos
python3 - "$tmp" <<'EOF'
import sys
import numpy as np
from PIL import Image
src = sys.argv[1]
for name in ('original', 'step1', 'step2'):
    a = np.asarray(Image.open(f'{src}/{name}.png'))
    if a.dtype == np.uint16:
        a = (a.astype(np.float64) / 257 + 0.5).astype(np.uint8)
    Image.fromarray(a[..., :3]).save(f'photos/{name}.jpg', quality=95, subsampling=0)
    print(f'photos/{name}.jpg')
EOF
cp "$tmp/steps.json" photos/steps.json
echo "from run $run"
