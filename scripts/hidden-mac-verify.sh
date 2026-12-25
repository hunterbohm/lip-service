#!/bin/bash
# Proves a Lip Service build works on a hidden Mac, a macOS VM on the mini that nobody watches. It builds the app (or
# takes one with --app), starts a fresh copy of the hidden Mac, installs the app there, grants the microphone, caches
# the speech models, then runs the self-test, a microphone smoke test, a soak of many microphone starts and stops with no
# device change, and two runs that start and stop the microphone while scripts/audio-churn.swift adds, removes and
# re-rates audio devices around it. The soak and the busy churn run twice, the second time with every input reported as
# Bluetooth, which the copy has none of, to run the Bluetooth path. A last run does that while the churn tool switches the
# device's sample rate back and forth, as a headset does. It copies the results and any Dictation crash reports back, takes
# a screenshot, and always stops the copy. It mutes the copy first, so the tests make no sound on the mini.
# --quick is for work in progress. It runs every check with soaks of 500 rounds instead of 1500, which saves about 15
# minutes and misses a small memory leak (see soak in hidden-mac-vm.sh). Do the full run before a release.
#
# usage: scripts/hidden-mac-verify.sh [--job NAME] [--app PATH] [--rounds N] [--cycles N] [--soak-rounds N] [--quick]
#                                     [--results DIR] [--keep] [--skip-models]
# Run it on the MacBook, or on the mini itself. HIDDEN_MAC_HOST names the mini's ssh host and hostname (default mini).
# Exits 0 when every check passes, 1 when one fails, 2 when the setup fails.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
job="ls-verify-$(printf '%04x' "$RANDOM")"
app=""
rounds=100
cycles=200
soak_rounds=1500
results=""
keep=0
skip_models=0
while (($#)); do
    case "$1" in
        --job) job="$2"; shift 2 ;;
        --app) app="$2"; shift 2 ;;
        --rounds) rounds="$2"; shift 2 ;;
        --cycles) cycles="$2"; shift 2 ;;
        --soak-rounds) soak_rounds="$2"; shift 2 ;;
        --quick) soak_rounds=500; shift ;;
        --results) results="$2"; shift 2 ;;
        --keep) keep=1; shift ;;
        --skip-models) skip_models=1; shift ;;
        *) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
    esac
done
if [[ ! "$soak_rounds" =~ ^[1-9][0-9]*$ ]] || ((soak_rounds < 100)); then
    printf -- '--soak-rounds must be 100 or more: the soak measures memory growth from round 50. --quick runs 500.\n' >&2
    exit 2
fi
results="${results:-$root/.tmp/hidden-mac-verify/$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$results"

mini="${HIDDEN_MAC_HOST:-mini}"
if [[ "$(hostname -s)" == "$mini" ]]; then
    host=""
    hm() { hidden-mac "$@"; }
    stage="/tmp/$job"
    mkdir -p "$stage"
    to_stage() { cp "$@" "$stage/"; }
    from_stage() { cp -R "$stage/$1" "$2"; }
else
    host="$mini"
    hm() { ssh "$host" "hidden-mac $(printf '%q ' "$@")"; }
    stage="/tmp/$job"
    ssh "$host" "mkdir -p '$stage'" || { printf 'Could not reach %s over ssh.\n' "$host" >&2; exit 2; }
    to_stage() { scp -q -r "$@" "$host:$stage/"; }
    from_stage() { scp -q -r "$host:$stage/$1" "$2"; }
fi
vm() { hm "$job" exec "$@"; }

work=""
setup=1  # Until the checks start in the copy. A run that ends before that has shown nothing about the app.
cleanup() {
    local code=$?
    ((setup)) && code=2
    [[ -z "$work" ]] || rm -rf "$work"
    if ((keep)); then
        printf 'The copy %s keeps running. Stop it with: hidden-mac stop %s\n' "$job" "$job" >&2
    else
        hm stop "$job" > /dev/null 2>&1 || printf 'Could not stop %s. Run: hidden-mac stop %s\n' "$job" "$job" >&2
    fi
    if [[ -n "$host" ]]; then ssh "$host" "rm -rf '$stage'" > /dev/null 2>&1 || true; else rm -rf "$stage"; fi
    exit "$code"
}
trap cleanup EXIT

work="$(mktemp -d)"

if [[ -z "$app" ]]; then
    "$root/scripts/build-app.sh"
    app="$root/dist/Lip Service.app"
fi
[[ -d "$app" ]] || { printf 'No app at %s\n' "$app" >&2; exit 2; }
swiftc -O "$root/scripts/audio-churn.swift" -o "$work/audio-churn"
ditto -c -k --keepParent "$app" "$work/app.zip"
cp "$root/scripts/hidden-mac-vm.sh" "$root/scripts/fetch-models.sh" "$root/scripts/models.lock" "$work/"

to_stage "$work/audio-churn" "$work/app.zip" "$work/hidden-mac-vm.sh" "$work/fetch-models.sh" "$work/models.lock"
started=0
for attempt in 1 2 3; do
    if hm "$job" start; then started=1; break; fi
    sleep 30
done
((started)) || { printf 'The hidden Mac copy did not start.\n' >&2; exit 2; }

vm 'osascript -e "set volume with output muted"' > /dev/null
if [[ "$(vm 'osascript -e "output muted of (get volume settings)"' | tr -d '\r\n')" != true ]]; then
    printf 'The copy is not muted. Stopping before any sound plays.\n' >&2
    exit 2
fi

vm "rm -rf ~/ls-verify && mkdir -p ~/ls-verify/app ~/ls-verify/out ~/ls-verify/scripts"
for file in audio-churn app.zip hidden-mac-vm.sh; do hm "$job" cp "$stage/$file" ":ls-verify/$file" > /dev/null; done
for file in fetch-models.sh models.lock; do hm "$job" cp "$stage/$file" ":ls-verify/scripts/$file" > /dev/null; done
vm "cd ~/ls-verify && chmod +x audio-churn hidden-mac-vm.sh scripts/fetch-models.sh && ditto -x -k app.zip app && ls app"

skip=""
((skip_models)) && skip="SKIP_MODELS=1"
vm "cd ~/ls-verify && ROUNDS=$rounds CYCLES=$cycles SOAK_ROUNDS=$soak_rounds $skip nohup ./hidden-mac-vm.sh > out/run.log 2>&1 < /dev/null & echo started" > /dev/null
printf 'Running on %s. This takes about 30 minutes, or 15 with --quick, and 10 more on a copy that has no speech models yet.\n' "$job"

setup=0
waited=0
until vm "test -e ~/ls-verify/out/done" > /dev/null 2>&1; do
    sleep 10
    waited=$((waited + 10))
    if ((waited > 3600)); then printf 'Timed out after 60 minutes.\n' >&2; break; fi
done

mkdir -p "$results/out" "$results/crash-reports"
vm "cat ~/ls-verify/out/summary.txt" > "$results/summary.txt" 2>&1 || true
for file in $(vm "ls ~/ls-verify/out" 2> /dev/null | tr -d '\r'); do
    vm "cat ~/ls-verify/out/$file" > "$results/out/$file" 2> /dev/null || true
done
for report in $(vm 'ls ~/Library/Logs/DiagnosticReports/Dictation-* ~/Library/Logs/DiagnosticReports/Retired/Dictation-* 2>/dev/null' | tr -d '\r'); do
    vm "cat '$report'" > "$results/crash-reports/$(basename "$report")" 2> /dev/null || true
done
hm "$job" screenshot "$stage/screen.png" > /dev/null 2>&1 && from_stage screen.png "$results/screen.png" || true

cat "$results/summary.txt"
printf 'Results: %s\n' "$results"
if grep -q 'FAIL' "$results/summary.txt" || [[ -n "$(ls -A "$results/crash-reports")" ]] || ! grep -q '^busy churn:' "$results/summary.txt" || ! grep -q '^soak, no churn:' "$results/summary.txt" \
    || ! grep -q '^busy churn, Bluetooth path:' "$results/summary.txt" || ! grep -q '^soak, Bluetooth path:' "$results/summary.txt" \
    || ! grep -q '^Bluetooth path, rate flips:' "$results/summary.txt"; then
    exit 1
fi
