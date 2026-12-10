#!/usr/bin/env bash
# This repository is public: no tracked file may name a private
# project-management or specifications repository.
#
# WHY. A citation of such a repository points a public reader at a document
# they cannot open, and names a repository that is not meant to be named.
# Public code, tests, README and plans state the reason or the concept in
# their own words instead.
#
# WHAT THIS CHECKS. Every file git tracks in this checkout (the working tree,
# so an uncommitted citation fails too) against two patterns:
#   - a `<name>-pm` repository name (the private project-management
#     repositories of this family are all named that way);
#   - the private specifications repository of the CodeTracer family, under
#     its current and its former name.
# It does not know other private repositories by name; a citation of one of
# those is not caught here.
#
# The pattern is POSIX extended regex only (no \b and similar GNU escapes):
# git on macOS hands it to the system regex library. It is spelled so that
# this file does not match itself. tests/test_public_docs_boundary_selftest.sh
# tests this script.
#
# Exit status: 0 clean, 1 a citation was found, 2 the check could not run.
# Needs only bash and git; no display, compiler or network.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

git -C "$repo_root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
  echo "public-docs boundary: $repo_root is not a git checkout" >&2
  exit 2
}

pattern='(^|[^A-Za-z0-9_])([A-Za-z][A-Za-z0-9]*-pm|codetracer-(specs|pm))([^A-Za-z0-9_]|$)'

# git grep exits 0 when a line matches, 1 when none does, and 2 or more when
# it fails; a failure must never read as a clean tree.
rc=0
hits="$(git -C "$repo_root" grep -n -I -i -E "$pattern")" || rc=$?

case "$rc" in
  0)
    echo "public-docs boundary: FAIL, tracked files name a private project-management or specifications repository:"
    printf '%s\n' "$hits"
    exit 1
    ;;
  1)
    echo "public-docs boundary: ok, no tracked file names a private project-management or specifications repository"
    ;;
  *)
    echo "public-docs boundary: git grep failed (exit $rc); the check did not run" >&2
    exit 2
    ;;
esac
