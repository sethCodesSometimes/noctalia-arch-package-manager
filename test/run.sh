#!/bin/sh
# Test runner for the arch-pkgs plugin.
#
# Each suite runs in its own process against the stubbed host API in
# test/harness.lua, so module state never leaks between suites. The .luau files
# are syntax-checked exactly the way the host parses them too.
set -u
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
export ARCH_PKGS_DIR="$ROOT"

LUA="$(command -v lua5.4 || command -v lua || true)"
LUAC="$(command -v luac5.4 || command -v luac || true)"

if [ -z "$LUA" ]; then
  echo "no lua interpreter found (need lua5.4)" >&2
  exit 1
fi

fail=0

# --- syntax ---------------------------------------------------------------
if [ -n "$LUAC" ]; then
  for f in *.luau lib/*.luau; do
    if ! "$LUAC" -p "$f"; then
      echo "SYNTAX: $f" >&2
      fail=$((fail + 1))
    fi
  done
  if [ "$fail" -eq 0 ]; then
    echo "syntax: all .luau files parse"
  fi
fi

# --- suites ---------------------------------------------------------------
for t in "$ROOT"/test/*_test.lua; do
  case "$t" in
    *harness*|*json*) ;;
    *)
      echo "== $(basename "$t")"
      if ! "$LUA" "$t"; then
        fail=$((fail + 1))
      fi
      ;;
  esac
done

if [ "$fail" -eq 0 ]; then
  echo "all tests pass"
else
  echo "$fail failure(s)" >&2
  exit 1
fi