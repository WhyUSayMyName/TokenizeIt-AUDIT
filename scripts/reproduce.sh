#!/usr/bin/env bash
#
# Reproduce the tokenize.it security-review PoCs from a clean machine.
# Clones the target protocol at the reviewed commit, pins the exact dependency
# versions used during the review, drops in the PoC suite, and runs it.
#
# Requirements: git, node/npm, and Foundry (forge) on PATH.
# Usage:        ./scripts/reproduce.sh
#
set -euo pipefail

COMMIT="52b0322fb566c7143d09c23b7bd30f2e092e0691"
TARGET_REPO="https://github.com/corpus-io/tokenize.it-smart-contracts"
FORGE_STD_TAG="v1.9.6"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$ROOT/_target"

say() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }

command -v forge >/dev/null 2>&1 || { echo "forge not found — install Foundry: https://getfoundry.sh"; exit 1; }
command -v npm   >/dev/null 2>&1 || { echo "npm not found"; exit 1; }

say "Cloning $TARGET_REPO @ ${COMMIT:0:10}"
if [ ! -d "$WORK/.git" ]; then
  git clone "$TARGET_REPO" "$WORK"
fi
git -C "$WORK" fetch --depth 1 origin "$COMMIT"
git -C "$WORK" checkout -q "$COMMIT"

say "Pinning forge-std $FORGE_STD_TAG (+ matching ds-test)"
rm -rf "$WORK/lib/forge-std"
git clone --quiet --depth 1 --branch "$FORGE_STD_TAG" https://github.com/foundry-rs/forge-std "$WORK/lib/forge-std"
# forge-std vendors ds-test as a nested submodule; fetch a compatible revision
git clone --quiet https://github.com/dapphub/ds-test "$WORK/lib/forge-std/lib/ds-test"

say "Installing OpenZeppelin 4.9.6 (npm, legacy peer deps)"
( cd "$WORK" && npm install --legacy-peer-deps --no-audit --no-fund >/dev/null )

say "Copying PoC suite into test/"
cp "$ROOT"/poc/Audit*.t.sol "$WORK/test/"

say "Running PoCs"
export FOUNDRY_PROFILE=fastDev
( cd "$WORK" && forge test --match-path 'test/Audit*.t.sol' -vv )

say "Running upstream storage-gap proof"
( cd "$WORK" && forge test --match-test testTokenStorageGap )

say "Done. All PoC invariants held."
