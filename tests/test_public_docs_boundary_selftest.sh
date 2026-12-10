#!/usr/bin/env bash
# Tests for tests/test_public_docs_boundary.sh, run in throwaway git
# repositories so the verdicts do not depend on this checkout's contents.
#
#   1. A clean tree passes with the exact verdict line, which says only what
#      the check covers.
#   2. Each planted repository name is caught (exit 1): at the start or end of
#      a line, after punctuation, in lower case, and both specifications names.
#   3. Near misses are not: a longer suffix, a name joined to the word before
#      it by an underscore, a name starting with a digit.
#   4. A failing `git grep` (exit 2 or more) is an error (exit 2), never a
#      pass.
#   5. The pattern uses no GNU-only regex escapes (\b, \B, \w, \W, \<, \>):
#      git on macOS hands -E patterns to the system regex library, which need
#      not support them, and the check would then pass silently there.
#
# The planted names are assembled at run time so that this file does not
# itself match the check. Needs only bash and git.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
boundary="$repo_root/tests/test_public_docs_boundary.sh"
real_git="$(command -v git)"
ok_line="public-docs boundary: ok, no tracked file names a private project-management or specifications repository"

sandbox="$(mktemp -d "${TMPDIR:-/tmp}/guiassert-boundary.XXXXXX")"
trap 'rm -rf "$sandbox"' EXIT

failures=0
fail() {
  echo "  FAIL  $*"
  failures=$((failures + 1))
}
pass() { echo "  ok    $*"; }

# A fresh repository holding the script under test and one tracked file with
# the given content. Prints the repository's path.
repo_with() {
  local dir
  dir="$(mktemp -d "$sandbox/repo.XXXXXX")"
  "$real_git" init -q "$dir"
  mkdir "$dir/tests"
  cp "$boundary" "$dir/tests/"
  printf '%s\n' "$1" >"$dir/notes.md"
  "$real_git" -C "$dir" add -A
  printf '%s\n' "$dir"
}

# Runs the check in the repository; sets `rc` and `out`.
run_check() {
  rc=0
  out="$(PATH="${2:-$PATH}" bash "$1/tests/test_public_docs_boundary.sh" 2>&1)" || rc=$?
}

name="Example"
pm="-pm"
specs="codetracer-"

# 1. Clean tree.
run_check "$(repo_with "nothing private here; 3 pm meetings")"
if [[ $rc -eq 0 && "$out" == "$ok_line" ]]; then
  pass "a clean tree passes with the narrowed verdict"
else
  fail "a clean tree: exit $rc, output: $out"
fi

# 2. Citations are caught.
for text in \
  "${name}${pm}" \
  "see ${name}${pm}" \
  "(${name}${pm} spec/x.md)" \
  "a ${name}${pm}." \
  "lower-$(tr '[:upper:]' '[:lower:]' <<<"$name")${pm} too" \
  "\`${specs}specs/Planned-Work/x.md\`" \
  "${specs}pm/issues"; do
  run_check "$(repo_with "$text")"
  if [[ $rc -eq 1 && "$out" == *"FAIL"* ]]; then
    pass "caught: $text"
  else
    fail "not caught (exit $rc): $text"
  fi
done

# 3. Near misses pass.
for text in \
  "${name}${pm}x" \
  "a_${name}${pm}" \
  "3${pm}" \
  "${specs}specsx"; do
  run_check "$(repo_with "$text")"
  if [[ $rc -eq 0 ]]; then
    pass "not a citation: $text"
  else
    fail "false positive (exit $rc): $text"
  fi
done

# 4. A git grep error is an error, not a pass.
fake_bin="$sandbox/fake-bin"
mkdir "$fake_bin"
cat >"$fake_bin/git" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  if [[ "\$a" == grep ]]; then
    echo "fatal: simulated git grep failure" >&2
    exit 128
  fi
done
exec "$real_git" "\$@"
EOF
chmod +x "$fake_bin/git"
run_check "$(repo_with "see ${name}${pm}")" "$fake_bin:$PATH"
if [[ $rc -eq 2 && "$out" != *"ok,"* ]]; then
  pass "a failing git grep exits 2"
else
  fail "a failing git grep: exit $rc, output: $out"
fi

# 5. Portable pattern.
pattern_line="$(grep -E '^pattern=' "$boundary" || true)"
if [[ -z "$pattern_line" ]]; then
  fail "no pattern= line in $boundary"
elif grep -qE '\\[bBwW<>]' <<<"$pattern_line"; then
  fail "the pattern uses a GNU-only regex escape: $pattern_line"
else
  pass "the pattern uses only POSIX extended regex"
fi

if ((failures)); then
  echo "public-docs boundary self-test: $failures failure(s)"
  exit 1
fi
echo "public-docs boundary self-test: ok"
