#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
PLUGIN_DIR="$REPO_DIR/plugins/daveplatt71.parallax-background"
MAX_SIDECAR_BYTES=65536
MAX_DIMENSION=16384

for cmd in jq magick omarchy; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "error: required command '$cmd' not found on PATH" >&2
    exit 1
  fi
done

check_no_metadata() {
  local img="$1"
  local profiles
  profiles="$(magick identify -ping -format '%[profiles]' -- "$img" 2>/dev/null || true)"
  if [[ ",${profiles,,}," =~ ,(exif|xmp|iptc), ]]; then
    echo "error: unstripped metadata ($profiles) in $img" >&2
    exit 1
  fi
}

shopt -s nullglob

# 1. Shell script and boot hook syntax & permission check
for sh_file in "$REPO_DIR"/scripts/*.sh "$REPO_DIR"/hooks/post-boot.d/*; do
  [[ -f "$sh_file" ]] || continue
  bash -n "$sh_file"
done
hook_file="$REPO_DIR/hooks/post-boot.d/50-parallax-restore"
if [[ ! -x "$hook_file" ]]; then
  echo "error: boot hook is missing or not executable: $hook_file" >&2
  exit 1
fi
echo "ok: shell syntax and boot hook permissions"

# 2. Plugin manifest & file validation
omarchy plugin validate "$PLUGIN_DIR"
echo "ok: plugin validate (daveplatt71.parallax-background)"

theme_count=0
total_sidecar_count=0

for theme_dir in "$REPO_DIR"/themes/*; do
  [[ -d "$theme_dir" ]] || continue
  theme_count=$((theme_count + 1))
  theme_name="$(basename -- "$theme_dir")"

  # 3. Ensure top-level backgrounds/ contains only image files (plus optional layers/ dir)
  bg_dir="$theme_dir/backgrounds"
  if [[ ! -d "$bg_dir" ]]; then
    echo "error: missing backgrounds/ directory in $theme_dir" >&2
    exit 1
  fi

  declare -A bg_stems=()
  bg_count=0
  for entry in "$bg_dir"/*; do
    if [[ -d "$entry" ]]; then
      if [[ "$(basename -- "$entry")" != "layers" ]]; then
        echo "error: unexpected directory in backgrounds/: $entry" >&2
        exit 1
      fi
      continue
    fi
    name="$(basename -- "$entry")"
    case "${name,,}" in
      *.webp|*.jpg|*.jpeg|*.png)
        check_no_metadata "$entry"
        stem="${name%.*}"
        bg_stems["$stem"]=1
        bg_count=$((bg_count + 1))
        ;;
      *)
        echo "error: non-image file in backgrounds/: $entry" >&2
        exit 1
        ;;
    esac
  done
  if [[ "$bg_count" -eq 0 ]]; then
    echo "error: no wallpapers found in $bg_dir/" >&2
    exit 1
  fi
  echo "ok: $theme_name/backgrounds/ contains $bg_count clean image(s) and no sidecars"

  # 4. Validate every sidecar JSON, stem match, layer dimensions, metadata, and orphans
  layers_dir="$bg_dir/layers"
  declare -A referenced_layers=()
  theme_sidecar_count=0

  if [[ -d "$layers_dir" ]]; then
    for sidecar in "$layers_dir"/*.layers.json; do
      theme_sidecar_count=$((theme_sidecar_count + 1))
      total_sidecar_count=$((total_sidecar_count + 1))

      sidecar_bytes="$(wc -c < "$sidecar")"
      if (( sidecar_bytes > MAX_SIDECAR_BYTES )); then
        echo "error: sidecar exceeds ${MAX_SIDECAR_BYTES} bytes ($sidecar_bytes): $sidecar" >&2
        exit 1
      fi

      sidecar_name="$(basename -- "$sidecar")"
      stem="${sidecar_name%.layers.json}"
      if [[ -z "${bg_stems[$stem]:-}" ]]; then
        echo "error: sidecar '$sidecar' has no matching wallpaper '$stem.{webp,jpg,jpeg,png}' in $bg_dir/" >&2
        exit 1
      fi

      jq -e '(.layers | type) == "array" and (.layers | length) >= 1 and (.layers | length) <= 8' "$sidecar" >/dev/null \
        || { echo "error: invalid layers array (expected 1..8) in $sidecar" >&2; exit 1; }

      while IFS= read -r layer_json; do
        if ! jq -e '(.file | type) == "string" and (.geometry | type) == "string"' <<<"$layer_json" >/dev/null; then
          echo "error: layer entry missing string file/geometry in $sidecar" >&2
          exit 1
        fi
        file="$(jq -r '.file' <<<"$layer_json")"
        geom="$(jq -r '.geometry' <<<"$layer_json")"

        if (( ${#file} > 256 )) || ! (LC_ALL=C; [[ "${file,,}" =~ ^[a-z0-9][a-z0-9._/-]*\.(png|jpe?g|webp)$ ]]) || [[ "$file" == *".."* ]] || [[ "$file" == *"//"* ]]; then
          echo "error: unsafe or invalid layer file '$file' in $sidecar" >&2
          exit 1
        fi
        if [[ "$geom" != "fill" && "$geom" != "bottom" ]]; then
          echo "error: invalid geometry '$geom' in $sidecar" >&2
          exit 1
        fi
        if ! jq -e '(.factor | type) == "number" and .factor >= -2 and .factor <= 2' <<<"$layer_json" >/dev/null; then
          echo "error: factor out of [-2, 2] in $sidecar" >&2
          exit 1
        fi
        if ! jq -e --argjson max "$MAX_DIMENSION" '
          (.naturalW | type) == "number" and (.naturalW == (.naturalW | floor)) and .naturalW >= 1 and .naturalW <= $max and
          (.naturalH | type) == "number" and (.naturalH == (.naturalH | floor)) and .naturalH >= 1 and .naturalH <= $max
        ' <<<"$layer_json" >/dev/null; then
          echo "error: naturalW/naturalH must be integers in 1..${MAX_DIMENSION} in $sidecar" >&2
          exit 1
        fi

        nat_w="$(jq -r '.naturalW' <<<"$layer_json")"
        nat_h="$(jq -r '.naturalH' <<<"$layer_json")"

        img_path="$layers_dir/$file"
        if [[ ! -f "$img_path" ]]; then
          echo "error: missing layer image '$img_path' referenced by $sidecar" >&2
          exit 1
        fi

        check_no_metadata "$img_path"
        referenced_layers["$(readlink -f -- "$img_path")"]=1

        read -r actual_w actual_h < <(magick identify -ping -format '%w %h\n' -- "$img_path")
        if [[ "$nat_w" != "$actual_w" || "$nat_h" != "$actual_h" ]]; then
          echo "error: naturalW/naturalH (${nat_w}x${nat_h}) != actual (${actual_w}x${actual_h}) for $img_path in $sidecar" >&2
          exit 1
        fi
      done < <(jq -c '.layers[]' "$sidecar")
    done

    while IFS= read -r -d '' layer_file; do
      [[ "$layer_file" == *.layers.json ]] && continue
      layer_real="$(readlink -f -- "$layer_file")"
      if [[ -z "${referenced_layers[$layer_real]:-}" ]]; then
        echo "error: orphan file in layers/: $layer_file" >&2
        exit 1
      fi
    done < <(find "$layers_dir" -type f -print0)
  fi
  echo "ok: $theme_name validated $theme_sidecar_count sidecar(s), layer metadata, and orphans"

  # 5. Theme visual/palette check via Omarchy CLI
  look_out="$(omarchy agent look theme "$theme_dir")"
  echo "$look_out"
  if ! grep -q '^problems: none$' <<<"$look_out"; then
    echo "error: omarchy agent look theme reported problems for $theme_name" >&2
    exit 1
  fi

  unset bg_stems referenced_layers
done

if [[ "$theme_count" -eq 0 ]]; then
  echo "error: no themes found under $REPO_DIR/themes/" >&2
  exit 1
fi
if [[ "$total_sidecar_count" -eq 0 ]]; then
  echo "error: no .layers.json sidecars found under $REPO_DIR/themes/" >&2
  exit 1
fi

# 6. Post-boot hook tests
test_post_boot="$REPO_DIR/scripts/test-post-boot.sh"
if [[ ! -x "$test_post_boot" ]]; then
  echo "error: test script is missing or not executable: $test_post_boot" >&2
  exit 1
fi
"$test_post_boot"
echo "ok: post-boot hook tests"

echo "ok: all checks passed ($theme_count theme(s), $total_sidecar_count sidecar(s))"
