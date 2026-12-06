#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK_SCRIPT="$REPO_DIR/hooks/post-boot.d/50-parallax-restore"

if [[ ! -x "$HOOK_SCRIPT" ]]; then
  echo "error: missing or non-executable hook script: $HOOK_SCRIPT" >&2
  exit 1
fi

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TMP_ROOT"' EXIT

pass_count=0
fail_count=0

fail_case() {
  echo "FAIL: $1" >&2
  fail_count=$((fail_count + 1))
}

pass_case() {
  echo "PASS: $1"
  pass_count=$((pass_count + 1))
}

# Create isolated test case directory with mock bin/, plugins/, home/, state/
setup_case() {
  local name="$1"
  local with_manifest="${2:-1}"
  local case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/bin" "$case_dir/plugins" "$case_dir/home" "$case_dir/state"

  if [[ "$with_manifest" -eq 1 ]]; then
    mkdir -p "$case_dir/plugins/daveplatt71.parallax-background"
    cat >"$case_dir/plugins/daveplatt71.parallax-background/manifest.json" <<'EOF'
{"schemaVersion":1,"id":"daveplatt71.parallax-background","name":"Parallax Background"}
EOF
  fi

  printf '%s' "$case_dir"
}

write_mock_owe() {
  local case_dir="$1"
  local body="$2"
  cat >"$case_dir/bin/owe" <<EOF
#!/usr/bin/env bash
set -euo pipefail
STATE_DIR="$case_dir/state"
$body
EOF
  chmod +x "$case_dir/bin/owe"
}

write_mock_omarchy() {
  local case_dir="$1"
  local body="$2"
  cat >"$case_dir/bin/omarchy" <<EOF
#!/usr/bin/env bash
set -euo pipefail
STATE_DIR="$case_dir/state"
$body
EOF
  chmod +x "$case_dir/bin/omarchy"
}

write_mock_omarchy_shell() {
  local case_dir="$1"
  local body="$2"
  cat >"$case_dir/bin/omarchy-shell" <<EOF
#!/usr/bin/env bash
set -euo pipefail
STATE_DIR="$case_dir/state"
$body
EOF
  chmod +x "$case_dir/bin/omarchy-shell"
}

run_hook() {
  local case_dir="$1"
  shift
  env \
    HOME="$case_dir/home" \
    PATH="$case_dir/bin:/usr/bin:/bin" \
    OMARCHY_PARALLAX_PLUGIN_ID="daveplatt71.parallax-background" \
    OMARCHY_PARALLAX_PLUGINS_DIR="$case_dir/plugins" \
    OMARCHY_PARALLAX_WAIT_TIMEOUT="${TEST_WAIT_TIMEOUT:-3}" \
    OMARCHY_PARALLAX_POLL_INTERVAL="${TEST_POLL_INTERVAL:-0.05}" \
    OMARCHY_PARALLAX_VERIFY_TIMEOUT="${TEST_VERIFY_TIMEOUT:-1}" \
    "$HOOK_SCRIPT" "$@"
}

# Case 1: Boot delay & intro settling (engine="renderer", intro=true, source_kind="video" -> engine="shell")
case1() {
  local name="boot_intro_settle_and_restore"
  local d
  d="$(setup_case "$name" 1)"

  write_mock_omarchy "$d" '
if [[ "${1:-}" == "plugin" && "${2:-}" == "list" && "${3:-}" == "--json" ]]; then
  n=0
  [[ -f "$STATE_DIR/omarchy_list_calls" ]] && n="$(<"$STATE_DIR/omarchy_list_calls")"
  n=$((n + 1))
  printf "%s" "$n" >"$STATE_DIR/omarchy_list_calls"
  if [[ "$n" -eq 1 ]]; then
    exit 1
  fi
  enabled="false"
  [[ -f "$STATE_DIR/enabled" ]] && enabled="true"
  printf "[{\"id\":\"omarchy.background\",\"enabled\":true},{\"id\":\"daveplatt71.parallax-background\",\"enabled\":%s}]\n" "$enabled"
  exit 0
fi
if [[ "${1:-}" == "plugin" && "${2:-}" == "enable" ]]; then
  printf "%s\n" "${3:-}" >>"$STATE_DIR/enable_calls"
  : >"$STATE_DIR/enabled"
  exit 0
fi
exit 1
'

  write_mock_owe "$d" '
if [[ "${1:-}" == "status" ]]; then
  n=0
  [[ -f "$STATE_DIR/owe_calls" ]] && n="$(<"$STATE_DIR/owe_calls")"
  n=$((n + 1))
  printf "%s" "$n" >"$STATE_DIR/owe_calls"
  if [[ "$n" -le 2 ]]; then
    echo "{\"engine\":\"renderer\",\"intro\":true,\"source_kind\":\"video\"}"
  else
    echo "{\"engine\":\"shell\",\"intro\":false,\"source_kind\":\"still\"}"
  fi
  exit 0
fi
exit 1
'

  write_mock_omarchy_shell "$d" '
if [[ "${1:-}" == "background" && "${2:-}" == "getParallax" ]]; then
  if [[ -f "$STATE_DIR/enabled" ]]; then
    n=0
    [[ -f "$STATE_DIR/gp_after_enable" ]] && n="$(<"$STATE_DIR/gp_after_enable")"
    n=$((n + 1))
    printf "%s" "$n" >"$STATE_DIR/gp_after_enable"
    if [[ "$n" -eq 1 ]]; then
      echo "Function not found."
    else
      echo "true"
    fi
  else
    echo "Function not found."
  fi
  exit 0
fi
exit 1
'

  local out
  if ! out="$(run_hook "$d" 2>&1)"; then
    fail_case "$name (unexpected exit non-zero: $out)"
    return
  fi
  if [[ ! -f "$d/state/enable_calls" ]] || [[ "$(wc -l <"$d/state/enable_calls")" -ne 1 ]]; then
    fail_case "$name (expected 1 enable call; out=$out)"
    return
  fi
  if [[ "$(<"$d/state/enable_calls")" != "daveplatt71.parallax-background" ]]; then
    fail_case "$name (wrong plugin enabled)"
    return
  fi
  pass_case "$name"
}

# Case 2: Real non-intro boot race: engine="none" with plugin enabled=true, then clobbered on poll 3
case2_boot_race_none() {
  local name="boot_race_engine_none_then_clobber"
  local d
  d="$(setup_case "$name" 1)"

  write_mock_omarchy "$d" '
if [[ "${1:-}" == "plugin" && "${2:-}" == "list" && "${3:-}" == "--json" ]]; then
  if [[ -f "$STATE_DIR/enabled" ]] || [[ ! -f "$STATE_DIR/clobbered" ]]; then
    echo "[{\"id\":\"daveplatt71.parallax-background\",\"enabled\":true}]"
  else
    echo "[{\"id\":\"omarchy.background\",\"enabled\":true},{\"id\":\"daveplatt71.parallax-background\",\"enabled\":false}]"
  fi
  exit 0
fi
if [[ "${1:-}" == "plugin" && "${2:-}" == "enable" ]]; then
  printf "%s\n" "${3:-}" >>"$STATE_DIR/enable_calls"
  : >"$STATE_DIR/enabled"
  exit 0
fi
exit 1
'

  write_mock_owe "$d" '
n=0
[[ -f "$STATE_DIR/owe_calls" ]] && n="$(<"$STATE_DIR/owe_calls")"
n=$((n + 1))
printf "%s" "$n" >"$STATE_DIR/owe_calls"
if [[ "$n" -le 2 ]]; then
  echo "{\"engine\":\"none\",\"intro\":false,\"source_kind\":\"still\"}"
else
  : >"$STATE_DIR/clobbered"
  echo "{\"engine\":\"shell\",\"intro\":false,\"source_kind\":\"still\"}"
fi
'

  write_mock_omarchy_shell "$d" '
if [[ -f "$STATE_DIR/enabled" ]]; then
  echo "true"
elif [[ -f "$STATE_DIR/clobbered" ]]; then
  echo "Function not found."
else
  echo "true"
fi
'

  local out
  if ! out="$(run_hook "$d" 2>&1)"; then
    fail_case "$name (unexpected failure: $out)"
    return
  fi
  if [[ ! -f "$d/state/enable_calls" ]] || [[ "$(wc -l <"$d/state/enable_calls")" -ne 1 ]]; then
    fail_case "$name (expected 1 enable call after owed clobber; out=$out)"
    return
  fi
  pass_case "$name"
}

# Case 3: TOCTOU race where plugin list returned enabled=true right before owe status flipped to shell
case3_toctou() {
  local name="toctou_requery_plugin_list"
  local d
  d="$(setup_case "$name" 1)"

  write_mock_omarchy "$d" '
if [[ "${1:-}" == "plugin" && "${2:-}" == "list" && "${3:-}" == "--json" ]]; then
  n=0
  [[ -f "$STATE_DIR/list_calls" ]] && n="$(<"$STATE_DIR/list_calls")"
  n=$((n + 1))
  printf "%s" "$n" >"$STATE_DIR/list_calls"
  if [[ "$n" -eq 1 ]]; then
    # Initial settle poll sees enabled: true before owed finishes clobbering
    echo "[{\"id\":\"daveplatt71.parallax-background\",\"enabled\":true}]"
  elif [[ -f "$STATE_DIR/enabled" ]]; then
    echo "[{\"id\":\"daveplatt71.parallax-background\",\"enabled\":true}]"
  else
    # Second query (after getParallax returned Function not found.) sees clobbered enabled: false
    echo "[{\"id\":\"omarchy.background\",\"enabled\":true},{\"id\":\"daveplatt71.parallax-background\",\"enabled\":false}]"
  fi
  exit 0
fi
if [[ "${1:-}" == "plugin" && "${2:-}" == "enable" ]]; then
  printf "%s\n" "${3:-}" >>"$STATE_DIR/enable_calls"
  : >"$STATE_DIR/enabled"
  exit 0
fi
exit 1
'

  write_mock_owe "$d" '
echo "{\"engine\":\"shell\",\"intro\":false,\"source_kind\":\"still\"}"
'

  write_mock_omarchy_shell "$d" '
if [[ -f "$STATE_DIR/enabled" ]]; then
  echo "true"
else
  echo "Function not found."
fi
'

  local out
  if ! out="$(run_hook "$d" 2>&1)"; then
    fail_case "$name (unexpected failure: $out)"
    return
  fi
  if [[ ! -f "$d/state/enable_calls" ]] || [[ "$(wc -l <"$d/state/enable_calls")" -ne 1 ]]; then
    fail_case "$name (expected 1 enable call after re-querying plugin list; out=$out)"
    return
  fi
  pass_case "$name"
}

# Case 4: --once mode immediate restore
case4_once() {
  local name="once_immediate_restore"
  local d
  d="$(setup_case "$name" 1)"

  write_mock_omarchy "$d" '
if [[ "${1:-}" == "plugin" && "${2:-}" == "list" && "${3:-}" == "--json" ]]; then
  echo "[{\"id\":\"daveplatt71.parallax-background\",\"enabled\":false}]"
  exit 0
fi
if [[ "${1:-}" == "plugin" && "${2:-}" == "enable" ]]; then
  printf "%s\n" "${3:-}" >>"$STATE_DIR/enable_calls"
  : >"$STATE_DIR/enabled"
  exit 0
fi
exit 1
'
  write_mock_owe "$d" '
echo "{\"engine\":\"shell\",\"intro\":false,\"source_kind\":\"still\"}"
'
  write_mock_omarchy_shell "$d" '
if [[ -f "$STATE_DIR/enabled" ]]; then
  echo "true"
else
  echo "Function not found."
fi
'

  local out
  if ! out="$(run_hook "$d" --once 2>&1)"; then
    fail_case "$name (unexpected failure: $out)"
    return
  fi
  if [[ ! -f "$d/state/enable_calls" ]] || [[ "$(wc -l <"$d/state/enable_calls")" -ne 1 ]]; then
    fail_case "$name (expected 1 enable call; out=$out)"
    return
  fi
  pass_case "$name"
}

# Case 5: Skips when video/GIF wallpaper is active (engine="renderer" or "none")
case5_media() {
  local engine_val="$1"
  local media_kind="$2"
  local name="skip_active_${engine_val}_${media_kind}_wallpaper"
  local d
  d="$(setup_case "$name" 1)"

  write_mock_omarchy "$d" '
if [[ "${1:-}" == "plugin" && "${2:-}" == "list" ]]; then
  echo "[{\"id\":\"daveplatt71.parallax-background\",\"enabled\":false}]"
  exit 0
fi
if [[ "${1:-}" == "plugin" && "${2:-}" == "enable" ]]; then
  printf "%s\n" "${3:-}" >>"$STATE_DIR/enable_calls"
  exit 0
fi
exit 1
'
  write_mock_owe "$d" "
echo '{\"engine\":\"$engine_val\",\"intro\":false,\"source_kind\":\"$media_kind\"}'
"
  write_mock_omarchy_shell "$d" '
echo "Function not found."
'

  local out
  if ! out="$(run_hook "$d" 2>&1)"; then
    fail_case "$name (unexpected failure: $out)"
    return
  fi
  if [[ -f "$d/state/enable_calls" ]]; then
    fail_case "$name (must not enable plugin while $media_kind is active; out=$out)"
    return
  fi
  pass_case "$name"
}

# Case 6: Skips when getParallax already returns true OR false
case6_already_active() {
  local val="$1"
  local name="skip_already_active_${val}"
  local d
  d="$(setup_case "$name" 1)"

  write_mock_omarchy "$d" '
if [[ "${1:-}" == "plugin" && "${2:-}" == "list" ]]; then
  echo "[{\"id\":\"daveplatt71.parallax-background\",\"enabled\":true}]"
  exit 0
fi
if [[ "${1:-}" == "plugin" && "${2:-}" == "enable" ]]; then
  printf "%s\n" "${3:-}" >>"$STATE_DIR/enable_calls"
  exit 0
fi
exit 1
'
  write_mock_owe "$d" '
echo "{\"engine\":\"shell\",\"intro\":false,\"source_kind\":\"still\"}"
'
  write_mock_omarchy_shell "$d" "
echo '$val'
"

  local out
  if ! out="$(run_hook "$d" --once 2>&1)"; then
    fail_case "$name (unexpected failure: $out)"
    return
  fi
  if [[ -f "$d/state/enable_calls" ]]; then
    fail_case "$name (must not enable when getParallax=$val)"
    return
  fi
  pass_case "$name"
}

# Case 7: Skips when manifest.json is missing
case7_missing_manifest() {
  local name="skip_missing_manifest"
  local d
  d="$(setup_case "$name" 0)"

  write_mock_omarchy "$d" '
touch "$STATE_DIR/called"
exit 1
'
  write_mock_owe "$d" '
touch "$STATE_DIR/called"
exit 1
'
  write_mock_omarchy_shell "$d" '
touch "$STATE_DIR/called"
exit 1
'

  local out
  if ! out="$(run_hook "$d" 2>&1)"; then
    fail_case "$name (unexpected failure: $out)"
    return
  fi
  if [[ -f "$d/state/called" ]]; then
    fail_case "$name (should exit early without calling tools)"
    return
  fi
  pass_case "$name"
}

# Case 8: Fails non-zero when enable runs but getParallax never responds
case8_verify_timeout() {
  local name="fail_when_selftest_times_out"
  local d
  d="$(setup_case "$name" 1)"

  write_mock_omarchy "$d" '
if [[ "${1:-}" == "plugin" && "${2:-}" == "list" ]]; then
  echo "[{\"id\":\"daveplatt71.parallax-background\",\"enabled\":false}]"
  exit 0
fi
if [[ "${1:-}" == "plugin" && "${2:-}" == "enable" ]]; then
  printf "%s\n" "${3:-}" >>"$STATE_DIR/enable_calls"
  exit 0
fi
exit 1
'
  write_mock_owe "$d" '
echo "{\"engine\":\"shell\",\"intro\":false,\"source_kind\":\"still\"}"
'
  write_mock_omarchy_shell "$d" '
echo "Function not found."
'

  local out rc=0
  out="$(TEST_VERIFY_TIMEOUT=0.3 run_hook "$d" --once 2>&1)" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    fail_case "$name (expected non-zero exit when getParallax never responds)"
    return
  fi
  if [[ ! -f "$d/state/enable_calls" ]] || [[ "$(wc -l <"$d/state/enable_calls")" -ne 1 ]]; then
    fail_case "$name (expected enable to be attempted once; out=$out)"
    return
  fi
  pass_case "$name"
}

# Case 9: Restores when owed is not running (owe status fails)
case9_owed_not_running() {
  local name="restore_when_owed_not_running"
  local d
  d="$(setup_case "$name" 1)"

  write_mock_omarchy "$d" '
if [[ "${1:-}" == "plugin" && "${2:-}" == "list" ]]; then
  enabled="false"
  [[ -f "$STATE_DIR/enabled" ]] && enabled="true"
  echo "[{\"id\":\"daveplatt71.parallax-background\",\"enabled\":$enabled}]"
  exit 0
fi
if [[ "${1:-}" == "plugin" && "${2:-}" == "enable" ]]; then
  printf "%s\n" "${3:-}" >>"$STATE_DIR/enable_calls"
  : >"$STATE_DIR/enabled"
  exit 0
fi
exit 1
'
  write_mock_owe "$d" '
exit 1
'
  write_mock_omarchy_shell "$d" '
if [[ -f "$STATE_DIR/enabled" ]]; then
  echo "true"
else
  echo "Function not found."
fi
'

  local out
  if ! out="$(run_hook "$d" 2>&1)"; then
    fail_case "$name (unexpected failure: $out)"
    return
  fi
  if [[ ! -f "$d/state/enable_calls" ]] || [[ "$(wc -l <"$d/state/enable_calls")" -ne 1 ]]; then
    fail_case "$name (expected restore when owed not running; out=$out)"
    return
  fi
  pass_case "$name"
}

# Case 10: Unknown argument rejected cleanly
case10_bad_arg() {
  local name="reject_unknown_arg"
  local d
  d="$(setup_case "$name" 1)"
  local rc=0
  run_hook "$d" --bogus >/dev/null 2>&1 || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    fail_case "$name (expected non-zero exit for --bogus)"
    return
  fi
  pass_case "$name"
}

case1
case2_boot_race_none
case3_toctou
case4_once
case5_media renderer video
case5_media renderer gif
case5_media none video
case6_already_active true
case6_already_active false
case7_missing_manifest
case8_verify_timeout
case9_owed_not_running
case10_bad_arg

echo "Summary: $pass_count passed, $fail_count failed"
if [[ "$fail_count" -ne 0 ]]; then
  exit 1
fi
