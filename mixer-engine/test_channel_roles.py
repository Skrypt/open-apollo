#!/usr/bin/env python3
"""Assert channel/output roles resolve per device, without hardware.

The state tree's channel order differs per device (Apollo x4 puts S/PDIF at
inputs 12-13 and VIRTUAL at 14-21; the x8p puts them at 16-17 and 18-25), and
outputs move too (MONITOR is 18 on the x4, 22 on the x8p). Any code that keys
on a fixed index is wrong on at least one device, so this test pins the
name-based resolution in hardware.HardwareRouter.

Run:  python3 test_channel_roles.py
"""
import json
import os
import sys

import hardware

MAPS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "device_maps")


class FakeTree:
    """Minimal state_tree stand-in backed by a device-map JSON."""

    def __init__(self, path):
        with open(path) as fh:
            data = json.load(fh)
        # Map-file paths have no /value suffix; the live tree does.
        self._values = {
            f"{e['path']}/value": e.get("value")
            for e in data["controls"]
            if "path" in e
        }

    def get(self, path):
        return self._values.get(path)

    def get_value(self, path):
        return self._values.get(path)


class FakeBackend:
    """Disconnected backend — keeps _sync_driver_state() a no-op."""
    connected = False
    device_path = None

    def get_driver_param(self, *_a, **_kw):
        return None


# (map file, expected input bus by tree index, expected output roles)
CASES = [
    (
        "device_map_apollo_x4.json",
        {
            0: 0x00,   # ANALOG 1
            3: 0x03,   # ANALOG 4
            4: 0x0C,   # ADAT 1      — positional table wrongly said 0x08
            11: 0x17,  # ADAT 8
            12: 0x08,  # S/PDIF L    — positional table wrongly said 0x16
            14: 0x18,  # VIRTUAL 1
            21: 0x1F,  # VIRTUAL 8
        },
        {"MONITOR": 18, "HP 1": 19, "HP 2": 20, "CUE 1": 14},
    ),
    (
        "device_map_apollo_x8p.json",
        {
            0: 0x00,   # ANALOG 1
            7: 0x07,   # ANALOG 8
            8: 0x0C,   # ADAT 1
            15: 0x17,  # ADAT 8
            16: 0x08,  # S/PDIF L
            18: 0x18,  # VIRTUAL 1   — positional table wrongly said 0x1C
            25: 0x1F,  # VIRTUAL 8
        },
        {"MONITOR": 22, "HP 1": 23, "HP 2": 24, "CUE 1": 18},
    ),
]


def main():
    failures = []
    for map_name, want_bus, want_out in CASES:
        path = os.path.join(MAPS, map_name)
        if not os.path.exists(path):
            print(f"SKIP {map_name} (not present)")
            continue

        router = hardware.HardwareRouter(FakeBackend(), FakeTree(path))
        print(f"=== {map_name}")

        for idx, expect in sorted(want_bus.items()):
            got = router._bus_for_input(idx)
            ok = got == expect
            print(f"   input {idx:2d} → bus 0x{got:02x}   "
                  f"{'ok' if ok else f'FAIL (want 0x{expect:02x})'}")
            if not ok:
                failures.append(f"{map_name}: input {idx} → 0x{got:02x}, want 0x{expect:02x}")

        for role, expect in want_out.items():
            got = router._output_index(role)
            ok = got == expect
            print(f"   {role:9s} → output {got}   "
                  f"{'ok' if ok else f'FAIL (want {expect})'}")
            if not ok:
                failures.append(f"{map_name}: {role} → {got}, want {expect}")

        # Role predicates used by _handle_output must agree with the indices.
        mon = want_out["MONITOR"]
        if not router._output_is(mon, "MONITOR"):
            failures.append(f"{map_name}: _output_is({mon}, MONITOR) is False")
        if router._cue_index_of(want_out["CUE 1"]) != 0:
            failures.append(f"{map_name}: CUE 1 did not resolve to cue index 0")
        print()

    if failures:
        print("FAILURES:")
        for f in failures:
            print("  -", f)
        return 1
    print("PASS — all channel and output roles resolved correctly")
    return 0


sys.exit(main())
