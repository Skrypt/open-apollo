<!--
  Preamp control section — real daemon-backed.
  Channel count comes from the device map (x4: 4, x8p: 8); MIC/LINE is
  available on all of them, Hi-Z only on the first two.
  HiZ is hardware auto-detect (1/4" TRS plug on ch 0-1) — not surfaced here:
  daemon readback decoder doesn't publish bit 24, so any indicator would
  silently go stale. Add when daemon plumbing lands.
-->
<script>
  import Knob from "./Knob.svelte";
  import ToggleButton from "./ToggleButton.svelte";
  import { getValue, setValue, getDeviceInfo } from "./device-store.svelte.js";

  // Preamp channels come from the device: the tree reports a preamps/0 node on
  // exactly the analog inputs (x4: 0-3, x8p: 0-7), so an x8p gets all eight
  // strips instead of the first four.
  let CHANNELS = $derived(getDeviceInfo().layout?.preamp ?? [0, 1, 2, 3]);

  // Every preamp channel is Mic/Line switchable on both devices. The device's
  // own routing table names them: x4 is MIC/LINE/HIZ 1-2 + MIC/LINE 3-4, x8p is
  // MIC/LINE/HIZ 1-2 + MIC/LINE 3-8. Only the first two add Hi-Z.
  //
  // This used to be CHANNELS.slice(0, 2), which conflated Hi-Z capability with
  // Mic/Line capability and rendered a *disabled* button reading "LINE" for
  // every other channel. On an x8p the rear inputs boot to Mic — the daemon
  // writes MicLine=0 at init — so the UI asserted the opposite of the truth and
  // a 1/4" source read as silence with no control to fix it.
  let MIC_LINE_CAPABLE = $derived(new Set(CHANNELS));

  // MIC/LINE, PAD, 48V write daemon state correctly but the ARM MCU does
  // not latch the physical relays yet — tracked in
  // plans/260424-0922-dsp-arm-relay-propagation/. Mark them "unverified" in
  // the UI so users aren't misled. Drop this once that plan ships.
  const RELAY_WARN = "Hardware relay not yet wired (DSP→ARM latch WIP, see plans/260424-0922-dsp-arm-relay-propagation/).";

  function preampPath(ch, prop) {
    return `/devices/0/inputs/${ch}/preamps/0/${prop}/value`;
  }
  function inputPath(ch, prop) {
    return `/devices/0/inputs/${ch}/${prop}/value`;
  }

  // Gain in dB (10..65). Knob is internally normalized 0..1 — convert at the boundary.
  const GAIN_MIN = 10;
  const GAIN_MAX = 65;
  function gainDbFor(ch) { return getValue(preampPath(ch, "Gain")) ?? GAIN_MIN; }
  function gainNormFor(ch) {
    const db = gainDbFor(ch);
    return Math.max(0, Math.min(1, (db - GAIN_MIN) / (GAIN_MAX - GAIN_MIN)));
  }
  function writeGainNorm(ch, norm) {
    const db = GAIN_MIN + norm * (GAIN_MAX - GAIN_MIN);
    setValue(preampPath(ch, "Gain"), db);
  }

  function v48For(ch)    { return getValue(preampPath(ch, "48V")) ?? false; }
  function padFor(ch)    { return getValue(preampPath(ch, "Pad")) ?? false; }
  function phaseFor(ch)  { return getValue(preampPath(ch, "Phase")) ?? false; }
  function lowCutFor(ch) { return getValue(preampPath(ch, "LowCut")) ?? false; }

  // IOType lives at /devices/0/inputs/{ch}/IOType — string "Mic"|"Line"|"Dante".
  // Defaults to Mic, which is what the rear combo inputs actually boot to.
  function ioTypeFor(ch) { return getValue(inputPath(ch, "IOType")) ?? "Mic"; }
  function isLine(ch)    { return String(ioTypeFor(ch)).toLowerCase() === "line"; }
  function writeIOType(ch, next) {
    // Non-preamp inputs have no IOType to switch; the daemon drops them too.
    if (!MIC_LINE_CAPABLE.has(ch)) return;
    setValue(inputPath(ch, "IOType"), next ? "Line" : "Mic");
  }

  function setPreamp(ch, prop, v) { setValue(preampPath(ch, prop), v); }
</script>

<div class="preamp-section">
  <div class="preamp-grid">
    {#each CHANNELS as ch}
      <div class="preamp-channel">
        <!-- Row 1: input-type toggle + Gain knob -->
        <div class="top-row">
          <div class="input-buttons">
            {#if MIC_LINE_CAPABLE.has(ch)}
              <ToggleButton
                label={isLine(ch) ? "LINE" : "MIC"}
                color={isLine(ch) ? "blue" : "green"}
                active={isLine(ch)}
                warn={RELAY_WARN}
                onclick={(v) => writeIOType(ch, v)}
              />
            {:else}
              <ToggleButton label="LINE" color="blue" active disabled />
            {/if}
          </div>
          <Knob
            min={GAIN_MIN} max={GAIN_MAX} unit="" color="green" size={52}
            value={gainNormFor(ch)}
            onchange={(v) => writeGainNorm(ch, v)}
          />
        </div>

        <!-- Row 2: dB readout -->
        <div class="gain-readout">{Math.round(gainDbFor(ch))} dB</div>

        <!-- Row 3: 48V + PAD -->
        <div class="btn-row">
          <ToggleButton label="48V" color="red" warn={RELAY_WARN}
            active={v48For(ch)} onclick={(v) => setPreamp(ch, "48V", v)} />
          <ToggleButton label="PAD" color="amber" warn={RELAY_WARN}
            active={padFor(ch)} onclick={(v) => setPreamp(ch, "Pad", v)} />
        </div>

        <!-- Row 4: Phase + Low Cut -->
        <div class="btn-row">
          <ToggleButton label="Ø" color="blue"
            active={phaseFor(ch)} onclick={(v) => setPreamp(ch, "Phase", v)} />
          <ToggleButton filter color="green"
            active={lowCutFor(ch)} onclick={(v) => setPreamp(ch, "LowCut", v)} />
        </div>
      </div>
    {/each}
  </div>
</div>

<style>
  .preamp-section { display: flex; flex-direction: column; gap: var(--sp-xs); }
  .preamp-grid { display: flex; gap: 2px; }
  .preamp-channel {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: var(--sp-sm);
    width: 130px;
    padding: var(--sp-md);
    background: var(--bg-surface);
    border-radius: var(--radius-md);
    border: 1px solid var(--bezel-dark);
  }
  .top-row {
    display: flex;
    align-items: center;
    gap: var(--sp-sm);
    width: 100%;
    justify-content: center;
  }
  .input-buttons { display: flex; flex-direction: column; gap: var(--sp-xs); }

  .gain-readout {
    background: var(--bg-recessed);
    color: var(--text-value);
    font-family: var(--font-family);
    font-size: var(--font-value);
    font-weight: 600;
    font-variant-numeric: tabular-nums;
    text-align: center;
    padding: 3px 0;
    border-radius: var(--radius-xs);
    border: 1px solid var(--bezel-dark);
    width: 100%;
  }
  .btn-row { display: flex; gap: var(--sp-xs); width: 100%; }
  .btn-row :global(.toggle) { flex: 1; width: auto; }
</style>
