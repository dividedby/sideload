#!/usr/bin/env bash
# Builds sideload from this checkout and installs it for the owner (README "Updating the installed build"): the CLI at
# ~/.local/bin/sideload, which the launchd agents run, and the menu bar app at ~/Applications/SideloadMenu.app.
#
# Owner-run: agents never run it (it replaces the installed build and restarts the menu bar app). After the replace it
# starts one run of each loaded launchd agent (refresh, then status) so the new binary is proven to spawn: the refresh run
# is a normal `refresh --auto` that renews whatever is due, the status run a normal `status --notify --check-updates` that
# posts only what newly crossed a threshold. If launchd cannot spawn the new binary (OS_REASON_CODESIGNING, seen after a
# replaced CLI) it kickstarts once more, then boots the agent out and in once from the plist it reports (never a job that is
# running: a run in progress is waited for). It never writes or changes a plist and never loads an agent that was not
# loaded; if a reload leaves the agent unloaded it says so and prints the commands that load it. --no-kick skips all of
# that. --check installs nothing and only reads the agents' state and the last refresh run.

usage() {
  cat <<'EOF'
Usage: scripts/install-local.sh [--no-kick] [--allow-dirty]
       scripts/install-local.sh --check

  (no flags)     build from a clean main, install the CLI and the menu bar app, start one run of each loaded
                 agent (refresh renews whatever is due; status posts only what is newly due), restarting an
                 agent launchd cannot spawn, and show the agents' state
  --no-kick      do not start the agents; their next timed runs are the first on the new binary
  --kick         the default, accepted as before
  --allow-dirty  install from another branch or uncommitted changes
  --check        install nothing: show the agents' state and the last refresh run
EOF
}

# The agents and the app use the default home, whatever this shell's SIDELOAD_HOME says.
home="$HOME/.sideload"
cli="$HOME/.local/bin/sideload"
app_dest="$HOME/Applications/SideloadMenu.app"
domain="gui/$(id -u)"
refresh_label="io.github.dividedby.sideload.refresh"
status_label="io.github.dividedby.sideload.status"
refresh_log="$home/logs/refresh.jsonl"
# The refresh agent's StartInterval (RefreshAgent.swift).
refresh_interval=1800
kick_timeout=900
# How long a kicked job may stay neither running nor finished before it counts as not started, and how long a bootout
# may take before the bootstrap.
kick_start_grace=30
bootout_timeout=10

log() { echo "install-local.sh: $*" >&2; }
die() {
  log "$*"
  exit 1
}

agent_loaded() { launchctl print "$domain/$1" >/dev/null 2>&1; }

# One top-level field of `launchctl print` (one tab deep: "runs", "job state", ...); empty when absent. awk reads all
# of its input, so launchctl never gets SIGPIPE under pipefail.
agent_field() {
  launchctl print "$domain/$1" 2>/dev/null |
    awk -F' = ' -v f="$2" '!found && $1 == "\t" f { print $2; found = 1 }' || true
}

last_run_line() {
  [[ -f "$refresh_log" ]] || return 0
  tail -n 400 "$refresh_log" | grep '"event":"run"' | tail -n 1 || true
}

# The first occurrence of one scalar field of a log line ("ok", "renewed", ...), unquoted; empty when absent.
line_field() {
  grep -o "\"$2\":[^,}]*" <<<"$1" | head -n 1 | sed 's/^[^:]*://; s/"//g' || true
}

# Epoch seconds of a log line's "ts" (UTC, ISO 8601); empty when the line has none.
line_epoch() {
  local ts
  ts="$(line_field "$1" ts)"
  [[ -n "$ts" ]] || return 0
  ts="${ts%Z}"
  date -j -u -f '%Y-%m-%dT%H:%M:%S' "${ts%%.*}" +%s 2>/dev/null || true
}

local_time() { date -r "$1" '+%-I:%M %p %Z'; }

# "at 7:57 PM CST: ok true, renewed 0, failed 0" for a run line: counts only, as the log keeps them.
run_summary() {
  local epoch
  epoch="$(line_epoch "$1")"
  echo "${epoch:+at $(local_time "$epoch"): }ok $(line_field "$1" ok), renewed $(line_field "$1" renewed), failed $(line_field "$1" failed)"
}

# The plist launchd reports for agent $1, else the standard path. Only read, never written.
agent_plist() {
  local plist
  plist="$(agent_field "$1" path)"
  [[ -f "$plist" ]] || plist="$HOME/Library/LaunchAgents/$1.plist"
  echo "$plist"
}

# Prints both agents' state and the last refresh run; returns 1 when launchd could not start an agent.
report_agents() {
  local label name runs state code reason program line agents_ok=true
  for label in "$refresh_label" "$status_label"; do
    name="${label##*.}"
    if ! agent_loaded "$label"; then
      if [[ -f "$HOME/Library/LaunchAgents/$label.plist" ]]; then
        # The stop commands of --print-agent unload the agent and keep its plist, so this alone is not a failure.
        log "$name agent: not loaded, but its plist is there. Unless you stopped it on purpose, run: launchctl bootstrap $domain $HOME/Library/LaunchAgents/$label.plist, then launchctl kickstart $domain/$label"
      elif [[ "$label" == "$refresh_label" ]]; then
        log "$name agent: not loaded (README \"Turning on auto-refresh\")"
      else
        log "$name agent: not loaded (README \"Turning on expiry notifications\")"
      fi
      continue
    fi
    runs="$(agent_field "$label" runs)"
    state="$(agent_field "$label" "job state")"
    code="$(agent_field "$label" "last exit code")"
    reason="$(agent_field "$label" "last exit reason")"
    log "$name agent: runs ${runs:-?}, job state ${state:-?}, last exit code ${code:-?}${reason:+, last exit reason $reason}"
    if [[ "$state" == "spawn failed" || "$reason" == *CODESIGNING* ]]; then
      agents_ok=false
      log "  launchd could not start the new binary. Run: launchctl kickstart $domain/$label"
      log "  If that fails too: launchctl bootout $domain/$label, then launchctl bootstrap $domain $(agent_plist "$label"), then launchctl kickstart $domain/$label"
    fi
    program="$(agent_field "$label" program)"
    if [[ -n "$program" && "$program" != "$cli" ]]; then
      log "  note: this agent runs $program, not $cli"
    fi
  done
  line="$(last_run_line)"
  [[ -z "$line" ]] || log "last refresh run $(run_summary "$line")"
  $agents_ok
}

# A busy operation lock or a running refresh agent stops here, so a Renew, Add app or renewal is never cut off. The
# probe holds the lock for an instant only. Called before the build and again before each replace; $1 says what is
# already installed by then.
ensure_idle() {
  local done_note="${1:-nothing has been installed}" probe=0
  if [[ -e "$home/.op.lock" ]]; then
    perl -MFcntl=:flock -e 'open(my $l, ">>", $ARGV[0]) or exit 2; flock($l, LOCK_EX | LOCK_NB) or exit 1; exit 0' \
      "$home/.op.lock" || probe=$?
    case "$probe" in
    0) ;;
    1) die "a sideload operation holds ~/.sideload/.op.lock (the menu bar app, the refresh agent or the lab); $done_note; re-run when it finishes" ;;
    *) die "could not open ~/.sideload/.op.lock to check it; $done_note" ;;
    esac
  fi
  if agent_loaded "$refresh_label" && [[ "$(agent_field "$refresh_label" state)" == "running" ]]; then
    die "the refresh agent is running; $done_note; re-run when it finishes"
  fi
}

# True when launchd could not start the agent's binary: job state "spawn failed" or a code-signing exit reason.
agent_spawn_failed() {
  local state reason
  state="$(agent_field "$1" "job state")"
  reason="$(agent_field "$1" "last exit reason")"
  [[ "$state" == "spawn failed" || "$reason" == *CODESIGNING* ]]
}

# Starts one run of agent $1 and waits for it to end. `kickstart` without -k, so a running one is never killed: a job that
# is already running (a timed run, or the run at load after a reload) is the run to wait for, and no second one is started.
# Sets kicked_at, waited_for_run (it waited for a run already in progress) and kick_result: finished, timeout (still running
# after kick_timeout), or no_start (kickstart refused, or launchd did not start the binary: a spawn failure shows within
# seconds, so it never waits out kick_timeout). The spawn check runs only while the job is not running, so a stale exit
# reason never reads as a failure of a run in progress.
kick_once() {
  local label="$1" name="${1##*.}" before waited=0 inflight=false seen_running=false
  waited_for_run=false
  before="$(agent_field "$label" runs)"
  kick_result="timeout"
  kicked_at="$(date +%s)"
  if [[ "$(agent_field "$label" state)" == "running" ]]; then
    inflight=true
    waited_for_run=true
    log "$name agent: a run is already in progress; waiting for it instead of starting another"
  elif ! launchctl kickstart "$domain/$label"; then
    if [[ "$(agent_field "$label" state)" == "running" ]]; then
      inflight=true
      waited_for_run=true
      log "$name agent: a run started on its own; waiting for it"
    else
      kick_result="no_start"
      return 0
    fi
  fi
  while ((waited < kick_timeout)); do
    sleep 2
    waited=$((waited + 2))
    if [[ "$(agent_field "$label" state)" == "running" ]]; then
      seen_running=true
    else
      if agent_spawn_failed "$label"; then
        kick_result="no_start"
        return 0
      fi
      if $inflight || $seen_running || [[ "$(agent_field "$label" runs)" != "$before" ]]; then
        kick_result="finished"
        return 0
      fi
      if ((waited >= kick_start_grace)); then
        kick_result="no_start"
        return 0
      fi
    fi
    if ((waited % 60 == 0)); then log "still running ($((waited / 60)) min)"; fi
  done
}

# Boots agent $1 out and in once, from the plist launchd reports for it (else the standard path); the plist is never
# written or changed. Only called for a job that is not running. Waits (bounded) for the bootout to finish before the
# bootstrap, since launchd can still be tearing the job down. Returns 1 when the reload failed; if the agent is then
# unloaded it says so loudly, with the exact commands that load and start it from the unchanged plist. Returns 2, having
# changed nothing, when the job is running after all (a timed run began): the caller waits for that run instead.
reload_agent() {
  local label="$1" name="${1##*.}" plist waited=0 tries label_note=""
  [[ "$label" != "$refresh_label" ]] || label_note="auto-renew has stopped"
  plist="$(agent_plist "$label")"
  if [[ ! -f "$plist" ]]; then
    log "$name agent: $plist not found, so it was not reloaded; re-create it with the install lines of: $cli $name --print-agent"
    return 1
  fi
  [[ "$(agent_field "$label" state)" != "running" ]] || return 2
  log "$name agent: still not starting; reloading it once from $plist"
  launchctl bootout "$domain/$label" || log "$name agent: bootout failed; trying bootstrap anyway"
  while agent_loaded "$label" && ((waited < bootout_timeout)); do
    sleep 1
    waited=$((waited + 1))
  done
  for tries in 1 2 3; do
    if launchctl bootstrap "$domain" "$plist"; then return 0; fi
    ((tries == 3)) || sleep 2
  done
  if agent_loaded "$label"; then
    log "$name agent: bootstrap failed; after waiting up to $bootout_timeout s for the bootout the agent is still loaded, and it did not start"
  else
    log "$name agent: bootstrap failed and the agent is now UNLOADED: it will not run again until it is loaded${label_note:+ ($label_note)}"
  fi
  log "  Load and start it now: launchctl bootstrap $domain $plist"
  log "                         launchctl kickstart $domain/$label"
  return 1
}

# Starts one run of agent $1 and proves launchd can spawn the new binary. If it cannot (README "Updating the installed
# build"), kickstarts once more, then reloads the agent once (reload_agent) and kickstarts again. A running job is never
# kicked again or booted out: it is the run to wait for. Returns 1 when the agent never started; otherwise kick_result is
# finished or timeout.
restart_agent() {
  local label="$1" name="${1##*.}" how="on the first kickstart" reloaded=false rc=0
  log "starting one $name agent run"
  kick_once "$label"
  if [[ "$kick_result" == "no_start" ]]; then
    log "$name agent: launchd could not start the new binary; kickstarting once more"
    how="on the second kickstart"
    kick_once "$label"
  fi
  if [[ "$kick_result" == "no_start" ]]; then
    reload_agent "$label" || rc=$?
    case "$rc" in
    0)
      reloaded=true
      how="after reloading the agent"
      ;;
    2) log "$name agent: a run is in progress; waiting for it instead of reloading" ;;
    *) return 1 ;;
    esac
    kick_once "$label"
  fi
  if [[ "$kick_result" == "no_start" ]]; then
    if $reloaded; then
      log "$name agent: did not start, even after a reload; see launchd-$name.err and launchctl print $domain/$label"
    else
      log "$name agent: the run in progress did not start cleanly and the agent was not reloaded; see launchd-$name.err and launchctl print $domain/$label"
    fi
    return 1
  fi
  ! $waited_for_run || how="as a run that was already in progress"
  log "$name agent: started $how"
}

# The first timed run of each loaded agent is the first on the new binary (--no-kick). Sets next_note.
note_next_runs() {
  local epoch next now notes=()
  if agent_loaded "$refresh_label"; then
    epoch="$(line_epoch "$(last_run_line)")"
    if [[ -n "$epoch" ]]; then
      next=$((epoch + refresh_interval))
      now="$(date +%s)"
      while ((next < now)); do next=$((next + refresh_interval)); done
      notes+=("the next timed refresh run, about $(local_time "$next"), is the first on the new binary")
    else
      notes+=("the next timed refresh run (every $((refresh_interval / 60)) min) is the first on the new binary")
    fi
  fi
  if agent_loaded "$status_label"; then
    notes+=("the status agent's next run (daily at 9:00 AM) is the first on the new binary")
  fi
  next_note=""
  if ((${#notes[@]})); then
    next_note="${notes[0]}"
    [[ -z "${notes[1]:-}" ]] || next_note+="; ${notes[1]}"
  fi
}

# After the CLI and app are in place: one run of each loaded agent, or (--no-kick) a note on when the first timed runs are.
# Both agents run `--auto`/`--notify` as their timers would, so nothing happens that the next timer would not do within
# 30 min (refresh) or a day (status; it posts only what newly crossed a threshold, and its update check keeps its 6 hour
# cadence). An agent that is not loaded is left alone; report_agents says so. Sets next_note and kick_ok.
restart_agents() {
  local line epoch code
  next_note=""
  kick_ok=true
  if ! $kick; then
    note_next_runs
    return 0
  fi
  if agent_loaded "$refresh_label"; then
    log "the refresh run renews whatever is due"
    if ! restart_agent "$refresh_label"; then
      kick_ok=false
    elif [[ "$kick_result" == "timeout" ]]; then
      log "the run has not finished after $((kick_timeout / 60)) min; check later with scripts/install-local.sh --check"
    else
      line="$(last_run_line)"
      epoch="$(line_epoch "$line")"
      if [[ -z "$epoch" ]] || ((epoch < kicked_at - 5)); then
        kick_ok=false
        log "the kicked run logged no run line (the newest is older); see ~/.sideload/logs/refresh.jsonl and launchd-refresh.err"
      elif [[ "$(line_field "$line" ok)" == "true" ]]; then
        log "kicked run finished: $(run_summary "$line")"
      else
        kick_ok=false
        log "kicked run did not log ok: ${line:+$(run_summary "$line")}; see ~/.sideload/logs/refresh.jsonl and launchd-refresh.err"
      fi
    fi
  fi
  if agent_loaded "$status_label"; then
    log "the status run posts a notification only for what newly crossed a threshold or a new upstream version"
    if ! restart_agent "$status_label"; then
      kick_ok=false
    elif [[ "$kick_result" == "timeout" ]]; then
      log "the run has not finished after $((kick_timeout / 60)) min; check later with scripts/install-local.sh --check"
    else
      code="$(agent_field "$status_label" "last exit code")"
      if [[ "$code" == "0" ]]; then
        log "kicked status run finished: exit code 0"
      else
        kick_ok=false
        log "kicked status run exited ${code:-?}; see ~/.sideload/logs/launchd-status.err"
      fi
    fi
  fi
}

# Sourced (to exercise the functions above), not run: everything above is definitions only, nothing runs or exits.
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

set -euo pipefail

kick=true
kick_given=false
allow_dirty=false
check_only=false
while (($#)); do
  case "$1" in
  --kick)
    kick=true
    kick_given=true
    ;;
  --no-kick)
    kick=false
    kick_given=true
    ;;
  --allow-dirty) allow_dirty=true ;;
  --check) check_only=true ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    echo "install-local.sh: unknown option $1" >&2
    usage >&2
    exit 2
    ;;
  esac
  shift
done
if $check_only && { $kick_given || $allow_dirty; }; then
  echo "install-local.sh: --check takes no other flag" >&2
  exit 2
fi

if [[ "$(uname -m)" != "arm64" ]]; then
  echo "install-local.sh: Apple Silicon (arm64) only; got $(uname -m)" >&2
  exit 1
fi

cd "$(dirname "$0")/.."

if $check_only; then
  report_agents
  exit $?
fi

# Preflight.
branch="$(git symbolic-ref --quiet --short HEAD || echo "(detached)")"
tree_changes="$(git status --porcelain)"
if ! $allow_dirty; then
  [[ "$branch" == "main" ]] || die "on $branch, not main; switch to main or pass --allow-dirty"
  [[ -z "$tree_changes" ]] || die "the working tree has uncommitted changes; commit or stash them, or pass --allow-dirty"
fi
commit="$(git rev-parse --short HEAD)"
dirty=""
[[ -z "$tree_changes" ]] || dirty=" (with uncommitted changes)"
ensure_idle

log "building $commit on $branch$dirty (release, arm64)"
swift build -c release --arch arm64 >&2
bin="$(swift build -c release --arch arm64 --show-bin-path)"
[[ -x "$bin/sideload" ]] || die "$bin/sideload was not built"
log "building SideloadMenu.app"
scripts/make-app.sh >/dev/null

# The CLI goes in as a new file (copy beside it, then rename over it): copying over a signed binary in place can get it
# killed by macOS (README "Turning on auto-refresh"), and the rename leaves no moment without a binary.
ensure_idle
log "installing $cli"
mkdir -p "$(dirname "$cli")"
staged="$cli.new.$$"
trap 'rm -rf "$staged"' EXIT
cp "$bin/sideload" "$staged"
mv -f "$staged" "$cli"
cmp -s "$bin/sideload" "$cli" || die "$cli does not match the build"
env -u SIDELOAD_HOME "$cli" status >/dev/null 2>&1 ||
  die "$cli status did not answer ok; run it to see the errors"

ensure_idle "the new CLI is installed, the app is not"
staged="$app_dest.new.$$"
mkdir -p "$(dirname "$app_dest")"
ditto .build/app/SideloadMenu.app "$staged"
if pkill -x SideloadMenu; then
  log "quitting the running SideloadMenu"
  for _ in {1..20}; do
    pgrep -x SideloadMenu >/dev/null || break
    sleep 0.5
  done
  ! pgrep -x SideloadMenu >/dev/null || die "SideloadMenu did not quit within 10 s; quit it from its panel and re-run"
fi
log "installing $app_dest"
rm -rf "$app_dest"
mv "$staged" "$app_dest"
trap - EXIT
open "$app_dest"

restart_agents

log "installed $commit$dirty: $cli and $app_dest"
agents_ok=true
report_agents || agents_ok=false
[[ -z "$next_note" ]] || log "$next_note; then run scripts/install-local.sh --check"
$agents_ok && $kick_ok
