#!/usr/bin/env bash
set -euo pipefail

app_ref=${1:?Pass the installed Flatpak ref as APP_ID//BRANCH}
test_dir=$(mktemp -d)
instance_file="$test_dir/instance"
app_pid=
portal_pid=

# Use a private Wayland display. The Copilot launch is its only application.
export XDG_RUNTIME_DIR="$test_dir/runtime"
export WAYLAND_DISPLAY=wayland-smoke-test
mkdir -m 700 "$XDG_RUNTIME_DIR"
weston --backend=headless --renderer=pixman --socket="$WAYLAND_DISPLAY" \
  --no-config --idle-time=0 --debug >"$test_dir/weston.log" 2>&1 &
weston_pid=$!

# shellcheck disable=SC2329
cleanup() {
  if [[ -s "$instance_file" ]]; then
    flatpak kill "$(<"$instance_file")" 2>/dev/null || true
  fi
  if [[ -n "$app_pid" ]]; then
    kill "$app_pid" 2>/dev/null || true
    wait "$app_pid" 2>/dev/null || true
  fi
  kill "$weston_pid" 2>/dev/null || true
  wait "$weston_pid" 2>/dev/null || true
  if [[ -n "$portal_pid" ]]; then
    kill "$portal_pid" 2>/dev/null || true
    wait "$portal_pid" 2>/dev/null || true
  fi
  rm -rf "$test_dir"
}
trap cleanup EXIT

fail() {
  printf '%s\n' "$1" >&2
  for log in "$test_dir"/*.log; do
    if [[ -s "$log" ]]; then
      printf '\n%s\n' "${log##*/}" >&2
      cat "$log" >&2
    fi
  done
  exit 1
}

# Glycin uses this portal to launch its image loaders in a tighter sandbox.
# Start it explicitly in the CI job's private D-Bus session.
/app/libexec/flatpak-portal >"$test_dir/flatpak-portal.log" 2>&1 &
portal_pid=$!
if ! gdbus wait --session --timeout=10 org.freedesktop.portal.Flatpak; then
  fail 'The Flatpak sub-sandbox portal did not start.'
fi

deadline=$((SECONDS + 10))
until [[ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]]; do
  if (( SECONDS >= deadline )) || ! kill -0 "$weston_pid" 2>/dev/null; then
    fail 'Weston did not start.'
  fi
  sleep 0.25
done

flatpak run --user --instance-id-fd=3 "$app_ref" \
  3>"$instance_file" >"$test_dir/copilot.log" 2>&1 &
app_pid=$!

deadline=$((SECONDS + 30))
while (( SECONDS < deadline )); do
  if ! kill -0 "$app_pid" 2>/dev/null; then
    status=0
    wait "$app_pid" || status=$?
    app_pid=
    fail "Copilot exited before opening its window (exit status $status)."
  fi
  if ! timeout 3s weston-debug scene-graph >"$test_dir/scene" 2>"$test_dir/weston-debug.log"; then
    fail 'Could not read the Weston scene graph.'
  fi
  # A mapped xdg_toplevel identifies an application window in this session.
  if awk '
    /^[[:space:]]*View / {
      if (window) mapped = 1
      window = /\(role xdg_toplevel,/
    }
    /\[(view|surface) is not mapped!\]/ { window = 0 }
    END { exit !(mapped || window) }
  ' "$test_dir/scene" && kill -0 "$app_pid" 2>/dev/null; then
    echo 'GitHub Copilot opened a Wayland window.'
    exit 0
  fi
  sleep 0.25
done

fail 'GitHub Copilot did not open a window within 30 seconds.'
