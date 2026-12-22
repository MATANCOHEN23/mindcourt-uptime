#!/usr/bin/env bash
# Runs scripts/uptime-check.sh against a stub curl. No network, no real sleeps.
# shellcheck disable=SC2016  # stub bodies and junk input must stay literal
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"

# Stub: each URL kind reads "<curl exit> <http code> <body>" lines from a plan
# file, one line per call; the last line repeats.
cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
out=/dev/null; fmt=""; url=""; title=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;; -w) fmt="$2"; shift ;;
    -H) case "$2" in Title:*) title="$2" ;; esac; shift ;;
    -d) data="$2"; shift ;; -A|-m) shift ;; -*) ;; *) url="$1" ;;
  esac; shift
done
case "$url" in
  */api/coach/me) k=api ;; */coach) k=page ;; */uptime-synthetic-failure) k=synthetic ;;
  *control*) k=control ;; *ntfy*) k=ntfy; echo "$title | ${data:-}" >> "$CASE/pushes" ;;
esac
n=$(( $(cat "$CASE/$k.n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$CASE/$k.n"
total=$(wc -l < "$CASE/$k"); [ "$n" -gt "$total" ] && n=$total
read -r rc code body <<EOF
$(sed -n "${n}p" "$CASE/$k")
EOF
printf '%s' "$body" > "$out"
[ -n "$fmt" ] && printf '%s' "$code"
exit "$rc"
STUB
printf '#!/bin/sh\necho "$1" >> "$CASE/sleeps"\n' > "$T/bin/sleep"
chmod +x "$T/bin/curl" "$T/bin/sleep"

pass=0; bad=0
begin() { # name; healthy defaults, previous state up
  NAME="$1"; CASE="$T/case$((pass + bad))-$RANDOM"; export CASE; mkdir -p "$CASE"
  echo "0 200" > "$CASE/page"; echo "0 401" > "$CASE/api"
  echo '0 404 {"ok":false}' > "$CASE/synthetic"
  echo "0 200" > "$CASE/control"; echo "0 200" > "$CASE/ntfy"
  : > "$CASE/pushes"; : > "$CASE/sleeps"; : > "$CASE/output"; SYN=false
}
run() {
  PATH="$T/bin:$PATH" BASE_URL=https://site.test CONTROL_URL=https://control.test \
    NTFY_URL=https://ntfy.test NTFY_TOPIC="${TOPIC-topic}" STATE_FILE="$CASE/state" \
    SYNTHETIC_FAILURE="$SYN" GITHUB_OUTPUT="$CASE/output" GITHUB_STEP_SUMMARY="$CASE/summary" \
    bash "$ROOT/scripts/uptime-check.sh" > "$CASE/log" 2>&1
  RC=$?; rm -f "$CASE"/*.n
}
check() { # description, command...
  local d="$1"; shift
  if "$@"; then pass=$((pass + 1)); else bad=$((bad + 1)); echo "not ok - $NAME: $d"; sed 's/^/    /' "$CASE/log"; fi
}
both() { echo "$1" > "$CASE/page"; echo "$1" > "$CASE/api"; }
rc_is() { [ "$RC" = "$1" ]; }
pushes() { [ "$(wc -l < "$CASE/pushes" | tr -d ' ')" = "$1" ]; }
sleeps() { [ "$(wc -l < "$CASE/sleeps" | tr -d ' ')" = "$1" ]; }
state() { [ "$(cut -d' ' -f1 "$CASE/state" 2>/dev/null)" = "$1" ]; }
no_state() { [ ! -e "$CASE/state" ] && [ ! -s "$CASE/output" ]; }
logged() { grep -q -- "$1" "$CASE/log"; }

begin "healthy"; run
check "exits 0" rc_is 0; check "no push" pushes 0; check "no waits" sleeps 0; check "state untouched" no_state

begin "blip that clears on the second attempt"
printf '0 530 error code: 1033\n0 200\n' > "$CASE/page"; run
check "exits 0" rc_is 0; check "no push" pushes 0; check "one wait" sleeps 1; check "state untouched" no_state

begin "confirmed outage, then still down, then recovery"
both "0 530 error code: 1033"; run
check "exits 1" rc_is 1; check "one push" pushes 1; check "three waits" sleeps 3
check "state saved" state down; check "workflow told to save" grep -q state_changed=true "$CASE/output"
check "cause named" logged "cause=tunnel http=530 after 4 attempts"
: > "$CASE/output"; run
check "still exits 1" rc_is 1; check "no second push" pushes 1; check "nothing to save" test ! -s "$CASE/output"
echo "0 200" > "$CASE/page"; echo "0 401" > "$CASE/api"; run
check "recovery exits 0" rc_is 0; check "one recovery push" pushes 2; check "state up" state up
run; check "quiet afterwards" pushes 2

begin "push not delivered is retried on the next run"
both "0 530 x"; echo "0 500" > "$CASE/ntfy"; run
check "exits 1" rc_is 1; check "state not advanced" no_state
echo "0 200" > "$CASE/ntfy"; run
check "sent on the next run" pushes 2; check "state down" state down

begin "recovery push not delivered is retried"
echo "down 1700000000" > "$CASE/state"; echo "0 500" > "$CASE/ntfy"; run
check "exits 0" rc_is 0; check "kept as recovering" state recovering
echo "0 200" > "$CASE/ntfy"; run; check "then up" state up

begin "missing topic"
both "0 530 x"; TOPIC="" run
check "still fails the run" rc_is 1; check "no push" pushes 0; check "state not advanced" no_state

begin "runner without internet"
both "6 000"; echo "6 000" > "$CASE/control"; run
check "inconclusive, exits 0" rc_is 0; check "no push" pushes 0; check "state untouched" no_state

begin "synthetic failure"
SYN=true; run
check "exits 1" rc_is 1; check "one push" pushes 1; check "marked as a test" grep -q "בדיקה" "$CASE/pushes"; check "real state untouched" no_state

begin "synthetic run during a real outage"
SYN=true; both "0 530 x"; run
check "real alert wins" state down; check "one push" pushes 1

begin "corrupt state file"
echo 'junk $(touch /tmp/x)' > "$CASE/state"; run
check "treated as up" rc_is 0; check "no push" pushes 0

cause() { # expected cause, plan line for both URLs
  begin "cause $1 from: $2"; both "$2"; run
  check "classified" logged "cause=$1 http="; check "alerted once" pushes 1
}
cause dns "6 000"; cause connect "7 000"; cause timeout "28 000"; cause tls "60 000"; cause network "56 000"
cause tunnel "0 530 error code: 1033"; cause dns "0 530 error code: 1016"; cause tunnel "0 530 error code: 1033 ray 91016"; cause edge "0 522"
cause crm '0 502 {"ok":false}'; cause origin "0 502 <html>Bad gateway</html>"
cause blocked "0 403"; cause app "0 500"; cause app "0 404"

begin "page fine, API broken"
echo "0 200" > "$CASE/api"; run
check "login no longer required is a failure" logged "cause=app http=200"

# The probe exits 1 on an outage, so a save step without always() would never
# store "down" and every run would alert again.
begin "workflow wiring"; : > "$CASE/log"
WF="$ROOT/.github/workflows/uptime.yml"
save_step() { grep -A3 'name: Save the up/down state' "$WF" | grep -q 'if: always() && steps.probe.outputs.state_changed'; }
check "state is saved after a failed probe" save_step
check "synthetic flag reaches the script" grep -q 'SYNTHETIC_FAILURE: ' "$WF"
check "workflow runs this script" grep -q 'run: bash scripts/uptime-check.sh' "$WF"

begin "control host"; : > "$CASE/log"
not_cloudflare() { ! grep 'CONTROL_URL:-' "$ROOT/scripts/uptime-check.sh" | grep -qi cloudflare; }
check "is not on Cloudflare" not_cloudflare

echo "passed $pass, failed $bad"
[ "$bad" = 0 ]
