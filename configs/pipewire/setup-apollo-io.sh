#!/bin/bash
# Setup PipeWire virtual I/O devices for Apollo x4
# Discovers Apollo ALSA nodes dynamically, sets pro-audio profile,
# and generates loopback config with correct channel targets.
#
# Run after PipeWire/WirePlumber start:
#   bash ~/apollo-linux/configs/pipewire/setup-apollo-io.sh
#
# Can also be called from a systemd user service.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/pipewire/pipewire.conf.d"
CONF_FILE="$CONF_DIR/apollo-io-map.conf"

MAX_WAIT=10  # seconds to wait for PipeWire

# ── Helpers ──

log() { echo "[apollo-io] $*"; }
die() { log "ERROR: $*" >&2; exit 1; }

wait_for_pipewire() {
    local i=0
    while ! pw-cli info 0 &>/dev/null; do
        sleep 1
        i=$((i + 1))
        [ $i -ge $MAX_WAIT ] && die "PipeWire not responding after ${MAX_WAIT}s"
    done
}

# ── Step 1: Wait for PipeWire ──

log "Waiting for PipeWire..."
wait_for_pipewire
log "PipeWire is up"

# ── Step 2: Find Apollo ALSA device and set pro-audio profile ──

# Find the device ID by matching "Apollo" in wpctl device list.
# Not 'Apollo x4' -- that misses every other model and silently fell through
# to the pw-dump fallback below.
DEVICE_ID=$(wpctl status 2>/dev/null | grep 'Apollo' | grep '\[alsa\]' | grep -oP '[0-9]+' | head -1 || true)

# Fallback: search pw-dump for driver name
if [ -z "$DEVICE_ID" ]; then
    DEVICE_ID=$(pw-dump 2>/dev/null | python3 -c "
import json, sys
for obj in json.load(sys.stdin):
    props = obj.get('info', {}).get('props', {})
    if props.get('alsa.driver_name') == 'ua_apollo' and obj.get('type') == 'PipeWire:Interface:Device':
        print(obj['id']); break
" 2>/dev/null || true)
fi

if [ -z "$DEVICE_ID" ]; then
    die "Apollo device not found in PipeWire. Is the driver loaded?"
fi

log "Found Apollo device ID: $DEVICE_ID"

# Set pro-audio profile (index 1) — required for multi-channel access
# WirePlumber's alsa_monitor.rules doesn't auto-select pro-audio
if wpctl set-profile "$DEVICE_ID" 1 2>/dev/null; then
    log "Set pro-audio profile on device $DEVICE_ID"
else
    log "Warning: failed to set pro-audio profile (may already be set)"
fi

# Brief pause for node creation after profile change
sleep 1

# ── Step 3: Discover ALSA node names ──

# Find Apollo pro-audio node names via pw-dump (reliable, handles any PCI address)
eval "$(pw-dump 2>/dev/null | python3 -c "
import json, sys
data = json.load(sys.stdin)
inp = out = ''
for obj in data:
    props = obj.get('info', {}).get('props', {})
    if props.get('alsa.driver_name') != 'ua_apollo': continue
    name = props.get('node.name', '')
    if 'input' in name and not inp: inp = name
    if 'output' in name and not out: out = name
print(f'INPUT_NODE=\"{inp}\"')
print(f'OUTPUT_NODE=\"{out}\"')
" 2>/dev/null || echo 'INPUT_NODE="" ; OUTPUT_NODE=""')"

[ -z "$INPUT_NODE" ] && die "Apollo pro-audio input node not found. Is pro-audio profile active?"
[ -z "$OUTPUT_NODE" ] && die "Apollo pro-audio output node not found. Is pro-audio profile active?"

log "Input node:  $INPUT_NODE"
log "Output node: $OUTPUT_NODE"

# Playback DMA index of VIRTUAL 1, which differs per model because the
# channels ahead of it do: x4 has 4 line outs and no ADAT, x8p has 8 of each.
#
#   x4   MON 0-1  LINE 2-5  S/PDIF 6-7   VIRTUAL 8-15   CUE 16-23
#   x8p  MON 0-1  LINE 2-9  ADAT 10-17   VIRTUAL 18-25  CUE 26-33
#
# Derived from the output node's channel count rather than hardcoded, so a
# model with another layout falls through to "no virtual sinks" instead of
# quietly writing audio to the wrong channels.
#
# Retried, because the node reports audio.channels = 0 until it has negotiated
# a format, which takes noticeably longer than the profile switch above. Read
# it too early -- as this did, once, after a fixed sleep 1 -- and you get 0,
# which maps to no VIRT_BASE, which silently generates a config with no
# virtual sinks at all. That is how an x4-shaped config kept reappearing on an
# x8p: not a stale file, but this regenerating it on every boot.
read_virt_base() {
    pw-dump 2>/dev/null | python3 -c "
import json, sys
want = '$OUTPUT_NODE'
for obj in json.load(sys.stdin):
    props = obj.get('info', {}).get('props', {})
    if props.get('node.name') != want: continue
    ch = props.get('audio.channels')
    print({24: 8, 34: 18}.get(ch, ''))
    break
" 2>/dev/null
}

VIRT_BASE=""
for _try in $(seq 1 15); do
    VIRT_BASE="$(read_virt_base)"
    [ -n "$VIRT_BASE" ] && break
    sleep 1
done
[ -z "$VIRT_BASE" ] && log "Warning: output node never reported a known channel count after 15s"

# S/PDIF sits immediately before VIRTUAL on the x4 (AUX6/7). The x8p playback
# map has no S/PDIF entry at all -- MON, LINE 1-8, ADAT 1-8, VIRTUAL, CUE --
# so AUX6/7 there is LINE 5/6, and pointing a "S/PDIF" sink at it would send
# audio out the wrong jacks. Only emit the sink where the model has one.
#
# Both blocks below are expanded into the heredoc as $SPDIF_SINK/$VIRTUAL_SINKS,
# and the heredoc does not expand a second time, so $OUTPUT_NODE must already be
# substituted here.
SPDIF_SINK=""
if [ "$VIRT_BASE" = "8" ]; then
    log "S/PDIF out: AUX6/AUX7"
    SPDIF_SINK="    { name = libpipewire-module-loopback
        args = {
            node.description = \"Apollo S/PDIF Out\"
            capture.props = {
                node.name           = \"apollo_spdif_out\"
                media.class         = \"Audio/Sink\"
                audio.position      = [ FL FR ]
            }
            playback.props = {
                node.target         = \"$OUTPUT_NODE\"
                node.dont-fallback  = true
                audio.position      = [ AUX6 AUX7 ]
                stream.dont-remix   = true
            }
        }
    }"
elif [ -n "$VIRT_BASE" ]; then
    log "S/PDIF out: absent from this model's playback map - sink omitted"
fi

VIRTUAL_SINKS=""
if [ -n "$VIRT_BASE" ]; then
    log "Virtual base: AUX$VIRT_BASE (VIRTUAL 1)"
    # VIRTUAL 1-8 as four stereo sinks. Host audio sent here shows on the
    # console's VIRT strips the way the OS output does on macOS, and these are
    # what the mixer daemon meters those strips from, since virtual channels
    # never come back on the capture stream.
    for pair in 0 1 2 3; do
        l=$((VIRT_BASE + pair * 2))
        r=$((l + 1))
        a=$((pair * 2 + 1))
        b=$((pair * 2 + 2))
        VIRTUAL_SINKS="$VIRTUAL_SINKS
    { name = libpipewire-module-loopback
        args = {
            node.description = \"Apollo Virtual $a+$b\"
            capture.props = {
                node.name           = \"apollo_virtual_$a$b\"
                media.class         = \"Audio/Sink\"
                audio.position      = [ FL FR ]
            }
            playback.props = {
                node.target         = \"$OUTPUT_NODE\"
                node.dont-fallback  = true
                audio.position      = [ AUX$l AUX$r ]
                stream.dont-remix   = true
            }
        }
    }
"
    done
else
    log "Virtual base: unknown output geometry - skipping virtual sinks"
fi

# Software mix bridges: sum each VIRTUAL pair into the monitor bus.
#
# The virtual sinks above land on the hardware's VIRTUAL playback channels,
# which feed the DSP mixer -- and on the x8p that mixer is not in the audio
# path, so audio sent to a VIRT strip is inaudible and its fader and mute do
# nothing.  Until the DSP plugin chain is understood, each pair is also tapped
# and summed into apollo_monitor in software, and the mixer daemon applies the
# strip's fader/mute to the "virt<NM>_to_mon" node (see mixer-engine/
# software_mix.py).  Remove these once the DSP mixer does the summing.
#
# capture.props MUST carry stream.capture.sink = true.  Without it the capture
# side does not attach to the named sink's monitor at all -- it falls through
# to the default source, which on this machine is the Apollo hardware capture,
# and that routes the mic inputs straight into the monitor bus.
VIRTUAL_BRIDGES=""
if [ -n "$VIRT_BASE" ]; then
    for pair in 0 1 2 3; do
        a=$((pair * 2 + 1))
        b=$((pair * 2 + 2))
        VIRTUAL_BRIDGES="$VIRTUAL_BRIDGES
    { name = libpipewire-module-loopback
        args = {
            node.description = \"Apollo Virtual $a+$b to Monitor\"
            capture.props = {
                node.name           = \"virt$a${b}_tap\"
                stream.capture.sink = true
                target.object       = \"apollo_virtual_$a$b\"
                node.dont-fallback  = true
                node.passive        = false
            }
            playback.props = {
                node.name           = \"virt$a${b}_to_mon\"
                target.object       = \"apollo_monitor\"
                node.dont-fallback  = true
            }
        }
    }
"
    done
fi

# ── Step 4: Generate loopback config ──
#
# Apollo x4 channel map at 48kHz:
#
# CAPTURE (22ch, AUX0-21):
#   AUX0-1:   Mic/Line/HiZ 1-2
#   AUX2-3:   Mic/Line 3-4
#   AUX4-5:   S/PDIF L/R
#   AUX6-13:  Virtual 1-8
#   AUX14-15: Mon L/R
#   AUX16-17: AUX1 L/R
#   AUX18-19: AUX2 L/R
#   AUX20-21: Talkback 1-2
#
# PLAYBACK (24ch, AUX0-23):
#   AUX0-1:   Mon L/R
#   AUX2-5:   Line 1-4
#   AUX6-7:   S/PDIF L/R
#   AUX8-15:  Virtual 1-8
#   AUX16-17: CUE1 L/R
#   AUX18-19: CUE2 L/R
#   AUX20-21: CUE3 L/R
#   AUX22-23: CUE4 L/R

mkdir -p "$CONF_DIR"

cat > "$CONF_FILE" << CONF
# Auto-generated by setup-apollo-io.sh — do not edit manually
# Apollo x4 virtual I/O devices mapped to pro-audio channels
# Input: $INPUT_NODE | Output: $OUTPUT_NODE
#
# Every target below carries node.dont-fallback = true. Do not remove it.
# When the Apollo is powered off its ALSA node disappears, and WirePlumber
# relinks any loopback that pointed at it to the *default* node instead.
# Measured with the unit off: apollo_monitor and all four VIRTUAL sinks had
# silently re-attached to the HDMI output, so audio sent to an "Apollo" sink
# played out the HDMI speakers at full level with no monitor attenuation,
# and the mixer daemon's output meter was reading hdmi-stereo:monitor --
# the console showed live meters for audio that never touched the Apollo.
#
# node.dont-reconnect is NOT sufficient: it governs losing an established
# link, not the initial connect, and was measured still falling back to HDMI.
# node.dont-fallback makes the loopback refuse to instantiate at all when its
# target is missing, which is what we want -- no device, no phantom Apollo
# nodes. Recreating them when the unit returns is the hotplug hook's job.

context.modules = [

    # ═══════════════════════════════════════════
    # CAPTURE SOURCES (Apollo → PipeWire)
    # Pattern from PipeWire docs: capture side targets ALSA input (passive),
    # playback side presents as Audio/Source for apps to read from.
    # ═══════════════════════════════════════════

    # Mic 1 (mono)
    { name = libpipewire-module-loopback
        args = {
            node.description = "Apollo Mic 1"
            capture.props = {
                audio.position      = [ AUX0 ]
                stream.dont-remix   = true
                node.target         = "$INPUT_NODE"
                node.dont-fallback  = true
                node.passive        = true
            }
            playback.props = {
                node.name           = "apollo_mic_1"
                media.class         = "Audio/Source"
                audio.position      = [ MONO ]
            }
        }
    }

    # Mic 2 (mono)
    { name = libpipewire-module-loopback
        args = {
            node.description = "Apollo Mic 2"
            capture.props = {
                audio.position      = [ AUX1 ]
                stream.dont-remix   = true
                node.target         = "$INPUT_NODE"
                node.dont-fallback  = true
                node.passive        = true
            }
            playback.props = {
                node.name           = "apollo_mic_2"
                media.class         = "Audio/Source"
                audio.position      = [ MONO ]
            }
        }
    }

    # Mic 1+2 Stereo
    { name = libpipewire-module-loopback
        args = {
            node.description = "Apollo Mic 1+2"
            capture.props = {
                audio.position      = [ AUX0 AUX1 ]
                stream.dont-remix   = true
                node.target         = "$INPUT_NODE"
                node.dont-fallback  = true
                node.passive        = true
            }
            playback.props = {
                node.name           = "apollo_mic_stereo"
                media.class         = "Audio/Source"
                audio.position      = [ FL FR ]
            }
        }
    }

    # Mic 3 (mono) — Line 3
    { name = libpipewire-module-loopback
        args = {
            node.description = "Apollo Mic 3"
            capture.props = {
                audio.position      = [ AUX2 ]
                stream.dont-remix   = true
                node.target         = "$INPUT_NODE"
                node.dont-fallback  = true
                node.passive        = true
            }
            playback.props = {
                node.name           = "apollo_mic_3"
                media.class         = "Audio/Source"
                audio.position      = [ MONO ]
            }
        }
    }

    # Mic 4 (mono) — Line 4
    { name = libpipewire-module-loopback
        args = {
            node.description = "Apollo Mic 4"
            capture.props = {
                audio.position      = [ AUX3 ]
                stream.dont-remix   = true
                node.target         = "$INPUT_NODE"
                node.dont-fallback  = true
                node.passive        = true
            }
            playback.props = {
                node.name           = "apollo_mic_4"
                media.class         = "Audio/Source"
                audio.position      = [ MONO ]
            }
        }
    }

    # Line 3+4 (stereo)
    { name = libpipewire-module-loopback
        args = {
            node.description = "Apollo Line In 3+4"
            capture.props = {
                audio.position      = [ AUX2 AUX3 ]
                stream.dont-remix   = true
                node.target         = "$INPUT_NODE"
                node.dont-fallback  = true
                node.passive        = true
            }
            playback.props = {
                node.name           = "apollo_line_34"
                media.class         = "Audio/Source"
                audio.position      = [ FL FR ]
            }
        }
    }

    # Talkback Mic: capture AUX20-21, but requires DSP MODULE_ACTIVATE
    # (PostConnect ring command) to produce signal. Not yet implemented.
    # See: plans/260318-0901-capture-postconnect/plan.md

    # S/PDIF In (stereo capture) — UNTESTED: needs S/PDIF source connected
    { name = libpipewire-module-loopback
        args = {
            node.description = "Apollo S/PDIF In"
            capture.props = {
                audio.position      = [ AUX4 AUX5 ]
                stream.dont-remix   = true
                node.target         = "$INPUT_NODE"
                node.dont-fallback  = true
                node.passive        = true
            }
            playback.props = {
                node.name           = "apollo_spdif_in"
                media.class         = "Audio/Source"
                audio.position      = [ FL FR ]
            }
        }
    }

    # ═══════════════════════════════════════════
    # PLAYBACK SINKS (PipeWire → Apollo)
    # Pattern: capture side = Audio/Sink (apps write here),
    # playback side targets ALSA output (NOT passive — must drive output).
    # ═══════════════════════════════════════════

    # Monitor L/R (main speakers)
    { name = libpipewire-module-loopback
        args = {
            node.description = "Apollo Monitor L/R"
            capture.props = {
                node.name           = "apollo_monitor"
                media.class         = "Audio/Sink"
                audio.position      = [ FL FR ]
            }
            playback.props = {
                node.target         = "$OUTPUT_NODE"
                node.dont-fallback  = true
                audio.position      = [ AUX0 AUX1 ]
                stream.dont-remix   = true
            }
        }
    }

    # Line Out 1+2
    { name = libpipewire-module-loopback
        args = {
            node.description = "Apollo Line Out 1+2"
            capture.props = {
                node.name           = "apollo_line_out_12"
                media.class         = "Audio/Sink"
                audio.position      = [ FL FR ]
            }
            playback.props = {
                node.target         = "$OUTPUT_NODE"
                node.dont-fallback  = true
                audio.position      = [ AUX2 AUX3 ]
                stream.dont-remix   = true
            }
        }
    }

    # Line Out 3+4
    { name = libpipewire-module-loopback
        args = {
            node.description = "Apollo Line Out 3+4"
            capture.props = {
                node.name           = "apollo_line_out_34"
                media.class         = "Audio/Sink"
                audio.position      = [ FL FR ]
            }
            playback.props = {
                node.target         = "$OUTPUT_NODE"
                node.dont-fallback  = true
                audio.position      = [ AUX4 AUX5 ]
                stream.dont-remix   = true
            }
        }
    }

    # S/PDIF Out (stereo playback) — UNTESTED: needs S/PDIF receiver connected
$SPDIF_SINK

$VIRTUAL_SINKS
$VIRTUAL_BRIDGES
]
CONF

log "Generated config: $CONF_FILE"
log "  Sources: Mic 1-4, Mic 1+2 (stereo), Line In 3+4 (stereo), S/PDIF In"
log "  Sinks:   Monitor L/R, Line Out 1+2, Line Out 3+4, S/PDIF Out"

# ── Step 5: Restart PipeWire to load the config ──

# PipeWire reads conf.d on startup, so we need a restart to pick up the new config.
if systemctl --user is-active pipewire.service &>/dev/null; then
    log "Restarting PipeWire to load new config..."
    systemctl --user restart pipewire.service
    sleep 2
    wait_for_pipewire

    # Re-set pro-audio profile after restart (lost during restart).
    # Matched on "Apollo" alone: this grepped 'Apollo x4', so on any other
    # model -- x8p included -- NEW_DEVID came back empty, the profile was
    # never restored, and every loopback above silently lost its target,
    # taking the machine's audio with it.
    sleep 1
    NEW_DEVID=$(wpctl status 2>/dev/null | grep 'Apollo' | grep '\[alsa\]' | grep -oP '[0-9]+' | head -1 || true)
    if [ -n "$NEW_DEVID" ]; then
        wpctl set-profile "$NEW_DEVID" 1 2>/dev/null || true
        log "Re-set pro-audio profile (device $NEW_DEVID)"
    else
        log "WARNING: no Apollo [alsa] device in wpctl - pro-audio profile NOT restored"
    fi
fi

# ── Step 6: Verify ──

sleep 2
SOURCES=$(wpctl status 2>/dev/null | grep -c 'Apollo' || echo 0)
log "Apollo nodes visible in wpctl: $SOURCES"

if [ "$SOURCES" -gt 0 ]; then
    log "Setup complete!"
else
    log "Warning: no Apollo virtual nodes found. Check: wpctl status"
fi
