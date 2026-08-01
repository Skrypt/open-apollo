<!--
  Per-channel AUX/CUE sends — one row per send bus the device reports.

  The send buses come from the device tree (inputs/<i>/sends/<s>/Name+ID), so
  this renders AUX 1/2 plus however many CUE buses the device actually has;
  see getSendBuses() in device-store. Levels write GainTapered (0..1), which
  the daemon converts and routes to the input bus sub-param for that send.
-->
<script>
  import Knob from "./Knob.svelte";
  import ToggleButton from "./ToggleButton.svelte";
  import { getValue, setValue, getDeviceInfo } from "./device-store.svelte.js";

  let {
    ch = null,        // daemon input channel index (0-based)
    stereo = false,
  } = $props();

  let sends = $derived(getDeviceInfo().sends ?? []);

  const base = $derived(ch === null ? null : `/devices/0/inputs/${ch}`);
  // Stereo strips mirror writes to the right channel, matching ChannelStrip.
  const baseR = $derived(ch === null || !stereo ? null : `/devices/0/inputs/${ch + 1}`);

  function sendPath(prefix, sendIdx, prop) {
    return `${prefix}/sends/${sendIdx}/${prop}/value`;
  }

  function levelOf(sendIdx) {
    if (!base) return 0;
    return getValue(sendPath(base, sendIdx, "GainTapered")) ?? 0;
  }

  // Show the daemon's own Gain (dB) rather than interpolating the tapered
  // value: the taper is non-linear, so a local min..max mapping would display
  // a number the hardware never received (0.7 tapered is -4.5 dB, not -29).
  function dbOf(sendIdx) {
    if (!base) return "−∞";
    const db = getValue(sendPath(base, sendIdx, "Gain"));
    if (db === undefined || db === null || db <= -96) return "−∞";
    return db.toFixed(1);
  }

  function bypassOf(sendIdx) {
    if (!base) return false;
    return !!getValue(sendPath(base, sendIdx, "Bypass"));
  }

  function writeLevel(sendIdx, v) {
    if (!base) return;
    setValue(sendPath(base, sendIdx, "GainTapered"), v);
    if (baseR) setValue(sendPath(baseR, sendIdx, "GainTapered"), v);
  }

  function writeBypass(sendIdx, v) {
    if (!base) return;
    setValue(sendPath(base, sendIdx, "Bypass"), v);
    if (baseR) setValue(sendPath(baseR, sendIdx, "Bypass"), v);
  }
</script>

{#if sends.length}
  <div class="sends">
    {#each sends as s (s.idx)}
      <div class="send-row">
        <div class="send-label">{s.name}</div>
        <div class="send-controls">
          <Knob min={-96} max={0} unit="dB" color="gray" size={34}
                showArc={true} showValue={false}
                value={levelOf(s.idx)}
                onchange={(v) => writeLevel(s.idx, v)} />
          <ToggleButton label="M" color="red"
                        active={bypassOf(s.idx)}
                        onclick={(v) => writeBypass(s.idx, v)} />
        </div>
        <div class="send-db">{dbOf(s.idx)}</div>
      </div>
    {/each}
  </div>
{/if}

<style>
  .sends {
    display: flex;
    flex-direction: column;
    gap: var(--sp-xs);
    width: 100%;
  }

  .send-row {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 2px;
  }

  .send-label {
    color: var(--text-dimmed);
    font-family: var(--font-family);
    font-size: var(--font-tiny);
    letter-spacing: 1px;
  }

  .send-controls {
    display: flex;
    align-items: center;
    gap: var(--sp-xs);
  }

  .send-db {
    color: var(--text-secondary);
    font-family: var(--font-mono, var(--font-family));
    font-size: var(--font-tiny);
    font-variant-numeric: tabular-nums;
  }
</style>
