"""Software mixing for the virtual strips.

The x8p DSP mixer accepts and acknowledges every SEL131 mixer parameter, but it
is not in the audio path: playback runs DMA -> outputs, so a fader or mute
written to the DSP is inaudible on real playback.  Until the plugin chain is
understood (see docs/apollo-mixer-next-session.md, P3), the VIRT sinks are
summed into the monitor bus by PipeWire loopbacks and the strip's fader/mute are
applied to those loopback nodes here instead.

Signal path per virtual pair, all of it created by setup-apollo-io.sh:

    host app -> apollo_virtual_12 (sink) -> virt12_tap
                                         -> virt12_to_mon -> apollo_monitor

`virt<NM>_to_mon` is the node this module drives.  Gains are written to
`channelVolumes`, which PipeWire applies as a linear amplitude factor -- no
taper of its own, so the dB the console asks for is the dB that is applied.

This is deliberately a bridge, not the destination: it cannot drive hardware
preamp relays and it is not where upstream wants the mix to happen.
"""

import json
import logging
import subprocess

log = logging.getLogger("software-mix")

# Virtual channel mixer bus ids, as resolved from channel Names by
# HardwareRouter._resolve_channel_roles(): VIRTUAL 1 is 0x18 on every model.
VIRTUAL_BUS_BASE = 0x18
VIRTUAL_BUS_LAST = 0x1F

_SILENCE_DB = -144.0


def bus_to_virtual_pair(bus):
    """Virtual pair index (0-3) for a mixer bus id, or None if not virtual.

    VIRTUAL 1+2 -> 0, VIRTUAL 3+4 -> 1, and so on.  Pairs, not channels,
    because one loopback carries a stereo pair.
    """
    if bus is None or not VIRTUAL_BUS_BASE <= bus <= VIRTUAL_BUS_LAST:
        return None
    return (bus - VIRTUAL_BUS_BASE) // 2


def db_to_linear(db):
    """Console dB -> linear amplitude for channelVolumes."""
    if db <= _SILENCE_DB:
        return 0.0
    return 10.0 ** (db / 20.0)


class SoftwareMixBridge:
    """Applies virtual-strip fader and mute to the PipeWire bridge nodes.

    Node ids are cached but re-resolved whenever a write fails, since the
    loopbacks are separate processes that can be restarted independently of
    the daemon and come back with new ids.
    """

    def __init__(self):
        self._ids = {}
        self._warned = set()

    @staticmethod
    def node_name(pair):
        """PipeWire node name carrying virtual pair `pair` into the monitor."""
        return "virt%d%d_to_mon" % (pair * 2 + 1, pair * 2 + 2)

    def _refresh_ids(self):
        try:
            out = subprocess.run(["pw-dump"], capture_output=True, text=True,
                                 timeout=5).stdout
            found = {}
            for obj in json.loads(out):
                props = (obj.get("info") or {}).get("props") or {}
                name = props.get("node.name", "")
                if name.endswith("_to_mon"):
                    found[name] = obj["id"]
            self._ids = found
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            log.debug("pw-dump failed while resolving bridge nodes: %s", exc)
        return self._ids

    def _node_id(self, name, refresh=False):
        if refresh or name not in self._ids:
            self._refresh_ids()
        return self._ids.get(name)

    def _set_props(self, pair, props, what):
        """Write a Props pod to the bridge node for `pair`.

        Returns True if the write went out.  A miss is logged once per node so
        a device without the loopbacks does not spam the log on every fader
        move -- the strip still writes to the DSP either way.
        """
        name = self.node_name(pair)
        for attempt in (0, 1):
            node_id = self._node_id(name, refresh=bool(attempt))
            if node_id is None:
                continue
            try:
                res = subprocess.run(["pw-cli", "s", str(node_id), "Props", props],
                                     capture_output=True, text=True, timeout=5)
            except (OSError, subprocess.SubprocessError) as exc:
                log.debug("pw-cli failed for %s: %s", name, exc)
                continue
            if res.returncode == 0:
                self._warned.discard(name)
                log.info("SW MIX: %s %s", name, what)
                return True
            # Stale id: the node was recreated. Retry once against a fresh dump.
        if name not in self._warned:
            self._warned.add(name)
            log.warning("SW MIX: no PipeWire bridge node %s -- virtual strip "
                        "fader/mute will not be audible (run "
                        "configs/pipewire/setup-apollo-io.sh)", name)
        return False

    def set_fader_db(self, pair, db):
        """Apply the strip fader, in console dB, to the bridge node."""
        linear = db_to_linear(db)
        return self._set_props(
            pair, "{ channelVolumes: [ %.6f, %.6f ] }" % (linear, linear),
            "fader %.1f dB (linear %.6f)" % (db, linear))

    def set_mute(self, pair, muted):
        """Apply the strip mute to the bridge node."""
        return self._set_props(pair, "{ mute: %s }" % ("true" if muted else "false"),
                               "mute %s" % ("ON" if muted else "OFF"))
