#!/bin/bash
# Rebuild the Apollo audio graph when the unit is powered on.
#
# Why this exists
# ---------------
# configs/autostart/apollo-setup-io.service runs setup-apollo-io.sh once, at
# login. Powering the Apollo on later did nothing: no virtual sinks, no
# bridges, and a mixer daemon still talking to a device node that had gone.
#
# It is not only a missing-convenience problem. When the unit disappears its
# ALSA node goes with it, and WirePlumber relinks every loopback that pointed
# at it to the *default* node. Measured with the unit powered off: apollo_monitor
# and all four VIRTUAL sinks had silently re-attached to the HDMI output, and
# the daemon's output meter was reading hdmi-stereo:monitor -- so the console
# showed live meters for audio that never touched the Apollo, and anything sent
# to an "Apollo" sink played out the HDMI speakers with no monitor attenuation.
#
# node.dont-fallback / node.dont-reconnect in the generated config stop the
# mis-linking. This script handles the other half: putting the graph back.
#
# Deliberately user-scope and poll-based rather than a udev rule:
#   - the work (PipeWire graph, mixer daemon) all lives in the user session,
#     and driving that from a root udev RUN+= is awkward and version-dependent
#   - a systemd .path unit with PathExists= re-triggers as soon as the oneshot
#     it started deactivates, which for a still-present device is a restart loop
#   - one glob per POLL_SEC costs nothing and is trivial to reason about
#
# Install: see configs/autostart/apollo-hotplug.service

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
SETUP_SCRIPT="$REPO_ROOT/configs/pipewire/setup-apollo-io.sh"
DAEMON_DIR="$REPO_ROOT/mixer-engine"
DAEMON_LOG="/tmp/ua-mixer-daemon.log"

# Overridable so the appear/disappear state machine can be exercised without
# power-cycling real hardware (point it at a temp path and touch/rm the file).
DEV_GLOB="${APOLLO_DEV_GLOB:-/dev/ua_apollo*}"

POLL_SEC="${APOLLO_POLL_SEC:-2}"
# The device node appears as soon as the driver binds, but the pro-audio
# profile, the 34-channel node and the DSP plugin chain all land after it.
# Going too early means setup-apollo-io.sh reads the wrong geometry.
SETTLE_SEC="${APOLLO_SETTLE_SEC:-5}"

log() { echo "[apollo-hotplug] $(date '+%H:%M:%S') $*"; }

device_present() { compgen -G "$DEV_GLOB" >/dev/null 2>&1; }

# Ports the daemon listens on: 4710 Mixer Engine, 4720 Helper, 4721 WS.
DAEMON_PORTS="4710 4720 4721"

# PIDs currently listening on the daemon's ports, via /proc socket inodes.
# ss -p and lsof both come up empty for these, because the owning process can
# be a zombie whose threads are still alive (see stop_daemon).
port_holders() {
    local pids="" inodes="" port hex inode pid
    for port in $DAEMON_PORTS; do
        hex=$(printf '%04X' "$port")
        while read -r inode; do
            [ -n "$inode" ] && inodes="$inodes $inode"
        done < <(awk -v h=":$hex" '$4=="0A" && $2 ~ h"$" {print $10}' /proc/net/tcp 2>/dev/null)
    done
    [ -z "$inodes" ] && return 0
    for pid in $(ls /proc 2>/dev/null | grep -E '^[0-9]+$'); do
        for inode in $inodes; do
            if ls -l "/proc/$pid/fd" 2>/dev/null | grep -q "socket:\[$inode\]"; then
                pids="$pids $pid"; break
            fi
        done
    done
    echo "$pids"
}

ports_free() {
    local port
    for port in $DAEMON_PORTS; do
        if ss -ltn 2>/dev/null | grep -qE ":$port\b"; then return 1; fi
    done
    return 0
}

# Does $1 currently hold an Apollo device node open?
holds_device() {
    local pid="$1" link
    for link in /proc/"$pid"/fd/*; do
        [ -e "$link" ] || continue
        case "$(readlink "$link" 2>/dev/null)" in
            /dev/ua_apollo*) return 0 ;;
        esac
    done
    return 1
}

# SIGKILL a process that holds /dev/ua_apollo* and you get no clean close: the
# kernel runs __fput -> cdev_put -> kobject_put on exit instead. If the device
# has been unplugged in the meantime, ua_apollo's cdev is already gone and that
# is a use-after-free -- refcount underflow, list corruption, Oops, then every
# chrdev_open in the system spinning on cdev_lock. That killed this machine on
# 2026-08-01 during a power cycle. Always give an fd-holder SIGTERM and time to
# close, and never escalate to SIGKILL while it still has the device open.
terminate_pid() {
    local pid="$1" waited=0 grace="${2:-10}"
    kill -TERM "$pid" >/dev/null 2>&1 || return 0
    while kill -0 "$pid" 2>/dev/null; do
        sleep 1
        waited=$((waited + 1))
        [ "$waited" -ge "$grace" ] && break
    done
    if kill -0 "$pid" 2>/dev/null; then
        if holds_device "$pid"; then
            log "WARNING: pid $pid ignored SIGTERM after ${waited}s and still "
            log "         holds an Apollo device node — NOT sending SIGKILL "
            log "         (that path can take the kernel down); leaving it alone"
            return 1
        fi
        log "pid $pid ignored SIGTERM after ${waited}s, no device fd — SIGKILL"
        kill -9 "$pid" >/dev/null 2>&1
    fi
    return 0
}

stop_daemon() {
    # pkill -f alone is not enough. A crashed daemon can sit as a zombie
    # thread-group leader with its worker threads still alive and still holding
    # the listening sockets -- observed after an 8h ENODEV run: State: Z with
    # 20 live threads and 4710/4720/4721 held. A zombie has an empty
    # /proc/PID/cmdline, so the -f pattern never matches it and a new daemon
    # dies on EADDRINUSE. So: terminate politely by name, then deal with
    # whatever still owns the ports.
    local pid holders waited rc=0

    for pid in $(pgrep -f ua_mixer_daemon 2>/dev/null); do
        terminate_pid "$pid" 10 || rc=1
    done

    holders=$(port_holders)
    for pid in $holders; do
        kill -0 "$pid" 2>/dev/null || continue
        if holds_device "$pid"; then
            log "port holder $pid also holds an Apollo device node — SIGTERM only"
            terminate_pid "$pid" 10 || rc=1
        else
            # Safe to be blunt: no device fd, so no cdev_put on a freed kobject.
            log "killing port holder $pid (no device fd)"
            kill -9 "$pid" >/dev/null 2>&1
        fi
    done

    waited=0
    while ! ports_free; do
        sleep 1
        waited=$((waited + 1))
        if [ "$waited" -ge 10 ]; then
            log "WARNING: ports still busy after ${waited}s — not starting a second daemon"
            return 1
        fi
    done
    [ "$waited" -gt 0 ] && log "ports released after ${waited}s"
    return "$rc"
}

restart_daemon() {
    if ! stop_daemon; then
        log "ERROR: could not stop the old daemon cleanly — refusing to start "
        log "       another one. Fix it by hand rather than risking two daemons "
        log "       or a SIGKILL against a live device fd."
        return 1
    fi
    # setsid so the daemon outlives this watcher if the watcher is restarted.
    ( cd "$DAEMON_DIR" && setsid nohup python3 ua_mixer_daemon.py \
        >"$DAEMON_LOG" 2>&1 & )
    sleep 3
    if pgrep -f ua_mixer_daemon >/dev/null 2>&1; then
        log "mixer daemon restarted (log: $DAEMON_LOG)"
    else
        log "ERROR: mixer daemon failed to start — see $DAEMON_LOG"
        tail -5 "$DAEMON_LOG" 2>/dev/null | while read -r l; do log "  | $l"; done
    fi
}

# When the Apollo disappears WirePlumber moves the default sink elsewhere
# (HDMI here) and does not move it back, so audio silently keeps playing out
# the wrong device after the unit returns. Set APOLLO_RESTORE_DEFAULT_SINK=0
# to leave the default sink alone if you actually want it on HDMI.
restore_default_sink() {
    [ "${APOLLO_RESTORE_DEFAULT_SINK:-1}" = "1" ] || return 0
    local cur
    cur=$(pactl get-default-sink 2>/dev/null)
    [ "$cur" = "apollo_monitor" ] && return 0
    if pactl list short sinks 2>/dev/null | grep -q '\bapollo_monitor\b'; then
        if pactl set-default-sink apollo_monitor >/dev/null 2>&1; then
            log "default sink restored: $cur -> apollo_monitor"
            # Deliberately NOT touching the monitor level. The daemon parks it
            # at -96 dB on init for speaker safety; raising it belongs to the
            # person in the room, not to a hotplug script.
        else
            log "WARNING: could not set default sink to apollo_monitor"
        fi
    fi
}

on_appear() {
    log "Apollo appeared — settling ${SETTLE_SEC}s before rebuilding the graph"
    sleep "$SETTLE_SEC"
    if ! device_present; then
        log "device vanished again during settle; ignoring"
        return
    fi
    if [ -x "$SETUP_SCRIPT" ] || [ -f "$SETUP_SCRIPT" ]; then
        log "running setup-apollo-io.sh"
        if bash "$SETUP_SCRIPT"; then
            log "PipeWire graph rebuilt"
        else
            log "WARNING: setup-apollo-io.sh failed (exit $?) — graph may be incomplete"
        fi
    else
        log "WARNING: $SETUP_SCRIPT not found; skipping graph rebuild"
    fi
    restore_default_sink
    restart_daemon
}

on_disappear() {
    # The daemon is intentionally left running: it now reports DeviceOnline=false
    # so the console can show "powered off" instead of a live-looking console.
    log "Apollo disappeared — leaving the daemon up to report the device offline"
}

log "watching $DEV_GLOB (poll ${POLL_SEC}s, settle ${SETTLE_SEC}s)"
if device_present; then last=present; else last=absent; fi
log "initial state: $last"

# Edge-triggered alone is not enough. If the daemon dies while the device stays
# put -- a crash, or a zombie holding the ports -- there is no transition to
# react to and the console stays dark until someone notices. Recover on start,
# and keep checking while the device is present.
daemon_running() { pgrep -f ua_mixer_daemon >/dev/null 2>&1; }

if [ "$last" = present ] && ! daemon_running; then
    log "device present but no mixer daemon — starting it"
    restart_daemon
fi

health_tick=0
while true; do
    if device_present; then cur=present; else cur=absent; fi
    if [ "$cur" != "$last" ]; then
        if [ "$cur" = present ]; then on_appear; else on_disappear; fi
        last=$cur
    elif [ "$cur" = present ]; then
        # ~30s health check, cheap: one pgrep.
        health_tick=$((health_tick + POLL_SEC))
        if [ "$health_tick" -ge 30 ]; then
            health_tick=0
            if ! daemon_running; then
                log "mixer daemon is gone while the device is present — restarting"
                restart_daemon
            fi
        fi
    fi
    sleep "$POLL_SEC"
done
