#!/usr/bin/env bash
set -euo pipefail

app_ref=${1:?Pass the installed Flatpak ref as APP_ID//BRANCH}
test_dir=$(mktemp -d)
instance_file="$test_dir/instance"
app_pid=
test_helper=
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
  if [[ -n "$test_helper" ]]; then
    rm -f -- "$test_helper"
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

# One-off PR diagnostic. The bundle was already generated from the pristine
# install. Only the runner's installed checkout receives this executable.
if [[ "${GITHUB_EVENT_NAME:-}" == pull_request ]]; then
  location=$(flatpak --user info --show-location "$app_ref")
  helper_path="$location/files/extra/copilot/bin/github-app-host-spawn"
  if [[ -e "$helper_path" || -L "$helper_path" ]]; then
    fail 'Expected the test installation to lack github-app-host-spawn.'
  fi
  permissions=$(flatpak --user info --show-permissions "$app_ref")
  printf 'Flatpak permissions for the diagnostic:\n%s\n' "$permissions"
  if grep -Eq '^org\.freedesktop\.(Flatpak|\*)=(own|talk)$|^sockets=(.*;)?session-bus(;|$)' <<< "$permissions"; then
    fail 'Unexpected host session bus access in the diagnostic installation.'
  fi
  cc -x c -o "$test_dir/github-app-host-spawn" - <<'C'
int main(void) {
    return 73;
}
C
  test_helper="$helper_path"
  install -m 755 "$test_dir/github-app-host-spawn" "$test_helper"
  echo 'Installed the test-only host-spawn stub in the runner checkout.'

  # Glycin starts its image loader through the Flatpak sub-sandbox portal.
  /app/libexec/flatpak-portal >"$test_dir/flatpak-portal.log" 2>&1 &
  portal_pid=$!
  if ! gdbus wait --session --timeout=10 org.freedesktop.portal.Flatpak; then
    fail 'The Flatpak sub-sandbox portal did not start.'
  fi
  # Expand the runtime directory from the environment inside the Flatpak.
  # shellcheck disable=SC2016
  if timeout 10s flatpak run --user --command=sh "$app_ref" -c '
    env -i XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" flatpak-spawn --sandbox \
      --watch-bus --directory=/ /usr/bin/test -r /.flatpak-info
  '; then
    echo 'The Flatpak sub-sandbox probe passed.'
  else
    echo 'The Flatpak sub-sandbox probe failed.' >&2
  fi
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
    if [[ -n "$test_helper" ]]; then
      fail 'Diagnostic passed with the stub. The unmodified package still lacks the upstream helper.'
    fi
    exit 0
  fi
  sleep 0.25
done

fail 'GitHub Copilot did not open a window within 30 seconds.'
