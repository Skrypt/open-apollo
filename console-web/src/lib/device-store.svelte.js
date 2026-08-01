/**
 * Svelte 5 reactive store backed by the mixer daemon WebSocket.
 * Auto-populates from device tree and syncs bidirectionally.
 *
 * Uses .svelte.js extension for $state/$derived runes at module level.
 */
import { SvelteMap } from "svelte/reactivity";
import * as ws from "./ws-client.js";

// ── Reactive state ──────────────────────────────────────────
// SvelteMap gives reliable reactivity for dynamic-key access — plain $state({})
// proxies don't notify derivations that read non-existent keys first.
const tree = new SvelteMap();
// Dev-time inspector — open DevTools and type window.__tree.get("...") / .size
if (typeof window !== "undefined") window.__tree = tree;
let connectionState = $state("disconnected");

// Layout used before any device answers — also what the UI renders while
// disconnected, so the mixer shows a plausible shape instead of an empty shell.
// Apollo x4 geometry; replaced by the derived layout on tree:init.
const FALLBACK_LAYOUT = {
  analog: [0, 1, 2, 3],
  adat: [4, 5, 6, 7, 8, 9, 10, 11],
  spdif: [12, 13],
  virtual: [14, 15, 16, 17, 18, 19, 20, 21],
  preamp: [0, 1, 2, 3],
  talkback: 22,
  derived: false,
};
const FALLBACK_MONITOR = "/devices/0/outputs/18";

let deviceInfo = $state({
  type: "", name: "", inputs: 0, outputs: 0, preamps: 0,
  layout: FALLBACK_LAYOUT,
  monitorPrefix: FALLBACK_MONITOR,
  // Whether the Apollo itself is attached, which is NOT the same thing as
  // whether the websocket is up. With the unit powered off the daemon stays
  // connected and happily serves a full tree, so the console used to show a
  // green dot and live-looking strips for hardware that was not there.
  online: true,
});

const subscribed = new Set();

// ── Public API ──────────────────────────────────────────────

export function getTree() { return tree; }
export function getConnectionState() { return connectionState; }
export function getDeviceInfo() { return deviceInfo; }

// ── Device layout derivation ────────────────────────────────
// Channel indices differ per device, so nothing here may hardcode one. The
// daemon serves a Name for every input and output in tree:init, which is the
// only reliable source:
//
//   x4  : ANALOG 0-3, ADAT 4-11, S/PDIF 12-13, VIRTUAL 14-21, TALKBACK 22
//   x8p : ANALOG 0-7, ADAT 8-15, S/PDIF 16-17, VIRTUAL 18-25, TALKBACK 26
//
// Getting this wrong is silent: a strip bound to the wrong index reads and
// writes a real channel that simply isn't the one on its label.
const MONITOR_MARKER = "/CRMonitorLevel/value";
let _warnedNoNames = false;

/** Input indices grouped by kind, read from /devices/0/inputs/<i>/Name. */
export function getChannelLayout() {
  const analog = [], adat = [], spdif = [], virtual = [], preamp = new Set();
  let talkback = null, named = 0;

  for (const [path, value] of tree) {
    const pm = path.match(/^\/devices\/0\/inputs\/(\d+)\/preamps\/0\//);
    if (pm) preamp.add(parseInt(pm[1], 10));

    const m = path.match(/^\/devices\/0\/inputs\/(\d+)\/Name\/value$/);
    if (!m || typeof value !== "string") continue;
    const i = parseInt(m[1], 10);
    const name = value.trim().toUpperCase();
    named++;
    if (name.startsWith("ANALOG")) analog.push(i);
    else if (name.startsWith("ADAT")) adat.push(i);
    else if (name.startsWith("S/PDIF")) spdif.push(i);
    else if (name.startsWith("VIRTUAL")) virtual.push(i);
    else if (name.startsWith("TALKBACK")) talkback = i;
    // "N/A n" and anything unrecognised is deliberately dropped.
  }

  if (!named) {
    if (!_warnedNoNames) {
      _warnedNoNames = true;
      console.warn("[store] tree has no input Name properties — using Apollo x4 fallback layout");
    }
    return FALLBACK_LAYOUT;
  }

  const asc = (a, b) => a - b;
  return {
    analog: analog.sort(asc),
    adat: adat.sort(asc),
    spdif: spdif.sort(asc),
    virtual: virtual.sort(asc),
    // Only analog inputs carry preamps (x4: 0-3, x8p: 0-7).
    preamp: [...preamp].sort(asc),
    talkback,
    derived: true,
  };
}

/** Send buses this device actually supports, from inputs/<i>/sends/<s>/Name+ID.
 *
 * Every input exposes six sends (0,1 = AUX 1/2, 2..5 = CUE 1-4), but a device
 * only has as many cue buses as CueBusCount reports (2 on x4 and x8p), and the
 * daemon's _SEND_IDX_TO_SUB only maps sends 0-3 to hardware sub-params. Filter
 * to what the device really has so the UI never shows dead controls.
 */
export function getSendBuses() {
  // Sends are identical across inputs; read them off the first input that has any.
  const found = new Map();
  for (const [path, value] of tree) {
    const m = path.match(/^\/devices\/0\/inputs\/(\d+)\/sends\/(\d+)\/(Name|ID)\/value$/);
    if (!m) continue;
    const sendIdx = parseInt(m[2], 10);
    const entry = found.get(sendIdx) ?? {};
    entry[m[3] === "Name" ? "name" : "id"] = value;
    found.set(sendIdx, entry);
  }
  if (!found.size) return [];

  const cueBuses = Number(
    tree.get("/devices/0/CueBusCount/value") ?? tree.get("/CueBusCount/value") ?? 2
  );

  const out = [];
  for (const [idx, { name, id }] of [...found].sort((a, b) => a[0] - b[0])) {
    if (typeof id !== "string") continue;
    const cue = id.match(/^cue(\d+)$/);
    if (cue && Number(cue[1]) > cueBuses) continue;   // bus not present on this device
    out.push({ idx, id, name: name ?? id.toUpperCase() });
  }
  return out;
}

/** Output index whose Name matches, e.g. "MONITOR", "HP 1", "CUE 1". */
export function getOutputIndexByName(name) {
  const want = name.trim().toUpperCase();
  for (const [path, value] of tree) {
    const m = path.match(/^\/devices\/0\/outputs\/(\d+)\/Name\/value$/);
    if (m && typeof value === "string" && value.trim().toUpperCase() === want) {
      return parseInt(m[1], 10);
    }
  }
  return null;
}

/** Path prefix of the control-room monitor output (x4: 18, x8p: 22). */
export function getMonitorPrefix() {
  const idx = getOutputIndexByName("MONITOR");
  if (idx !== null) return `/devices/0/outputs/${idx}`;
  // No Name properties: fall back to locating the monitor by a control only it has.
  for (const path of tree.keys()) {
    if (path.endsWith(MONITOR_MARKER)) return path.slice(0, -MONITOR_MARKER.length);
  }
  return FALLBACK_MONITOR;
}

export function getValue(path) {
  return tree.get(path);
}

/** Set a value — optimistic update + send to daemon */
export function setValue(path, value) {
  tree.set(path, value);
  ws.set(path, value);
}

/** Subscribe to a path for live updates */
export function subscribePath(path) {
  if (subscribed.has(path)) return;
  subscribed.add(path);
  ws.subscribe(path);
}

export function subscribePaths(paths) {
  for (const p of paths) subscribePath(p);
}

/** Force a retry after fatal give-up */
export function retryConnection() {
  connectionState = "connecting";
  ws.retryNow();
}

/** Connect to the daemon */
export function connectToDaemon(host = "localhost", port = 4721) {
  connectionState = "connecting";

  ws.connect(`ws://${host}:${port}`, {
    onConnect: () => {
      connectionState = "connected";
      ws.getDeviceTree();
    },

    onDisconnect: () => {
      // Distinguish auto-reconnecting from idle. ws-client schedules a retry
      // unless disconnect() was called manually, so we surface "reconnecting".
      connectionState = "reconnecting";
      // Clear so re-subscription via tree:init → _subscribeDefaults re-fires.
      // Tree itself kept — avoids flicker during short reconnects; refilled by tree:init.
      subscribed.clear();
    },

    onFatal: () => {
      connectionState = "failed";
    },

    onMessage: (path, data, params) => {
      if (params.message_id === "tree:init") {
        _populateTree(data, "/devices");
        _detectDevice();
        _subscribeDefaults();
      } else if (path && data !== undefined) {
        if (path.endsWith("/DimOn/value") || path.endsWith("/Mute/value")) {
          console.log("[store] push:", path, "=", data);
        }
        tree.set(path, data);
      }
    },
  });
}

// ── Internal ────────────────────────────────────────────────

// Daemon tree shape: every node = { properties: {<name>:{type,value,...}}, children: {<key>:<node>} }.
// Canonical paths: "<prefix>/<child-key>" for children, "<prefix>/<prop-name>/value" for values.
function _populateTree(node, prefix) {
  if (!node || typeof node !== "object") return;

  const props = node.properties;
  if (props && typeof props === "object") {
    for (const [pname, pdata] of Object.entries(props)) {
      if (pdata && typeof pdata === "object" && "value" in pdata) {
        tree.set(`${prefix}/${pname}/value`, pdata.value);
      }
    }
  }

  const children = node.children;
  if (children && typeof children === "object") {
    for (const [key, child] of Object.entries(children)) {
      _populateTree(child, `${prefix}/${key}`);
    }
  }
}

function _detectDevice() {
  let inputs = 0, outputs = 0;
  const preampIdx = new Set();
  for (const path of tree.keys()) {
    const im = path.match(/\/devices\/0\/inputs\/(\d+)\//);
    if (im) inputs = Math.max(inputs, parseInt(im[1]) + 1);
    const om = path.match(/\/devices\/0\/outputs\/(\d+)\//);
    if (om) outputs = Math.max(outputs, parseInt(om[1]) + 1);
    const pm = path.match(/\/inputs\/\d+\/preamps\/(\d+)\//);
    if (pm) preampIdx.add(pm[1]);
  }
  // Resolved once per tree:init rather than in a $derived — the scan is O(tree)
  // and the layout only changes when the device does, not when meters tick.
  const layout = getChannelLayout();
  const sends = getSendBuses();
  deviceInfo = {
    type: tree.get("/devices/0/Type/value") || "Apollo",
    name: tree.get("/devices/0/DeviceName/value") || "Apollo x4",
    inputs, outputs,
    preamps: preampIdx.size,
    layout,
    sends,
    monitorPrefix: getMonitorPrefix(),
    online: tree.get("/devices/0/DeviceOnline/value") !== false,
  };
  console.log("[store] device:", $state.snapshot(deviceInfo), "paths:", tree.size);
  console.log("[store] layout:", layout.derived ? "derived from tree" : "FALLBACK (x4)",
              "analog:", layout.analog, "spdif:", layout.spdif,
              "virtual:", layout.virtual, "preamp:", layout.preamp,
              "monitor:", deviceInfo.monitorPrefix);
  console.log("[store] sends:", sends.map(s => `${s.idx}:${s.name}`).join(", ") || "(none)");
}

/** Fader/pan/solo/mute/meter paths every input strip needs. */
function _stripPaths(i) {
  const inp = `/devices/0/inputs/${i}`;
  return [
    `${inp}/Gain/value`, `${inp}/Pan/value`,
    `${inp}/Solo/value`, `${inp}/Mute/value`,
    `${inp}/FaderLevelTapered/value`,
    // FaderLevel is the daemon's own dB for the tapered value above. Displayed
    // verbatim, because a local curve disagrees with what the hardware got
    // (tapered 0.8 is 1.0 dB, not the +2.4 a linear-ish approximation shows).
    `${inp}/FaderLevel/value`,
    `${inp}/meters/0/MeterLevel/value`, `${inp}/meters/0/MeterPeakLevel/value`,
  ];
}

function _subscribeDefaults() {
  // Every index comes from the derived layout — an x8p has 8 analog inputs and
  // its virtuals start at 18, so fixed ranges would subscribe the wrong channels.
  const layout = getChannelLayout();

  // Analog channels: strip + preamp.
  for (const i of layout.analog) {
    const pre = `/devices/0/inputs/${i}/preamps/0`;
    subscribePaths([
      `${pre}/Gain/value`, `${pre}/48V/value`, `${pre}/Pad/value`,
      `${pre}/LowCut/value`, `${pre}/Phase/value`, `${pre}/InputSource/value`,
    ]);
    subscribePaths([..._stripPaths(i), `/devices/0/inputs/${i}/IOType/value`]);
  }

  // S/PDIF and virtual playback channels: strip only, no preamp.
  for (const i of [...layout.spdif, ...layout.virtual]) {
    subscribePaths(_stripPaths(i));
  }

  // AUX/CUE send levels for every channel that gets a strip.
  const sends = getSendBuses();
  for (const i of [...layout.analog, ...layout.spdif, ...layout.virtual]) {
    for (const s of sends) {
      subscribePaths([
        `/devices/0/inputs/${i}/sends/${s.idx}/GainTapered/value`,
        // Gain (dB) is the daemon's own conversion — displayed verbatim so the
        // readout can't disagree with what the hardware received.
        `/devices/0/inputs/${i}/sends/${s.idx}/Gain/value`,
        `/devices/0/inputs/${i}/sends/${s.idx}/Bypass/value`,
      ]);
    }
  }

  // Monitor — index varies by device, so derive it from the populated tree
  const mon = getMonitorPrefix();
  subscribePaths([
    `${mon}/CRMonitorLevelTapered/value`, `${mon}/CRMonitorLevel/value`,
    `${mon}/Mute/value`, `${mon}/MixToMono/value`, `${mon}/DimOn/value`,
    `${mon}/meters/0/MeterLevel/value`, `${mon}/meters/1/MeterLevel/value`,
    `${mon}/meters/0/MeterPeakLevel/value`, `${mon}/meters/1/MeterPeakLevel/value`,
  ]);
  subscribePaths([
    "/SampleRate/value", "/ClockSource/value",
    "/TotalDSPLoad/value", "/TotalPGMLoad/value", "/TotalMEMLoad/value",
    "/devices/0/DeviceName/value",
    "/devices/0/DeviceOnline/value",
  ]);
}
