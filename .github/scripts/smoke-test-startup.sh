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

# Compare the helper and Copilot's direct request with the stock tool in the
# same sandbox. A default installation must reject both with the same error.
if ! timeout 15s flatpak run --user --command=bash "$app_ref" -s \
  >"$test_dir/host-spawn.log" 2>&1 <<'BASH'
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
helper=/app/extra/copilot/bin/github-app-host-spawn
options=(--host --watch-bus --unset-env=FLATPAK_ID --directory=/)
host_command=(/usr/bin/true)
if [[ $(type -P flatpak-spawn) != /usr/bin/flatpak-spawn ]]; then
  echo 'Expected flatpak-spawn from the Flatpak runtime.' >&2
  exit 1
fi
printf 'TEST_VALUE=with spaces\nsecond line\0' >"$work/env"
copilot_args=("${options[@]}" -- "$helper" --env-file "$work/env" \
  --preserve-descendants -- "${host_command[@]}")
printf '%s\0' "${copilot_args[@]}" >"$work/invocation"

expected=0
/usr/bin/flatpak-spawn "${options[@]}" --env-fd=3 -- "${host_command[@]}" \
  3<"$work/env" >"$work/expected.out" 2>"$work/expected.err" || expected=$?
cat "$work/expected.err"
[[ $expected -ne 0 ]]
grep -qF org.freedesktop.Flatpak "$work/expected.err"

probe() {
  local status=0
  "$@" >"$work/actual.out" 2>"$work/actual.err" || status=$?
  if [[ $status -ne $expected ]] || ! cmp "$work/expected.out" "$work/actual.out" ||
     ! cmp "$work/expected.err" "$work/actual.err"; then
    printf 'Host spawn returned %s, expected %s\n' "$status" "$expected" >&2
    cat "$work/actual.err" >&2
    return 1
  fi
}
probe env GITHUB_APP_FLATPAK_INVOCATION="$work/invocation" "$helper" --flatpak-spawn
probe flatpak-spawn "${copilot_args[@]}"
BASH
then
  fail 'The host-spawn helper did not preserve the stock Flatpak denial.'
fi
cat "$test_dir/host-spawn.log"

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
    grep -m1 -F 'Could not read the host login shell' "$test_dir/copilot.log" || true
    echo 'GitHub Copilot opened a Wayland window.'
    exit 0
  fi
  sleep 0.25
done

fail 'GitHub Copilot did not open a window within 30 seconds.'
