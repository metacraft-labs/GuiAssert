#!/usr/bin/env bash
# Every test the repository declares is run by CI or documented as manual-only.
#
# Reads .github/workflows/ci.yml, the Justfile and the suite manifests
# (tests/*_suite.txt) and fails when
#
#   1. a file of tests/nimble_suite.txt (the `nimble test` population) is run
#      by no CI step: CI must run `nimble test`, or a recipe whose suite holds
#      the file;
#   2. a Justfile recipe named `test` or `test-*` is neither run by a CI step
#      (directly or as a dependency of a recipe a step runs), nor covered file
#      for file by what CI runs, nor listed in ci.yml as
#      `# manual-only: <recipe>: <reason>`;
#   3. a `manual-only` line names no reason, names a recipe the Justfile does
#      not have, or names a recipe a CI step runs.
#
# A CI step runs a recipe when a non-comment line of ci.yml holds
# `nix develop --command just <recipe>`, and `nimble test` when it holds
# `nix develop --command nimble test`. Pure text processing: needs bash, awk,
# grep and sed, no display, network or Nim.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
ci="${GUIASSERT_CI_WORKFLOW:-$repo_root/.github/workflows/ci.yml}"
justfile="${GUIASSERT_JUSTFILE:-$repo_root/Justfile}"
tests="$repo_root/tests"
errors=0

err() {
  echo "ci-coverage: $*" >&2
  errors=$((errors + 1))
}

for f in "$ci" "$justfile" "$tests/default_suite.txt" "$tests/nimble_suite.txt" \
  "$tests/core_suite.txt" "$tests/contract_suite.txt"; do
  [[ -f "$f" ]] || { echo "ci-coverage: missing $f" >&2; exit 1; }
done

# Manifest entries, one per line (comments and blanks dropped).
manifest() { sed -e 's/#.*//' -e 's/[[:space:]]//g' "$1" | grep -v '^$' || true; }

# --- The Justfile: recipe -> dependencies, recipe -> body. ---------------------
declare -A deps=() body=()
recipes=()
current=""
while IFS= read -r line || [[ -n "$line" ]]; do
  if [[ "$line" =~ ^([A-Za-z0-9_-]+)([^:=]*):([^=].*)?$ ]]; then
    current="${BASH_REMATCH[1]}"
    recipes+=("$current")
    deps[$current]="${BASH_REMATCH[3]:-}"
    body[$current]=""
  elif [[ "$line" =~ ^[[:space:]]+[^[:space:]] && -n "$current" ]]; then
    body[$current]+="$line"$'\n'
  elif [[ -n "$line" ]]; then
    current=""
  fi
done <"$justfile"

has_recipe() { [[ -v "deps[$1]" ]]; }

# --- What CI runs. --------------------------------------------------------------
ci_steps="$(grep -v '^[[:space:]]*#' "$ci" | grep -oE 'nix develop --command (just [A-Za-z0-9_-]+|nimble test)' || true)"
declare -A ci_runs=()
ci_nimble=0
while IFS= read -r step; do
  [[ -n "$step" ]] || continue
  case "$step" in
    *"nimble test") ci_nimble=1 ;;
    *) ci_runs[${step##* }]=1 ;;
  esac
done <<<"$ci_steps"
for r in "${!ci_runs[@]}"; do
  has_recipe "$r" || err "ci.yml runs \`just $r\`, which the Justfile does not define"
done

# Close over dependencies: a recipe a CI step runs runs its dependencies too.
changed=1
while (( changed )); do
  changed=0
  for r in "${!ci_runs[@]}"; do
    has_recipe "$r" || continue
    for d in ${deps[$r]}; do
      if has_recipe "$d" && [[ ! -v "ci_runs[$d]" ]]; then
        ci_runs[$d]=1
        changed=1
      fi
    done
  done
done

# The test files a recipe body runs: literal tests/... paths, the suites the
# shared runner and test-core read, and `nimble test`.
recipe_files() {
  local b="$1"
  grep -oE 'tests/[A-Za-z0-9_/]+\.(nim|sh)' <<<"$b" || true
  if grep -qE 'run-default-tests\.sh[[:space:]]*($|&|;|\|)' <<<"$b"; then
    manifest "$tests/default_suite.txt" | sed 's|^\(.*\)$|tests/\1.nim|'
    manifest "$tests/contract_suite.txt" | sed 's|^\(.*\)$|tests/contract/\1.nim|'
  fi
  if grep -qE 'run-default-tests\.sh[[:space:]]+--units-only' <<<"$b"; then
    manifest "$tests/default_suite.txt" | sed 's|^\(.*\)$|tests/\1.nim|'
  fi
  if grep -qE 'run-default-tests\.sh[[:space:]]+--contract-only' <<<"$b"; then
    manifest "$tests/contract_suite.txt" | sed 's|^\(.*\)$|tests/contract/\1.nim|'
  fi
  if grep -qE 'run-default-tests\.sh[[:space:]]+--nimble|nimble test' <<<"$b"; then
    manifest "$tests/nimble_suite.txt" | sed 's|^\(.*\)$|tests/\1.nim|'
  fi
  if grep -q 'tests/core_suite\.txt' <<<"$b"; then
    manifest "$tests/core_suite.txt" | sed 's|^\(.*\)$|tests/\1.nim|'
  fi
  # A loop over names (`for f in a b; do ... tests/live/$f.nim`).
  local names dir
  while IFS= read -r loop; do
    [[ -n "$loop" ]] || continue
    names="$(sed -E 's/.*for [A-Za-z_]+ in ([^;]*);.*/\1/' <<<"$loop")"
    dir="$(grep -oE 'tests/[A-Za-z0-9_/]*\$[A-Za-z_]+\.nim' <<<"$b" | head -1 | sed -E 's|\$[A-Za-z_]+\.nim$||')"
    [[ -n "$dir" && "$names" != *'$('* ]] || continue
    for n in $names; do echo "$dir$n.nim"; done
  done < <(grep -E 'for [A-Za-z_]+ in [^;$]*;' <<<"$b" || true)
}

declare -A ci_files=()
for r in "${!ci_runs[@]}"; do
  has_recipe "$r" || continue
  while IFS= read -r f; do
    [[ -n "$f" ]] && ci_files[$f]=1
  done < <(recipe_files "${body[$r]}")
done
if (( ci_nimble )); then
  while IFS= read -r f; do ci_files[$f]=1; done < <(recipe_files "nimble test")
fi

# --- The manual-only list in ci.yml. --------------------------------------------
declare -A manual=()
while IFS= read -r line; do
  if [[ "$line" =~ manual-only:[[:space:]]*([A-Za-z0-9_-]+):[[:space:]]*(.*)$ ]]; then
    name="${BASH_REMATCH[1]}"
    reason="${BASH_REMATCH[2]}"
    manual[$name]=1
    [[ "$reason" =~ [A-Za-z] ]] || err "manual-only $name names no reason"
    has_recipe "$name" || err "manual-only $name: the Justfile has no such recipe"
    [[ ! -v "ci_runs[$name]" ]] || err "manual-only $name: a CI step runs it"
  fi
done < <(grep -E '^[[:space:]]*#.*manual-only:' "$ci" || true)

# --- 1. The `nimble test` population. -------------------------------------------
while IFS= read -r entry; do
  [[ -v "ci_files[tests/$entry.nim]" ]] ||
    err "tests/$entry.nim (tests/nimble_suite.txt, \`nimble test\`) is run by no CI step"
done < <(manifest "$tests/nimble_suite.txt")

# --- 2. Every test recipe. ------------------------------------------------------
checked=0
for r in "${recipes[@]}"; do
  [[ "$r" == test || "$r" == test-* ]] || continue
  checked=$((checked + 1))
  [[ -v "ci_runs[$r]" || -v "manual[$r]" ]] && continue
  files="$(recipe_files "${body[$r]}" | sort -u)"
  if [[ -z "$files" ]]; then
    err "recipe $r is run by no CI step and is not listed as manual-only in ci.yml"
    continue
  fi
  missing=()
  while IFS= read -r f; do
    [[ -v "ci_files[$f]" ]] || missing+=("$f")
  done <<<"$files"
  (( ${#missing[@]} == 0 )) ||
    err "recipe $r is run by no CI step and is not listed as manual-only in ci.yml (CI runs none of: ${missing[*]})"
done
(( checked > 0 )) || err "found no test recipe in $justfile"

if (( errors )); then
  echo "ci-coverage: FAIL ($errors problem(s))" >&2
  exit 1
fi
echo "ci-coverage: PASS ($checked test recipes, $(manifest "$tests/nimble_suite.txt" | wc -l) nimble-suite files; manual-only: ${!manual[*]})"
