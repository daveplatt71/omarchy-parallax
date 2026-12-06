#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_REAL="$(readlink -f -- "$REPO_DIR")"
PLUGIN_ID="daveplatt71.parallax-background"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}"

if [[ $# -gt 0 ]]; then
  echo "Usage: $0" >&2
  exit 1
fi

plugin_dst="$HOME/.config/omarchy/plugins/$PLUGIN_ID"
theme_dst="$HOME/.config/omarchy/themes/lunar-ultrawide"
skill_dst="$HOME/.agents/skills/omarchy-make-parallax-theme"
hook_dst="$HOME/.config/omarchy/hooks/post-boot.d/50-parallax-restore"

resolve_symlink() {
  local dst="$1"
  readlink -m -- "$dst" 2>/dev/null || readlink -f -- "$dst" || true
}

owns_symlink() {
  local dst="$1"
  [[ -L "$dst" ]] || return 1
  local target_real
  target_real="$(resolve_symlink "$dst")"
  [[ "$target_real" == "$REPO_REAL"/* ]]
}

shell_reachable=0
if owns_symlink "$plugin_dst"; then
  if command -v omarchy >/dev/null 2>&1; then
    plugin_json=""
    if plugin_json="$(omarchy plugin list --json 2>/dev/null)"; then
      shell_reachable=1
      is_enabled="false"
      if command -v jq >/dev/null 2>&1; then
        is_enabled="$(jq -r --arg id "$PLUGIN_ID" 'first(.[] | select(.id == $id) | .enabled) // false' <<<"$plugin_json")"
      elif command -v python3 >/dev/null 2>&1; then
        is_enabled="$(python3 -c 'import json, sys; data = json.load(sys.stdin); print(next(("true" if p.get("enabled") else "false" for p in data if p.get("id") == sys.argv[1]), "false"))' "$PLUGIN_ID" <<<"$plugin_json")"
      else
        echo "error: jq or python3 is required to inspect plugin state before unlinking" >&2
        exit 1
      fi

      if [[ "$is_enabled" == "true" ]]; then
        echo "disabling: $PLUGIN_ID (restoring omarchy.background)"
        omarchy plugin disable "$PLUGIN_ID"
      else
        echo "ok: $PLUGIN_ID is not enabled"
      fi
    else
      echo "warn: omarchy-shell is not reachable; skipping live plugin disable" >&2
      shell_json="$HOME/.config/omarchy/shell.json"
      if [[ -f "$shell_json" ]] && grep -qF "$PLUGIN_ID" "$shell_json"; then
        echo "warn: $shell_json still references $PLUGIN_ID; re-enable omarchy.background or run 'omarchy plugin disable $PLUGIN_ID' when omarchy-shell is running" >&2
      fi
    fi
  fi
fi

unlink_one() {
  local dst="$1"

  if [[ ! -e "$dst" && ! -L "$dst" ]]; then
    echo "skip: $dst (not present)"
    return 0
  fi

  if [[ ! -L "$dst" ]]; then
    echo "skip: $dst is not a symlink; refusing to remove" >&2
    return 0
  fi

  local target_real
  target_real="$(resolve_symlink "$dst")"
  if [[ "$target_real" != "$REPO_REAL"/* ]]; then
    echo "skip: $dst points outside repo ($target_real); refusing to remove" >&2
    return 0
  fi

  rm -- "$dst"
  echo "unlinked: $dst -> $target_real"
}

unlink_one "$plugin_dst"
unlink_one "$theme_dst"
unlink_one "$skill_dst"
unlink_one "$hook_dst"

if [[ "$shell_reachable" -eq 1 ]] && command -v omarchy-shell >/dev/null 2>&1; then
  omarchy-shell -q shell rescanPlugins >/dev/null 2>&1 || true
fi

active_theme_file="$STATE_DIR/omarchy/current/theme.name"
if [[ -f "$active_theme_file" ]] && [[ "$(<"$active_theme_file")" == "lunar-ultrawide" ]]; then
  echo "note: 'lunar-ultrawide' is still the active theme; switch themes with: omarchy theme set \"<Theme Name>\""
else
  echo "note: if 'lunar-ultrawide' was active, switch themes with: omarchy theme set \"<Theme Name>\""
fi
