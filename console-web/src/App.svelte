<!--
  Apollo Console — Mixer Layout
  Preamp section on top (analog channels only),
  channel strips (analog + S/PDIF + virtual) + monitor section below.
-->
<script>
  import { onMount } from "svelte";
  import PreampSection from "./lib/PreampSection.svelte";
  import ChannelStrip from "./lib/ChannelStrip.svelte";
  import MonitorSection from "./lib/MonitorSection.svelte";
  import StatusBar from "./lib/StatusBar.svelte";
  import SettingsPage from "./lib/SettingsPage.svelte";

  let showSettings = $state(false);
  // AUX/CUE sends are hidden by default — same as UA Console's CUES section —
  // so the default layout stays compact on devices with many channels.
  let showSends = $state(false);
  import { connectToDaemon, retryConnection, getConnectionState, getDeviceInfo, getValue } from "./lib/device-store.svelte.js";

  let connState = $derived(getConnectionState());
  let device = $derived(getDeviceInfo());

  // Strips are built from the device's own reported layout — never fixed
  // indices. An x4 has 4 analog inputs with virtuals at 14-21; an x8p has 8
  // with virtuals at 18-25, so a hardcoded index silently drives the wrong
  // hardware channel. See getChannelLayout() in device-store.
  let layout = $derived(device.layout ?? null);

  let analogStrips = $derived(
    (layout?.analog ?? []).map((ch, n) => ({ ch, name: `AN ${n + 1}` }))
  );

  let spdifStrip = $derived(
    layout?.spdif?.length ? { ch: layout.spdif[0], name: "S/PDIF" } : null
  );

  // One stereo strip per virtual pair the device advertises (4 pairs on both
  // current models). ChannelStrip derives its right channel as ch+1, so only
  // pair up indices that are actually adjacent.
  let virtualStrips = $derived.by(() => {
    const v = layout?.virtual ?? [];
    const pairs = [];
    for (let n = 0; n + 1 < v.length; n += 2) {
      if (v[n + 1] !== v[n] + 1) continue;
      pairs.push({ ch: v[n], name: `VIRT ${n + 1}-${n + 2}` });
    }
    return pairs;
  });

  // Connection settings — env default, localStorage overrides, UI inputs override those.
  // VITE_WS_URL format: ws://host:port  (e.g. ws://192.168.1.3:4721)
  function _parseDefault() {
    const envUrl = import.meta.env.VITE_WS_URL;
    if (envUrl) {
      try {
        const u = new URL(envUrl);
        return { host: u.hostname, port: Number(u.port) || 4721 };
      } catch {}
    }
    return { host: "localhost", port: 4721 };
  }
  const _defaults = _parseDefault();
  const _stored = (() => {
    try { return JSON.parse(localStorage.getItem("apollo.wsTarget") || "null"); } catch { return null; }
  })();

  let host = $state(_stored?.host ?? _defaults.host);
  let port = $state(_stored?.port ?? _defaults.port);

  function doConnect() {
    try { localStorage.setItem("apollo.wsTarget", JSON.stringify({ host, port })); } catch {}
    connectToDaemon(host, port);
  }

  // Simulated meter levels (fallback when not connected)
  let meters = $state([0.6, 0.45, 0.3, 0.2, 0.35, 0.5, 0.4, 0.25]);
  let peaks  = $state([0.7, 0.55, 0.4, 0.25, 0.45, 0.6, 0.5, 0.3]);

  onMount(() => {
    const interval = setInterval(() => {
      // Only simulate when not connected to real daemon
      if (connState === "connected") return;
      for (let i = 0; i < 8; i++) {
        meters[i] = Math.max(0, Math.min(1,
          meters[i] + (Math.random() - 0.52) * 0.12
        ));
        if (meters[i] > peaks[i]) peaks[i] = meters[i];
        else peaks[i] = Math.max(meters[i], peaks[i] - 0.004);
      }
    }, 50);
    return () => clearInterval(interval);
  });
</script>

<div class="mixer">
  <!-- ── Connection bar ──────────────────────────────────── -->
  <div class="conn-bar">
    <div class="conn-status">
      <span class="status-dot"
            class:connected={connState === "connected" && device.online}
            class:offline={connState === "connected" && !device.online}
            class:connecting={connState === "connecting"}></span>
      <span class="status-text" class:offline={connState === "connected" && !device.online}>
        {#if connState === "connected" && !device.online}
          {device.name} — powered off
        {:else if connState === "connected"}
          {device.name}
        {:else if connState === "connecting"}
          Connecting…
        {:else if connState === "reconnecting"}
          Reconnecting…
        {:else if connState === "failed"}
          Connection failed
        {:else}
          Disconnected
        {/if}
      </span>
    </div>
    {#if device.sends?.length}
      <button class="settings-btn" class:active={showSends}
              onclick={() => showSends = !showSends}
              title="Show AUX/CUE sends on each channel">SENDS</button>
    {/if}
    <button class="settings-btn" onclick={() => showSettings = true} title="Settings">SETTINGS</button>
    {#if connState === "disconnected" || connState === "failed"}
      <div class="conn-form">
        <input type="text" bind:value={host} placeholder="Host" class="conn-input" />
        <input type="number" bind:value={port} class="conn-input port" />
        <button class="conn-btn" onclick={doConnect}>Connect</button>
        {#if connState === "failed"}
          <button class="conn-btn" onclick={retryConnection}>Retry</button>
        {/if}
      </div>
    {/if}
  </div>

  <!-- ── Top: Preamp Section (analog channels only) ──────── -->
  <div class="preamp-row" class:hw-offline={connState === "connected" && !device.online}>
    <PreampSection />
    <!-- Empty spacer for non-preamp channels -->
    <div class="preamp-spacer"></div>
  </div>

  <!-- ── Bottom: Channel Strips (scrollable) + Monitor (fixed right) ── -->
  <div class="mixer-bottom" class:hw-offline={connState === "connected" && !device.online}>
    <!-- Scrollable channel area -->
    <div class="channels-scroll">
      {#if analogStrips.length}
        <div class="strip-group">
          <div class="group-label">ANALOG</div>
          <div class="strips">
            {#each analogStrips as s, n (s.ch)}
              <ChannelStrip name={s.name} ch={s.ch} {showSends}
                            level={meters[n % meters.length]} peak={peaks[n % peaks.length]} />
            {/each}
          </div>
        </div>
      {/if}

      {#if spdifStrip}
        <div class="strip-group">
          <div class="group-label">S/PDIF</div>
          <div class="strips">
            <ChannelStrip name={spdifStrip.name} ch={spdifStrip.ch} stereo {showSends}
                          level={meters[4]} peak={peaks[4]} />
          </div>
        </div>
      {/if}

      {#if virtualStrips.length}
        <div class="strip-group">
          <div class="group-label">VIRTUAL</div>
          <div class="strips">
            {#each virtualStrips as s, n (s.ch)}
              <ChannelStrip name={s.name} ch={s.ch} stereo {showSends}
                            level={meters[(5 + n) % meters.length]}
                            peak={peaks[(5 + n) % peaks.length]} />
            {/each}
          </div>
        </div>
      {/if}

      <!-- No AUX strips here: AUX 1/2 are per-input sends
           (/devices/0/inputs/<i>/sends/0|1, ID aux1/aux2), not input channels.
           They are exposed per channel via the SENDS toggle above, alongside
           the CUE sends the device reports. -->
    </div>

    <!-- Monitor: fixed right, outside scroll -->
    <div class="monitor-fixed">
      <MonitorSection />
    </div>
  </div>
</div>

<!-- Status bar (fixed bottom) -->
<StatusBar />

<!-- Settings modal -->
{#if showSettings}
  <SettingsPage onclose={() => showSettings = false} />
{/if}

<style>
  .mixer {
    display: flex;
    flex-direction: column;
    gap: var(--sp-sm);
    padding: var(--sp-xl);
    padding-bottom: 56px; /* room for fixed status bar */
  }

  /* ── Connection bar ──────────────────────────────────────── */
  .conn-bar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    padding: var(--sp-sm) var(--sp-md);
    background: var(--bg-surface);
    border-radius: var(--radius-md);
    border: 1px solid var(--bezel-dark);
  }
  .conn-status {
    display: flex;
    align-items: center;
    gap: var(--sp-sm);
  }
  .status-dot {
    width: 8px;
    height: 8px;
    border-radius: 50%;
    background: var(--red);
  }
  .status-dot.connecting {
    background: var(--amber);
    animation: pulse 1s infinite;
  }
  .status-dot.connected {
    background: var(--green);
    box-shadow: 0 0 4px var(--green-glow);
  }
  /* Websocket up but the Apollo itself is gone. Distinct from both
     "connected" and "disconnected": the console is talking to the daemon
     fine, there is just no hardware behind it. */
  .status-dot.offline {
    background: var(--amber);
    box-shadow: none;
  }
  .status-text.offline {
    color: var(--amber);
  }
  /* With the Apollo powered off, every control here writes to a device that
     answers ENODEV and every meter is stale. Make that unmistakable rather
     than leaving a fully live-looking console the user will try to operate. */
  .hw-offline {
    opacity: 0.4;
    filter: grayscale(0.8);
    pointer-events: none;
    user-select: none;
  }
  @keyframes pulse {
    0%, 100% { opacity: 1; }
    50% { opacity: 0.4; }
  }
  .status-text {
    color: var(--text-secondary);
    font-family: var(--font-family);
    font-size: var(--font-value);
    font-weight: 600;
  }
  .conn-form {
    display: flex;
    gap: var(--sp-xs);
    align-items: center;
  }
  .conn-input {
    background: var(--bg-recessed);
    border: 1px solid var(--bezel-dark);
    border-radius: var(--radius-xs);
    color: var(--text-value);
    font-family: var(--font-family);
    font-size: var(--font-label);
    padding: 4px 8px;
    width: 120px;
    outline: none;
  }
  .conn-input.port {
    width: 50px;
  }
  .conn-input:focus {
    border-color: var(--text-dimmed);
  }
  .conn-btn {
    background: var(--bg-elevated);
    border: 1px solid var(--bezel-dark);
    border-radius: var(--radius-xs);
    color: var(--text-value);
    font-family: var(--font-family);
    font-size: var(--font-label);
    font-weight: 600;
    padding: 4px 12px;
    cursor: pointer;
  }
  .conn-btn:hover {
    background: var(--bezel-light);
  }
  .settings-btn {
    background: var(--bg-elevated);
    border: 1px solid var(--bezel-dark);
    border-radius: var(--radius-xs);
    color: var(--text-secondary);
    font-family: var(--font-family);
    font-size: var(--font-tiny);
    font-weight: 700;
    letter-spacing: 1px;
    cursor: pointer;
    padding: 4px 12px;
  }
  .settings-btn.active {
    border-color: var(--amber);
    color: var(--amber);
  }
  .settings-btn:hover {
    color: var(--text-value);
    background: var(--bezel-light);
  }

  /* ── Preamp row aligns with analog strips only ──────────── */
  .preamp-row {
    display: flex;
    gap: var(--sp-lg);
  }
  .preamp-spacer {
    flex: 1;
  }

  /* ── Bottom section: channels + monitor ────────────────── */
  .mixer-bottom {
    display: flex;
    gap: 0;
    align-items: flex-end;
    flex: 1;
    min-height: 0;
  }

  /* Scrollable channel area */
  .channels-scroll {
    display: flex;
    gap: var(--sp-lg);
    align-items: flex-end;
    overflow-x: auto;
    overflow-y: hidden;
    flex: 1;
    padding-right: var(--sp-md);
    /* Hide scrollbar but keep scroll functionality */
    scrollbar-width: thin;
    scrollbar-color: var(--bezel-light) transparent;
  }
  .channels-scroll::-webkit-scrollbar {
    height: 6px;
  }
  .channels-scroll::-webkit-scrollbar-track {
    background: transparent;
  }
  .channels-scroll::-webkit-scrollbar-thumb {
    background: var(--bezel-light);
    border-radius: 3px;
  }

  /* Monitor: fixed right, not scrollable */
  .monitor-fixed {
    flex-shrink: 0;
    padding-left: var(--sp-md);
    border-left: 1px solid var(--bezel-dark);
  }

  /* ── Strip groups ────────────────────────────────────────── */
  .strip-group {
    display: flex;
    flex-direction: column;
    gap: var(--sp-xs);
    flex-shrink: 0;
  }

  .group-label {
    color: var(--text-dimmed);
    font-family: var(--font-family);
    font-size: var(--font-tiny);
    font-weight: 700;
    letter-spacing: 2px;
    padding-left: var(--sp-xs);
  }

  .strips {
    display: flex;
    gap: 2px;
  }

</style>
