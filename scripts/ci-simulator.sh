# Simulator helpers for CI's UI test jobs. Source it from a bash step:
#   source ../../scripts/ci-simulator.sh
#   sim_ensure_booted "$udid"
#   sim_retry "$udid" xcrun simctl install "$udid" path/to/App.app
# scripts/test-ci-simulator checks them against a fake simctl.
#
# On the hosted xcode-27 runner, `simctl bootstatus -b` has reported a boot as
# finished (Status=4294967295 after 0 s) when the device never got there, and still
# exited 0. The companion iPhone of the watch suite was then Shutdown when
# `simctl install` ran, which failed with SimError 405 ("Unable to lookup in current
# state: Shutdown"). So never trust bootstatus alone: read the device's state back,
# and boot again if it isn't Booted.
#
# Every simctl call has a deadline, so a hung call can't use up the job's time, and
# a failed state query reads as Unknown instead of ending a `set -e` step.

SIM_BOOT_ATTEMPTS=${SIM_BOOT_ATTEMPTS:-4}
# Seconds for one `bootstatus -b`; a cold boot on the runner has taken up to ~4 min.
SIM_BOOT_TIMEOUT=${SIM_BOOT_TIMEOUT:-300}
SIM_RETRY_ATTEMPTS=${SIM_RETRY_ATTEMPTS:-4}
# Seconds for any other simctl call (list, boot, shutdown, install, lookups).
SIM_COMMAND_TIMEOUT=${SIM_COMMAND_TIMEOUT:-180}
# Seconds for one poll of sim_wait_for_app, and the pause between polls.
SIM_POLL_TIMEOUT=${SIM_POLL_TIMEOUT:-20}
SIM_POLL_INTERVAL=${SIM_POLL_INTERVAL:-1}
# Seconds to wait before re-reading the state after a boot, and the step of the
# growing pause between attempts. Tests set them to 0.
SIM_SETTLE_SECONDS=${SIM_SETTLE_SECONDS:-5}
SIM_BACKOFF_SECONDS=${SIM_BACKOFF_SECONDS:-5}

# Run a command, and after $1 seconds stop it and everything it started (its own
# process group: TERM, then KILL), returning 124 like GNU timeout. Killing only the
# command can leave a child holding the step's output open. macOS has no `timeout`.
sim_with_timeout() {
  local seconds=$1
  shift
  perl -e '
    my $seconds = shift;
    my $pid = fork() // die "fork: $!";
    if ($pid == 0) { setpgrp(0, 0); exec @ARGV or die "exec $ARGV[0]: $!"; }
    $SIG{ALRM} = sub {
      print STDERR "Timed out after ${seconds}s: @ARGV\n";
      kill "TERM", -$pid, $pid; sleep 2; kill "KILL", -$pid, $pid;
      waitpid($pid, 0); exit 124;
    };
    alarm $seconds;
    waitpid($pid, 0);
    exit(($? & 127) ? 128 + ($? & 127) : $? >> 8);
  ' "$seconds" "$@"
}

# One field (state or name) of a device, or $3 if simctl or jq fails. Never fails.
sim_field() {
  local udid=$1 field=$2 fallback=$3 listing value
  listing=$(sim_with_timeout "$SIM_COMMAND_TIMEOUT" xcrun simctl list devices --json 2>/dev/null) || listing=""
  value=$(jq -r --arg udid "$udid" --arg field "$field" \
    'first(.devices[][] | select(.udid == $udid) | .[$field]) // empty' <<<"$listing" 2>/dev/null) || value=""
  echo "${value:-$fallback}"
}

# The device's state (Booted, Shutdown, Booting, Shutting Down), or Unknown.
sim_state() { sim_field "$1" state Unknown; }
sim_name() { sim_field "$1" name "unknown device"; }

# Boot a simulator if needed and wait until it is Booted and stays Booted. Retries
# with a shutdown and a growing pause; fails with an ::error:: if it never settles.
sim_ensure_booted() {
  local udid=$1 name state attempt
  name=$(sim_name "$udid")
  for ((attempt = 1; attempt <= SIM_BOOT_ATTEMPTS; attempt++)); do
    state=$(sim_state "$udid")
    echo "Simulator $name ($udid) is $state (boot attempt $attempt of $SIM_BOOT_ATTEMPTS)"
    case "$state" in
      "Shutting Down") sleep "$((2 * SIM_BACKOFF_SECONDS))" ;;
      Shutdown) sim_with_timeout "$SIM_COMMAND_TIMEOUT" xcrun simctl boot "$udid" || true ;;
    esac
    # -b boots it if it is still shut down; bootstatus then waits for the boot to finish.
    sim_with_timeout "$SIM_BOOT_TIMEOUT" xcrun simctl bootstatus "$udid" -b || true
    # A boot can abort right after bootstatus reports it finished. Check it holds.
    sleep "$SIM_SETTLE_SECONDS"
    state=$(sim_state "$udid")
    if [[ "$state" == Booted ]]; then
      echo "Simulator $name ($udid) is Booted"
      return 0
    fi
    echo "::warning::Simulator $name ($udid) is $state after boot attempt $attempt; retrying"
    sim_with_timeout "$SIM_COMMAND_TIMEOUT" xcrun simctl shutdown "$udid" 2>/dev/null || true
    sleep "$((2 * SIM_BACKOFF_SECONDS * attempt))"
  done
  echo "::error::Simulator $name ($udid) did not stay booted after $SIM_BOOT_ATTEMPTS attempts; it is $(sim_state "$udid")"
  sim_with_timeout "$SIM_COMMAND_TIMEOUT" xcrun simctl list devices booted || true
  return 1
}

# Run a simctl command that needs the device booted (install, get_app_container),
# each attempt under SIM_COMMAND_TIMEOUT, retrying with a growing pause and
# re-booting the device between attempts.
sim_retry() {
  local udid=$1 attempt status
  shift
  for ((attempt = 1; attempt <= SIM_RETRY_ATTEMPTS; attempt++)); do
    status=0
    sim_with_timeout "$SIM_COMMAND_TIMEOUT" "$@" && return 0 || status=$?
    if ((attempt == SIM_RETRY_ATTEMPTS)); then
      break
    fi
    echo "::warning::'$*' failed with exit code $status (attempt $attempt of $SIM_RETRY_ATTEMPTS); retrying"
    sim_ensure_booted "$udid" || return 1
    sleep "$((SIM_BACKOFF_SECONDS * attempt))"
  done
  echo "::error::'$*' failed $SIM_RETRY_ATTEMPTS times on $(sim_name "$udid") ($udid), which is $(sim_state "$udid"); last exit code $status"
  return "$status"
}

# The iPhone in an active pair with watch $1, or nothing if it has none. "No
# companion" is decided only from a listing that is one whole, valid JSON document
# whose .pairs object is complete for this watch: every record names its watch, and
# each record for this watch has a known state, (active|inactive, connected|
# disconnected) or (unavailable). Then nothing is printed only when no record for the
# watch is active. Anything else is an incomplete listing, retried with fresh output
# each attempt, and an ::error:: once retries run out: simctl failing or hanging,
# printing nothing, printing JSON with anything after it, a record without a watch
# UDID, a record for this watch whose state is missing, null or unknown, more than one
# active iPhone for the watch, or a malformed iPhone UDID.
sim_companion() {
  local watch=$1 attempt listing phone
  for ((attempt = 1; attempt <= SIM_RETRY_ATTEMPTS; attempt++)); do
    listing=""
    phone=""
    if listing=$(sim_with_timeout "$SIM_COMMAND_TIMEOUT" xcrun simctl list pairs --json) \
      && [[ -n "${listing//[[:space:]]/}" ]] \
      && phone=$(jq -r -s --arg watch "$watch" '
        def known_state:
          type == "string" and test("^[(](active|inactive), (connected|disconnected)[)]$|^[(]unavailable[)]$");
        if length == 1 and (.[0] | type) == "object" and (.[0].pairs | type) == "object" then
          [.[0].pairs[]
            | if type == "object" and (.watch | type) == "object" and (.watch.udid | type) == "string" then .
              else error("a pair record without a watch UDID") end
            | select(.watch.udid == $watch)
            | if .state | known_state then . else error("a pair record for the watch without a known state") end]
          | [.[] | select(.state | startswith("(active,")) | .phone.udid]
          | if length > 1 then error("more than one active iPhone for the watch")
            elif all(.[]; type == "string" and test("^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$")) then .[0] // ""
            else error("a malformed iPhone UDID") end
        else error("not a simctl pair listing") end
      ' <<<"$listing"); then
      if [[ -n "$phone" ]]; then
        printf '%s\n' "$phone"
      fi
      return 0
    fi
    echo "::warning::Listing simulator pairs failed or gave an incomplete listing (attempt $attempt of $SIM_RETRY_ATTEMPTS); retrying" >&2
    sleep "$((SIM_BACKOFF_SECONDS * attempt))"
  done
  echo "::error::Could not list simulator pairs after $SIM_RETRY_ATTEMPTS attempts" >&2
  return 1
}

# Poll up to $2 times for app $3 to be installed on device $1, each poll under
# SIM_POLL_TIMEOUT, so a hung lookup is retried rather than ending the wait.
sim_wait_for_app() {
  local udid=$1 polls=$2 bundle=$3 poll
  for ((poll = 1; poll <= polls; poll++)); do
    if sim_with_timeout "$SIM_POLL_TIMEOUT" xcrun simctl get_app_container "$udid" "$bundle" app >/dev/null 2>&1; then
      return 0
    fi
    sleep "$SIM_POLL_INTERVAL"
  done
  return 1
}

# Fail if app $2 died during any test in the xcodebuild log $1. `-retry-tests-on-failure`
# reports success when a test crashes the app and then passes, which would hide a crash
# that depends on timing. XCTest names the app when it finds a crash, and reports a lost
# connection when the process is gone. Other failures that pass on retry still pass.
sim_check_no_crash() {
  local log=$1 bundle=$2 found status=0
  found=$(grep -E "error: -\[[^]]+\] : (${bundle//./\\.} crashed|.*Lost connection to the application)" "$log") || status=$?
  case "$status" in
    0)
      echo "::error::$bundle crashed during these tests, even if they passed on retry:"
      sed -E 's/.*error: -\[([^]]+)\].*/  \1/' <<<"$found" | sort -u
      return 1
      ;;
    1) return 0 ;;
    *)
      echo "::error::Could not read the test log to look for crashes"
      return 1
      ;;
  esac
}
