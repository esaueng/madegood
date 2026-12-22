#!/usr/bin/env bash
# Prints which CI areas a change touches, as GitHub Actions outputs:
#   waterkit=true|false  synckit=true|false  apple=true|false  site=true|false
# Reads the event from env (set by .github/workflows/ci.yml). Manual runs and
# anything whose range cannot be resolved select every area.
set -euo pipefail

all() { printf 'waterkit=true\nsynckit=true\napple=true\nsite=true\n'; exit 0; }

separator=...
case "${EVENT:-}" in
  push) base="${PUSH_BEFORE:-}"; head="${GITHUB_SHA:-}"; separator=.. ;;
  pull_request) base="${PR_BASE:-}"; head="${PR_HEAD:-}" ;;
  merge_group) base="${MQ_BASE:-}"; head="${MQ_HEAD:-}" ;;
  *) all ;;
esac
if [ -z "$base" ] || [ -z "$head" ] \
  || ! git rev-parse --verify --quiet "$base^{commit}" >/dev/null \
  || ! git rev-parse --verify --quiet "$head^{commit}" >/dev/null; then
  all
fi

# --no-renames lists both sides of a move, so moving a file out of an area still
# triggers that area's checks.
# Compare the exact trees on push (including force pushes), and the changes
# since the merge base for PRs and queue candidates.
files=$(git diff --name-only --no-renames "$base$separator$head") || all
# Keep untrusted paths out of the runner log. Only emit the four flags.

matches() { grep -Eq "$1" <<< "$files" && echo true || echo false; }

# Quoted paths (for example a filename with a tab) hide the path prefix.
if [[ "$files" == \"* || "$files" == *$'\n'\"* ]]; then all; fi

# Changing CI itself selects every area.
if [ "$(matches '^(\.github/workflows/ci\.yml|scripts/(ci-changes\.sh|test-ci-changes))$')" = true ]; then all; fi

echo "waterkit=$(matches '^(packages/WaterKit/|fixtures/|scripts/(anonymize-track|fetch-fixtures|fixture-manifest\.json|label-strokes)$)')"
echo "synckit=$(matches '^packages/SyncKit/')"
# Package tests and fixtures don't affect the apps; the manifests and sources do.
echo "apple=$(matches '^(apps/apple/|packages/(WaterKit|SyncKit)/(Package\.(swift|resolved)$|Sources/)|\.mise\.toml$|scripts/(pick-simulator|ui-test-shards|ci-simulator\.sh|test-ci-simulator)$)')"
echo "site=$(matches '^(site/|package\.json$|pnpm-lock\.yaml$|pnpm-workspace\.yaml$|biome\.json$|\.nvmrc$|scripts/(check-site|check-site-config|generate-site-replay|prepare-preview\.py)$)')"
