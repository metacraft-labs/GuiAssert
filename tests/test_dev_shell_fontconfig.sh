#!/usr/bin/env bash
# The dev shell's FONTCONFIG_FILE must be hermetic.
#
# Generic families resolve to the pinned DejaVu faces, and the effective
# config pulls in nothing under /etc/fonts. pkgs.makeFontsConf does neither:
# the file it generates includes the host's /etc/fonts/conf.d and host font
# directories, so `sans-serif` is DejaVu Sans on one machine and another face
# (Noto Sans, "DejaVu Math TeX Gyre", ...) on another. ffmpeg drawtext that
# names no font then renders differently per host.
set -euo pipefail

fail() {
  echo "dev-shell fontconfig: $*" >&2
  exit 1
}

command -v fc-match >/dev/null 2>&1 || fail "fc-match is not on PATH (run inside nix develop)"
command -v fc-conflist >/dev/null 2>&1 || fail "fc-conflist is not on PATH (run inside nix develop)"

conf="${FONTCONFIG_FILE:-}"
[[ -n "$conf" && -f "$conf" ]] || fail "FONTCONFIG_FILE is unset or not a file (${conf:-empty}); run inside nix develop"

# The generated file itself must not name a host font directory or the host's
# conf.d. makeFontsConf writes both (and <dir prefix="xdg">fonts</dir>).
if grep -E -n '/etc/fonts|/usr/share/fonts|/usr/local/share/fonts|/var/cache/fontconfig|nix-profile|/Library/Fonts|/System/Library/Fonts|/nix/var/nix/profiles|prefix="xdg"' "$conf"; then
  fail "FONTCONFIG_FILE ($conf) names a host font directory or host conf.d"
fi

grep -q 'dejavu' "$conf" || fail "FONTCONFIG_FILE does not list the DejaVu fonts: $conf"

# What fontconfig actually loaded. `fc-conflist` also prints every snippet it
# knows about with a leading `-` (not loaded), including a disabled
# /etc/fonts/local.conf; only a leading `+` is part of the effective config.
enabled="$(fc-conflist | grep -E '^\+' || true)"
if grep -F '/etc/fonts' <<<"$enabled"; then
  fail "fc-conflist pulls in /etc/fonts"
fi
# The loaded config is the dev shell's file and nothing else (no host conf.d,
# no user conf).
while IFS= read -r line; do
  [[ -n "$line" ]] || continue
  case "$line" in
    "+ ${conf}"*) ;;
    *) fail "fc-conflist loads something other than FONTCONFIG_FILE: ${line}" ;;
  esac
done <<<"$enabled"
grep -F "+ ${conf}" <<<"$enabled" >/dev/null || fail "fc-conflist does not load ${conf}"

family() {
  fc-match -f '%{family[0]}' "$1"
}

expect_family() {
  local pattern="$1" want="$2" got
  got="$(family "$pattern")"
  if [[ "$got" != "$want" ]]; then
    fail "fc-match ${pattern} -> '${got}', want '${want}'"
  fi
  echo "dev-shell fontconfig: fc-match ${pattern} -> ${got}"
}

expect_family sans-serif "DejaVu Sans"
expect_family Sans "DejaVu Sans"
expect_family serif "DejaVu Serif"
expect_family Serif "DejaVu Serif"
expect_family monospace "DejaVu Sans Mono"
expect_family Monospace "DejaVu Sans Mono"
expect_family mono "DejaVu Sans Mono"

# A family the shell does not install falls back to DejaVu Sans, as it did
# through the host's 49-sansserif.conf. Without that rule fontconfig returns
# the first face it scanned, "DejaVu Math TeX Gyre", which OCR misreads.
# GTK asks for the desktop's font (Cantarell, Adwaita Sans) by name.
expect_family "" "DejaVu Sans"
expect_family Cantarell "DejaVu Sans"
expect_family "Adwaita Sans" "DejaVu Sans"
expect_family system-ui "DejaVu Sans"
expect_family Arial "DejaVu Sans"

# Rendering defaults are the stock ones host conf.d used to supply: slight
# hinting, antialiasing, no sub-pixel order, the default LCD filter. GTK and
# cairo read these; fontconfig's built-in default is full hinting.
expect_setting() {
  local key="$1" want="$2" got
  got="$(fc-match -f "%{${key}}" sans-serif)"
  if [[ "$got" != "$want" ]]; then
    fail "fc-match sans-serif ${key} -> '${got}', want '${want}'"
  fi
  echo "dev-shell fontconfig: ${key} -> ${got}"
}

expect_setting hintstyle 1
expect_setting antialias True
expect_setting rgba 5
expect_setting lcdfilter 1

echo "dev-shell fontconfig: hermetic DejaVu aliases and fallback, no /etc/fonts"
