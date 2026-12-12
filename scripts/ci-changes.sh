#!/usr/bin/env bash
# Output the affected CI areas. Unknown ranges and manual CI runs check everything.
set -euo pipefail

all() { printf 'waterkit=true\napple=true\nweb=true\nbiome=true\nui=true\n'; exit 0; }

case "${EVENT:-}" in
  pull_request) base="${PR_BASE:-}"; head="${PR_HEAD:-}" ;;
  merge_group) base="${MQ_BASE:-}"; head="${MQ_HEAD:-}" ;;
  push) base="${PUSH_BEFORE:-}"; head="${PUSH_HEAD:-}" ;;
  *) all ;;
esac
if [ -z "$base" ] || [ -z "$head" ] \
  || ! git rev-parse --verify --quiet "$base^{commit}" >/dev/null \
  || ! git rev-parse --verify --quiet "$head^{commit}" >/dev/null; then
  all
fi

# Compare the delivered trees on push (including multi-commit and forced updates).
# For branches, ignore unrelated changes on the base since the fork.
if [ "$EVENT" != push ]; then
  base=$(git merge-base "$base" "$head") || all
fi
# NUL-delimited paths keep spaces, quotes and newlines literal. Count both sides
# of moves. Check the diff's exit status before consuming any paths.
paths=$(mktemp)
trap 'rm -f "$paths"' EXIT
git diff --name-only -z --no-renames "$base" "$head" > "$paths" || all

waterkit=false apple=false web=false biome=false ui=false
while IFS= read -r -d '' file; do
  case "$file" in
    .github/workflows/ci.yml|scripts/ci-changes.sh|scripts/test-ci-changes) all ;;
  esac
  case "$file" in
    packages/WaterKit/*|fixtures/*|scripts/anonymize-track|scripts/fetch-fixtures|scripts/fixture-manifest.json|scripts/label-strokes) waterkit=true ;;
  esac
  case "$file" in
    apps/apple/*|packages/WaterKit/Package.swift|packages/WaterKit/Sources/*|.mise.toml|scripts/pick-simulator) apple=true ;;
  esac
  case "$file" in
    apps/apple/UITests/*|apps/apple/Project.swift|.github/workflows/ui-tests.yml|scripts/ui-test-shards|scripts/ci-simulator.sh|scripts/test-ci-simulator) ui=true ;;
  esac
  case "$file" in
    web/*|openapi/*|package.json|pnpm-lock.yaml|pnpm-workspace.yaml|biome.json|.nvmrc|scripts/generate-openapi) web=true ;;
  esac
  # Skip only known exclusions from biome.json. New directories default to linted.
  case "$file" in
    apps/apple/*|packages/*|fixtures/*|*.md|*.svg|openapi/openapi.json|*.gen.ts|web/migrations/meta/*) ;;
    *) biome=true ;;
  esac
done < "$paths"

printf 'waterkit=%s\napple=%s\nweb=%s\nbiome=%s\nui=%s\n' "$waterkit" "$apple" "$web" "$biome" "$ui"
