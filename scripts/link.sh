#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
FORCE=0
BACKUP_TS="$(date +%Y%m%d-%H%M%S)"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}"
BACKUP_ROOT="$STATE_DIR/omarchy-parallax/backups/$BACKUP_TS"

if [[ "${1:-}" == "--force" ]]; then
  FORCE=1
elif [[ $# -gt 0 ]]; then
  echo "Usage: $0 [--force]" >&2
  exit 1
fi

link_one() {
  local src="$1"
  local dst="$2"
  local kind="$3"

  if [[ ! -e "$src" ]]; then
    echo "error: missing source: $src" >&2
    return 1
  fi

  mkdir -p "$(dirname -- "$dst")"

  if [[ -L "$dst" ]]; then
    local current
    current="$(readlink -f -- "$dst" || true)"
    local expected
    expected="$(readlink -f -- "$src")"
    if [[ "$current" == "$expected" ]]; then
      echo "ok: $dst -> $src"
      return 0
    fi
    if [[ "$FORCE" -ne 1 ]]; then
      echo "error: $dst is a symlink to $current (pass --force to replace)" >&2
      return 1
    fi
    rm -f -- "$dst"
  elif [[ -e "$dst" ]]; then
    if [[ "$FORCE" -ne 1 ]]; then
      echo "error: $dst already exists and is not a symlink (pass --force to replace)" >&2
      return 1
    fi
    local backup_dir="$BACKUP_ROOT/$kind"
    local base_name
    base_name="$(basename -- "$dst")"
    local backup="$backup_dir/$base_name"
    local n=1
    while [[ -e "$backup" || -L "$backup" ]]; do
      backup="$backup_dir/${base_name}.${n}"
      n=$((n + 1))
    done
    mkdir -p -- "$backup_dir"
    mv -- "$dst" "$backup"
    echo "backed up: $dst -> $backup"
  fi

  ln -s "$src" "$dst"
  echo "linked: $dst -> $src"
}

link_one "$REPO_DIR/plugins/daveplatt71.parallax-background" "$HOME/.config/omarchy/plugins/daveplatt71.parallax-background" "plugins"
link_one "$REPO_DIR/themes/lunar-ultrawide" "$HOME/.config/omarchy/themes/lunar-ultrawide" "themes"
link_one "$REPO_DIR/skills/omarchy-make-parallax-theme" "$HOME/.agents/skills/omarchy-make-parallax-theme" "skills"
link_one "$REPO_DIR/hooks/post-boot.d/50-parallax-restore" "$HOME/.config/omarchy/hooks/post-boot.d/50-parallax-restore" "hooks"
