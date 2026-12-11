# Simulator helpers for CI's UI test jobs. Source it from a bash step:
#   source ../../scripts/ci-simulator.sh
#   sim_ensure_booted "$udid"
#   sim_retry "$udid" xcrun simctl install "$udid" path/to/App.app
#
# On the hosted xcode-27 runner, `simctl bootstatus -b` has reported a boot as
# finished (Status=4294967295 after 0 s) when the device never got there, and still
# exited 0. The companion iPhone of the watch suite was then Shutdown when
# `simctl install` ran, which failed with SimError 405 ("Unable to lookup in current
# state: Shutdown"). So never trust bootstatus alone: read the device's state back,
# and boot again if it isn't Booted.

SIM_BOOT_ATTEMPTS=${SIM_BOOT_ATTEMPTS:-4}
SIM_BOOT_TIMEOUT=${SIM_BOOT_TIMEOUT:-300}
SIM_RETRY_ATTEMPTS=${SIM_RETRY_ATTEMPTS:-4}

# The device's state (Booted, Shutdown, Booting, Shutting Down), or Unknown.
sim_state() {
  xcrun simctl list devices --json 2>/dev/null \
    | jq -r --arg udid "$1" 'first(.devices[][] | select(.udid == $udid) | .state) // "Unknown"'
}

sim_name() {
  xcrun simctl list devices --json 2>/dev/null \
    | jq -r --arg udid "$1" 'first(.devices[][] | select(.udid == $udid) | .name) // "unknown device"'
}

# Run a command, ending it with SIGALRM (exit 142) after $1 seconds. Perl's alarm
# survives exec, so no watchdog process is left behind.
sim_with_timeout() {
  local seconds=$1
  shift
  perl -e 'alarm shift; exec @ARGV or die "exec $ARGV[0]: $!"' "$seconds" "$@"
}

# Boot a simulator if needed and wait until it is Booted and stays Booted. Retries
# with a shutdown and a growing pause; fails with an ::error:: if it never settles.
sim_ensure_booted() {
  local udid=$1 name state attempt
  name=$(sim_name "$udid")
  for ((attempt = 1; attempt <= SIM_BOOT_ATTEMPTS; attempt++)); do
    state=$(sim_state "$udid")
    echo "Simulator $name ($udid) is $state (boot attempt $attempt of $SIM_BOOT_ATTEMPTS)"
    case "$state" in
      "Shutting Down") sleep 10 ;;
      Shutdown) xcrun simctl boot "$udid" || true ;;
    esac
    # -b boots it if it is still shut down; bootstatus then waits for the boot to finish.
    sim_with_timeout "$SIM_BOOT_TIMEOUT" xcrun simctl bootstatus "$udid" -b || true
    # A boot can abort right after bootstatus reports it finished. Check it holds.
    sleep 5
    state=$(sim_state "$udid")
    if [[ "$state" == Booted ]]; then
      echo "Simulator $name ($udid) is Booted"
      return 0
    fi
    echo "::warning::Simulator $name ($udid) is $state after boot attempt $attempt; retrying"
    xcrun simctl shutdown "$udid" 2>/dev/null || true
    sleep $((10 * attempt))
  done
  echo "::error::Simulator $name ($udid) did not stay booted after $SIM_BOOT_ATTEMPTS attempts; it is $(sim_state "$udid")"
  xcrun simctl list devices booted || true
  return 1
}

# Run a simctl command that needs the device booted (install, get_app_container),
# retrying with a growing pause and re-booting the device between attempts.
sim_retry() {
  local udid=$1 attempt status
  shift
  for ((attempt = 1; attempt <= SIM_RETRY_ATTEMPTS; attempt++)); do
    status=0
    "$@" && return 0 || status=$?
    if ((attempt == SIM_RETRY_ATTEMPTS)); then
      break
    fi
    echo "::warning::'$*' failed with exit code $status (attempt $attempt of $SIM_RETRY_ATTEMPTS); retrying"
    sim_ensure_booted "$udid" || return 1
    sleep $((5 * attempt))
  done
  echo "::error::'$*' failed $SIM_RETRY_ATTEMPTS times on $(sim_name "$udid") ($udid), which is $(sim_state "$udid"); last exit code $status"
  return "$status"
}
