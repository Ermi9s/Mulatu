#!/usr/bin/env bash
# metrics.sh: Summarize per-(role, cli, model) pass rate, duration, and token telemetry from plan/metrics.jsonl.
# Usage: ./mulatu/metrics.sh [--task <id>]
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
METRICS_FILE="${METRICS_FILE:-$DIR/plan/metrics.jsonl}"
FILTER_ID=""

while [ $# -gt 0 ]; do
  case "$1" in
    --task)   FILTER_ID="${2:?--task requires a value}"; shift 2 ;;
    --task=*) FILTER_ID="${1#--task=}"; shift ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [ ! -f "$METRICS_FILE" ] || [ ! -s "$METRICS_FILE" ]; then
  echo "No metrics recorded yet ($METRICS_FILE)."
  exit 0
fi

awk -v filter_id="$FILTER_ID" '
function extract_str(line, key,    pat, s) {
  pat = "\"" key "\":\"[^\"]*\""
  if (match(line, pat)) {
    s = substr(line, RSTART + length(key) + 4, RLENGTH - length(key) - 5)
    return s
  }
  return ""
}
function extract_num(line, key,    pat, s) {
  pat = "\"" key "\":[0-9]+"
  if (match(line, pat)) {
    s = substr(line, RSTART + length(key) + 3, RLENGTH - length(key) - 3)
    return s + 0
  }
  return 0
}
{
  id = extract_str($0, "id")
  if (filter_id != "" && id != filter_id) next
  role = extract_str($0, "role")
  cli = extract_str($0, "cli")
  model = extract_str($0, "model")
  outcome = extract_str($0, "outcome")
  tokens = extract_str($0, "tokens")
  dur = extract_num($0, "duration_s")
  if (role == "" || cli == "") next

  key = role "|" cli "|" model
  runs[key]++
  total_dur[key] += dur
  if (outcome == "pass" || outcome == "approved") passes[key]++
  if (role == "escalate") escalations++
  if (tokens ~ /^[0-9]+$/) {
    tok_sum[key] += (tokens + 0)
    tok_cnt[key]++
  }
  total_runs++
}
END {
  if (total_runs == 0) {
    print "No matching metrics."
    exit 0
  }
  printf "%-10s %-10s %-26s %5s %6s %7s %8s %10s\n", "ROLE", "CLI", "MODEL", "RUNS", "PASS", "RATE", "AVG_DUR", "TOKENS"
  for (k in runs) {
    split(k, parts, "|")
    p = passes[k] + 0
    r = runs[k] + 0
    rate = (r > 0) ? sprintf("%.0f%%", (p * 100.0) / r) : "0%"
    avgd = (r > 0) ? sprintf("%.1fs", total_dur[k] / r) : "0.0s"
    toks = (tok_cnt[k] > 0) ? sprintf("%d(%d/%d)", tok_sum[k], tok_cnt[k], r) : "unknown"
    printf "%-10s %-10s %-26s %5d %6d %7s %8s %10s\n", parts[1], parts[2], parts[3], r, p, rate, avgd, toks
    if (r >= 5 && (p * 100.0 / r) < 60.0) {
      adv[k] = sprintf("ADVISORY: %s on %s/%s has %.0f%% pass rate over %d runs — consider promoting tier.", parts[1], parts[2], parts[3], (p * 100.0) / r, r)
    }
  }
  if (escalations > 0) {
    printf "\nEscalations recorded: %d (out of %d runs)\n", escalations, total_runs
  }
  for (k in adv) {
    print adv[k]
  }
}
' "$METRICS_FILE"
