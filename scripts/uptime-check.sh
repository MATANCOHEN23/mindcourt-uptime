#!/usr/bin/env bash
# Outside-in uptime probe with confirmed, de-duplicated alerts.
#
# One run probes every URL. If anything is wrong it probes again with growing
# waits, and only a failure that survives every attempt counts as an outage.
# The up/down state lives in one small file that the workflow keeps in the
# Actions cache, so an outage pushes one alert and its end pushes one recovery.
#
# Exit 0: healthy, or the runner itself had no internet (nothing was proven).
# Exit 1: confirmed failure (also on later runs while the outage lasts, so the
#         run history stays truthful; only the push is de-duplicated).
#
# Works on bash 3.2 (macOS) and on ubuntu-latest. Needs only curl.
set -u

BASE_URL="${BASE_URL:-https://app.mindcourt.co.il}"
# Not on Cloudflare: a Cloudflare incident must not look like a runner problem.
CONTROL_URL="${CONTROL_URL:-https://www.gstatic.com/generate_204}"
NTFY_URL="${NTFY_URL:-https://ntfy.sh}"
NTFY_TOPIC="${NTFY_TOPIC:-}"
STATE_FILE="${STATE_FILE:-.uptime-state/state}"
SYNTHETIC_FAILURE="${SYNTHETIC_FAILURE:-false}"
# Waits between attempts. Four attempts over 85 s, all probes in parallel with
# a 15 s cap: worst case 145 s, inside the job's 4 minute timeout.
RETRY_WAITS="${RETRY_WAITS:-15 30 40}"
PROBE_TIMEOUT="${PROBE_TIMEOUT:-15}"
# Cloudflare answers 403 to generic scripted clients, so the check identifies
# itself with a fixed User-Agent (verified 2026-10-06).
UA="MindCourt-Uptime/1 (+github-actions)"

WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT

# classify CURL_EXIT HTTP_CODE BODY_FILE WANTED -> one cause word
classify() {
  local rc="$1" code="$2" body="$3" want="$4"
  case "$rc" in
    0) ;;
    6) echo dns; return ;;
    7) echo connect; return ;;
    28) echo timeout; return ;;
    35|51|53|54|58|59|60|66|77|80|82|83|90|91) echo tls; return ;;
    *) echo network; return ;;
  esac
  [ "$code" = "$want" ] && { echo ok; return; }
  case "$code" in
    530)
      # 1033 is "tunnel has no connection"; 1016 is a broken DNS target.
      if grep -q 'error code: 1016' "$body" 2>/dev/null; then echo dns; else echo tunnel; fi ;;
    52[0-7]) echo edge ;;
    502|503|504)
      # The gateway answers in its own JSON when it is alive and the CRM behind
      # it is not. Any other 5xx page comes from the edge: no local answer.
      if grep -q '"ok"[[:space:]]*:[[:space:]]*false' "$body" 2>/dev/null; then
        echo crm
      else
        echo origin
      fi ;;
    403|429) echo blocked ;;
    *) echo app ;;
  esac
}

describe() { # cause -> Hebrew sentence for the phone
  case "$1" in
    dns) echo "שם הדומיין לא נפתר (DNS)." ;;
    tls) echo "תקלה בתעודת האבטחה או בחיבור המוצפן (TLS)." ;;
    connect) echo "אין חיבור לשרתי Cloudflare." ;;
    timeout) echo "אין תשובה בזמן סביר." ;;
    network) echo "החיבור נקטע באמצע." ;;
    tunnel) echo "המנהרה מנותקת. המק כבוי, ישן או בלי אינטרנט." ;;
    edge) echo "Cloudflare לא מצליח לקבל תשובה מהמק." ;;
    origin) echo "המנהרה מחוברת אבל השרת המקומי במק לא עונה." ;;
    crm) echo "המנהרה והשער עובדים, ה-CRM עצמו לא עונה." ;;
    blocked) echo "Cloudflare חסם את הבדיקה. ייתכן שהאתר תקין, כדאי לפתוח אותו מהטלפון." ;;
    app) echo "השרת עונה, אבל בתשובה לא צפויה." ;;
    *) echo "סיבה לא ידועה." ;;
  esac
}

probe() { # index url wanted
  local i="$1" url="$2" want="$3" code rc
  code="$(curl -s -o "$WORK/$i.body" -w '%{http_code}' -A "$UA" -m "$PROBE_TIMEOUT" "$url")"
  rc=$?
  [ -f "$WORK/$i.body" ] || : > "$WORK/$i.body"
  printf '%s %s\n' "$(classify "$rc" "$code" "$WORK/$i.body" "$want")" "${code:-000}" > "$WORK/$i.result"
}

URLS=("$BASE_URL/coach" "$BASE_URL/api/coach/me")
# 200 = page served through the tunnel. 401 = the CRM is alive and still
# requires login.
WANTS=(200 401)
if [ "$SYNTHETIC_FAILURE" = "true" ]; then
  URLS+=("$BASE_URL/uptime-synthetic-failure")
  WANTS+=(401)
fi

CAUSE=""; FAILED_CODE=""; REAL_FAILURE=false
probe_all() { # sets CAUSE / FAILED_CODE to the first failing URL
  local i cause code pids=""
  CAUSE=ok; FAILED_CODE=""; REAL_FAILURE=false
  for i in "${!URLS[@]}"; do
    probe "$i" "${URLS[$i]}" "${WANTS[$i]}" &
    pids="$pids $!"
  done
  # shellcheck disable=SC2086
  wait $pids
  for i in "${!URLS[@]}"; do
    read -r cause code < "$WORK/$i.result"
    if [ "$cause" = ok ]; then
      echo "OK   ${URLS[$i]} -> $code"
    else
      echo "FAIL ${URLS[$i]} -> $code (expected ${WANTS[$i]}, cause: $cause)"
      [ "$CAUSE" = ok ] && { CAUSE="$cause"; FAILED_CODE="$code"; }
      [ "$i" -lt 2 ] && REAL_FAILURE=true
    fi
  done
  [ "$CAUSE" = ok ]
}

# --- state: "up", or "down <epoch>", or "recovering <epoch>" ------------------
# "recovering" means the site is back but the recovery push did not go out yet.
STATE=up; SINCE=0
read_state() {
  local s="" t=""
  [ -f "$STATE_FILE" ] && read -r s t < "$STATE_FILE"
  case "$s" in down|recovering) STATE="$s" ;; *) STATE=up ;; esac
  case "$t" in ''|*[!0-9]*) SINCE=0 ;; *) SINCE="$t" ;; esac
}
write_state() {
  mkdir -p "$(dirname "$STATE_FILE")"
  echo "$1 ${2:-0}" > "$STATE_FILE"
  [ -n "${GITHUB_OUTPUT:-}" ] && echo "state_changed=true" >> "$GITHUB_OUTPUT"
  echo "state: $1"
}

push() { # title body priority tag; true only when ntfy accepted it
  local code
  if [ -z "$NTFY_TOPIC" ]; then
    echo "::warning title=No phone alert::NTFY_TOPIC is not set"
    return 1
  fi
  code="$(curl -s -o /dev/null -w '%{http_code}' -m 15 \
    -H "Title: $1" -H "Priority: $3" -H "Tags: $4" -d "$2" \
    "$NTFY_URL/$NTFY_TOPIC")" || code=000
  if [ "$code" = 200 ]; then echo "push sent"; return 0; fi
  echo "::warning title=Phone alert not delivered::ntfy answered $code"
  return 1
}

summary() { [ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "$1" >> "$GITHUB_STEP_SUMMARY"; return 0; }

main() {
  local attempt=1 wait now minutes
  read_state
  echo "attempt 1 (previous state: $STATE)"
  if ! probe_all; then
    for wait in $RETRY_WAITS; do
      sleep "$wait"
      attempt=$((attempt + 1))
      echo "attempt $attempt"
      probe_all && break
    done
  fi
  now="$(date +%s)"

  if [ "$CAUSE" = ok ]; then
    [ "$attempt" -gt 1 ] && echo "::notice title=Short blip::healthy on attempt $attempt, no alert"
    if [ "$STATE" != up ]; then
      minutes=$(( (now - SINCE) / 60 ))
      if push "MindCourt חזר לעבוד" "דף המאמנים וה-CRM עונים שוב מבחוץ. ההתראה נשלחה לפני כ-$minutes דקות." default white_check_mark; then
        write_state up
      elif [ "$STATE" = down ]; then
        write_state recovering "$SINCE"
      fi
    fi
    summary "Healthy (attempt $attempt)."
    return 0
  fi

  # Nothing answered at all: is it the site, or this runner's own network?
  case "$CAUSE" in
    dns|connect|timeout|tls|network)
      if ! curl -s -o /dev/null -m "$PROBE_TIMEOUT" "$CONTROL_URL"; then
        echo "::warning title=Inconclusive::this runner has no working internet; state left unchanged"
        summary "Inconclusive: runner network problem."
        return 0
      fi ;;
  esac

  echo "::error title=MindCourt check failed::cause=$CAUSE http=$FAILED_CODE after $attempt attempts"
  summary "Failed after $attempt attempts. Cause: $CAUSE (HTTP $FAILED_CODE)."

  if [ "$REAL_FAILURE" = false ]; then
    # Only the synthetic URL failed: prove the push path, keep the real state.
    push "בדיקה: התראת MindCourt עובדת" "זו בדיקה יזומה. האתר תקין." default test_tube || true
    return 1
  fi
  if [ "$STATE" = down ]; then
    echo "already alerted, no second push"
  elif [ "$STATE" = recovering ]; then
    # It failed again before the recovery push went out: same incident.
    write_state down "$SINCE"
  elif push "MindCourt לא עונה מבחוץ" "$(describe "$CAUSE") (קוד $FAILED_CODE, $attempt בדיקות ברצף)" high rotating_light; then
    write_state down "$now"
  fi
  return 1
}

main
