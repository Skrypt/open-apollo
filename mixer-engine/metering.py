"""Software audio metering via ALSA PCM capture.

Reads PCM samples from the ALSA capture device and computes per-channel
peak amplitudes, converting to dBFS.  Replaces the non-functional hardware
readback meter registers (rb_data[8]-[17] are static 0xf0000000).

The real UA Mixer Engine on macOS computes meters in its CMxMeter class
from PCM sample buffers in the same way.

Usage:
    meter = AlsaMeter(device='hw:2,0', capture_channels=22)
    meter.start()
    level, peak, clip = meter.get_input_meter(0)  # channel 0
    meter.stop()

If the ALSA device is unavailable (--no-hardware, pyalsaaudio not
installed, or wrong device), use NullMeter which returns silence (-77 dB)
for all channels.
"""

import array
import glob
import json
import logging
import math
import os
import re
import subprocess
import threading
import time

log = logging.getLogger("ua-metering")

SILENCE_DB = -77.0   # UA Mixer Engine silence floor
PEAK_HOLD_SEC = 2.0  # seconds to hold peak before decay
PEAK_DECAY_DB_SEC = 20.0  # dB/sec decay after hold expires
CLIP_HOLD_SEC = 2.0  # seconds to hold clip indicator
S32_MAX = 2147483647  # 2^31 - 1
OUTPUT_METER_CHANNELS = 2  # monitor L/R

# PIPEWIRE_NODE / PIPEWIRE_PROPS are process-global and read at PCM open, so
# concurrent opens would race over which node a stream actually attaches to.
_MONITOR_OPEN_LOCK = threading.Lock()


def find_alsa_card_number():
    """Card number of the ua_apollo device, or None."""
    try:
        with open('/proc/asound/cards') as f:
            for line in f:
                # Format: " 2 [ua_apollo    ]: ua_apollo - Apollo x4"
                if 'ua_apollo' in line:
                    parts = line.strip().split()
                    if parts:
                        try:
                            return int(parts[0])
                        except ValueError:
                            pass
    except (FileNotFoundError, PermissionError):
        pass
    return None


def find_alsa_device():
    """Auto-detect the UA Apollo ALSA capture device (hw:N,0), or None."""
    card = find_alsa_card_number()
    return None if card is None else f'hw:{card},0'


def find_pipewire_playback():
    """PipeWire sink to meter for output levels, or None.

    Captured with stream.capture.sink=true to read the sink's monitor, which is
    the only way to meter output: the ALSA capture stream carries physical
    inputs only, and host playback reaches the monitor bus inside the DSP.

    Prefers the monitor loopback sink over the raw device sink. Measured on an
    x8p with the same audio playing: apollo_monitor read -31.3 dBFS while
    alsa_output...pro-output-0 read -64.7 dBFS, i.e. the loopback attenuates
    ~33 dB on its way to the device, so metering the device sink shows a meter
    pinned near silence while the user hears normal levels.
    """
    monitor_sink = None
    apollo_sink = None
    device_sink = None
    try:
        out = subprocess.run(['pw-dump'], capture_output=True, text=True,
                             timeout=5).stdout
        for obj in json.loads(out):
            props = (obj.get('info') or {}).get('props') or {}
            if props.get('media.class') != 'Audio/Sink':
                continue
            name = props.get('node.name', '')
            if name.startswith('apollo_monitor'):
                monitor_sink = monitor_sink or name
            elif name.startswith('apollo_'):
                apollo_sink = apollo_sink or name
            elif name.startswith('alsa_output.') and 'pro-output' in name:
                device_sink = device_sink or name
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return monitor_sink or apollo_sink or device_sink


def find_pipewire_capture():
    """Find the Apollo's PipeWire capture node name, if PipeWire owns the card.

    The driver exposes a SINGLE capture substream (subdevices_count: 1), so once
    PipeWire opens it, hw:N,0 is unavailable to anyone else -- metering used to
    die with "Device or resource busy". Capturing through PipeWire's own ALSA
    plugin (device 'pipewire', from the pipewire-alsa package) shares the stream
    instead of competing for it.

    Returns the node name to put in PIPEWIRE_NODE, or None when the ALSA device
    looks free (no PipeWire, or nothing holding it).
    """
    card = find_alsa_card_number()
    if card is None:
        return None

    # Is the Apollo's capture substream already owned by someone?
    busy = False
    for status in glob.glob(f'/proc/asound/card{card}/pcm*c/sub*/status'):
        try:
            with open(status) as f:
                if 'owner_pid' in f.read():
                    busy = True
                    break
        except OSError:
            continue
    if not busy:
        return None

    # PipeWire node for the multichannel capture side of the Apollo.
    try:
        out = subprocess.run(['pw-dump'], capture_output=True, text=True,
                             timeout=5).stdout
        for obj in json.loads(out):
            props = (obj.get('info') or {}).get('props') or {}
            name = props.get('node.name', '')
            if (props.get('media.class') == 'Audio/Source'
                    and name.startswith('alsa_input.')
                    and 'pro-input' in name):
                return name
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return None


class AlsaMeter:
    """Software audio metering from ALSA PCM capture.

    Runs a background thread that continuously reads from the ALSA capture
    device, computing per-channel peak levels in dBFS.  Thread-safe access
    via get_input_meter() and get_output_meter().

    Apollo x4 capture provides 22 channels (hardware inputs).
    Playback metering (24 channels) is not yet supported — output meters
    return silence.  Future: tap PipeWire monitor source or add a driver
    ioctl for playback DMA buffer peek.
    """

    def __init__(self, device=None, capture_channels=22,
                 rate=48000, period_frames=480):
        self._device = device or find_alsa_device()
        self._capture_ch = capture_channels
        self._rate = rate
        self._period_frames = period_frames

        # Per-channel state (capture inputs)
        self._levels = [SILENCE_DB] * capture_channels
        self._peaks = [SILENCE_DB] * capture_channels
        self._peak_times = [0.0] * capture_channels
        self._clips = [False] * capture_channels
        self._clip_times = [0.0] * capture_channels

        # Output (playback) metering. Read from the PipeWire sink monitor of the
        # Apollo's playback node, since the capture stream carries only physical
        # inputs — host playback reaches the monitor bus inside the DSP and is
        # invisible to capture. Channels 0/1 of that node are the pair the DSP
        # mixes to the monitor output.
        self._out_ch = OUTPUT_METER_CHANNELS
        self._out_levels = [SILENCE_DB] * self._out_ch
        self._out_peaks = [SILENCE_DB] * self._out_ch
        self._out_peak_times = [0.0] * self._out_ch
        self._out_clips = [False] * self._out_ch
        self._out_clip_times = [0.0] * self._out_ch
        self._out_thread = None
        self._out_available = False

        self._lock = threading.Lock()
        self._running = False
        self._thread = None
        self._available = False

    @property
    def available(self):
        """True if ALSA device opened successfully."""
        return self._available

    def start(self):
        """Start the background capture-and-meter thread."""
        if not self._device:
            log.warning("No ALSA device specified or detected — "
                        "meters will show silence")
            return
        self._running = True
        self._thread = threading.Thread(
            target=self._capture_loop, daemon=True, name="alsa-meter")
        self._thread.start()

        # Output metering runs in its own stream. Started after the input one
        # because both configure their PipeWire target through process-wide
        # environment variables, which are only read when the PCM is opened.
        self._thread.join(0.5)
        self._out_thread = threading.Thread(
            target=self._output_loop, daemon=True, name="alsa-meter-out")
        self._out_thread.start()

    def stop(self):
        """Stop the background capture threads."""
        self._running = False
        for t in (self._thread, self._out_thread):
            if t:
                t.join(timeout=2.0)
        self._thread = None
        self._out_thread = None

    def get_input_meter(self, channel):
        """Get meter values for an input (capture) channel.

        Args:
            channel: 0-based channel index (0..capture_channels-1)

        Returns:
            (level_db, peak_hold_db, clip) — dBFS floats + clip bool
        """
        if channel < 0 or channel >= self._capture_ch:
            return (SILENCE_DB, SILENCE_DB, False)

        now = time.monotonic()
        with self._lock:
            level = self._levels[channel]

            # Peak hold with decay
            peak = self._peaks[channel]
            elapsed = now - self._peak_times[channel]
            if elapsed > PEAK_HOLD_SEC:
                decay = PEAK_DECAY_DB_SEC * (elapsed - PEAK_HOLD_SEC)
                peak = max(level, peak - decay)
                if peak <= SILENCE_DB:
                    peak = SILENCE_DB

            # Clip hold
            clip = self._clips[channel]
            if clip and now - self._clip_times[channel] > CLIP_HOLD_SEC:
                clip = False

        return (level, peak, clip)

    def get_output_meter(self, channel):
        """Get meter values for an output (playback) channel.

        Returns (level_db, peak_db, clipped). Sourced from the PipeWire sink
        monitor of the Apollo playback node, so it reflects what the host sends
        toward the monitor bus. It does NOT include signals the DSP mixes in
        downstream (e.g. a live mic routed to the monitor) — reading the true
        hardware monitor bus would need meter values the driver does not expose.
        """
        if channel < 0 or channel >= self._out_ch:
            return (SILENCE_DB, SILENCE_DB, False)
        with self._lock:
            return (self._out_levels[channel], self._out_peaks[channel],
                    self._out_clips[channel])

    def _capture_loop(self):
        """Background thread: open ALSA capture, read frames, compute peaks."""
        try:
            import alsaaudio
        except ImportError:
            log.error("pyalsaaudio not installed — meters disabled "
                      "(pip install pyalsaaudio)")
            return

        pcm = None
        device = self._device
        # The driver has one capture substream, so if PipeWire (or anything
        # else) holds it, hw:N,0 will fail with EBUSY. Route through PipeWire's
        # ALSA plugin instead, targeting the Apollo's own capture node, which
        # shares the stream rather than competing for it.
        node = find_pipewire_capture()
        if node:
            os.environ['PIPEWIRE_NODE'] = node
            device = 'pipewire'
            log.info("Capture device is busy — metering via PipeWire node %s",
                     node)
        try:
            pcm = alsaaudio.PCM(
                type=alsaaudio.PCM_CAPTURE,
                mode=alsaaudio.PCM_NONBLOCK,
                device=device,
                channels=self._capture_ch,
                rate=self._rate,
                format=alsaaudio.PCM_FORMAT_S32_LE,
                periodsize=self._period_frames)
            self._available = True
            log.info("ALSA metering started: device=%s ch=%d rate=%d "
                     "period=%d",
                     device, self._capture_ch, self._rate,
                     self._period_frames)
        except Exception as e:
            log.error("Failed to open ALSA capture %s: %s",
                      self._device, e)
            return

        overrun_count = 0
        while self._running:
            try:
                length, data = pcm.read()
            except Exception as e:
                log.error("ALSA read error: %s", e)
                time.sleep(0.1)
                continue

            if length > 0:
                self._process_capture(data, length)
            elif length == -32:  # -EPIPE (buffer overrun)
                overrun_count += 1
                if overrun_count % 100 == 1:
                    log.debug("ALSA capture overrun (count=%d)", overrun_count)
            else:
                # No data ready (non-blocking), sleep briefly
                time.sleep(0.002)

        pcm.close()
        log.info("ALSA metering stopped")

    def _output_loop(self):
        """Background thread: meter the playback sink's monitor (output meters)."""
        try:
            import alsaaudio
        except ImportError:
            return  # already reported by the input loop

        node = find_pipewire_playback()
        if not node:
            log.info("No PipeWire playback node found — output meters disabled")
            return

        # Both settings are read when the PCM is opened; the input stream has
        # already opened by now (start() joins briefly before spawning this).
        os.environ['PIPEWIRE_NODE'] = node
        os.environ['PIPEWIRE_PROPS'] = '{ stream.capture.sink=true }'
        pcm = None
        try:
            # Ask for L/R only: the monitor loopback is stereo while the device
            # sink is 26-channel, and PipeWire converts either to two channels.
            pcm = alsaaudio.PCM(
                type=alsaaudio.PCM_CAPTURE,
                mode=alsaaudio.PCM_NONBLOCK,
                device='pipewire',
                channels=self._out_ch,
                rate=self._rate,
                format=alsaaudio.PCM_FORMAT_S32_LE,
                periodsize=self._period_frames)
            self._out_available = True
            log.info("Output metering started: sink monitor of %s (%d ch → L/R)",
                     node, self._out_ch)
        except Exception as e:
            log.error("Failed to open output metering on %s: %s", node, e)
            return
        finally:
            os.environ.pop('PIPEWIRE_PROPS', None)

        while self._running:
            try:
                length, data = pcm.read()
            except Exception as e:
                log.error("Output meter read error: %s", e)
                time.sleep(0.1)
                continue
            if length > 0:
                self._process_output(data, length)
            elif length != -32:
                time.sleep(0.002)

        pcm.close()
        log.info("Output metering stopped")

    def _process_output(self, data, frames):
        """Peak-meter the stereo monitor stream (L/R)."""
        ch = self._out_ch
        expected = frames * ch * 4
        if len(data) < expected:
            return
        samples = array.array('i')
        samples.frombytes(data[:expected])
        now = time.monotonic()

        with self._lock:
            for c in range(self._out_ch):
                chan = samples[c::ch]
                if not chan:
                    continue
                peak = max(max(chan), -min(chan))
                level = SILENCE_DB
                if peak > 0:
                    level = max(SILENCE_DB,
                                20.0 * math.log10(peak / float(S32_MAX)))
                self._out_levels[c] = level
                if level >= self._out_peaks[c]:
                    self._out_peaks[c] = level
                    self._out_peak_times[c] = now
                elif now - self._out_peak_times[c] > PEAK_HOLD_SEC:
                    decayed = self._out_peaks[c] - PEAK_DECAY_DB_SEC * (
                        now - self._out_peak_times[c] - PEAK_HOLD_SEC)
                    self._out_peaks[c] = max(level, decayed, SILENCE_DB)
                if peak >= S32_MAX - 1:
                    self._out_clips[c] = True
                    self._out_clip_times[c] = now
                elif now - self._out_clip_times[c] > CLIP_HOLD_SEC:
                    self._out_clips[c] = False

    def _process_capture(self, data, frames):
        """Compute per-channel peak from interleaved S32_LE PCM data."""
        ch = self._capture_ch
        expected_bytes = frames * ch * 4
        if len(data) < expected_bytes:
            return

        # Parse interleaved S32_LE samples
        samples = array.array('i')  # signed 32-bit
        samples.frombytes(data[:expected_bytes])

        now = time.monotonic()

        # Per-channel peak via fast slice + min/max (C-level operations)
        with self._lock:
            for c in range(ch):
                channel_data = samples[c::ch]
                if not channel_data:
                    continue
                peak_pos = max(channel_data)
                peak_neg = min(channel_data)
                peak_abs = max(peak_pos, -peak_neg)

                # Convert to dBFS
                if peak_abs > 0:
                    linear = peak_abs / S32_MAX
                    db = max(SILENCE_DB, 20.0 * math.log10(linear))
                else:
                    db = SILENCE_DB

                self._levels[c] = db

                # Clip detection (within 0.1 dB of 0 dBFS)
                if db >= -0.1:
                    self._clips[c] = True
                    self._clip_times[c] = now

                # Peak hold: new peak resets hold timer
                if db > self._peaks[c]:
                    self._peaks[c] = db
                    self._peak_times[c] = now
                elif (now - self._peak_times[c] >
                      PEAK_HOLD_SEC + 5.0):
                    # After hold + 5s grace, snap to current level
                    self._peaks[c] = db
                    self._peak_times[c] = now


def find_pipewire_virtual_sinks():
    """Map virtual channel pair index -> sink node name.

    {0: 'apollo_virtual_12', 1: 'apollo_virtual_34', ...} for whichever
    apollo_virtual_NM sinks exist. Created by configs/pipewire/setup-apollo-io.sh.
    """
    sinks = {}
    try:
        out = subprocess.run(['pw-dump'], capture_output=True, text=True,
                             timeout=5).stdout
        for obj in json.loads(out):
            props = (obj.get('info') or {}).get('props') or {}
            if props.get('media.class') != 'Audio/Sink':
                continue
            m = re.match(r'^apollo_virtual_(\d)(\d)$',
                         props.get('node.name', ''))
            if m:
                # "12" -> VIRTUAL 1 and 2 -> pair 0; "34" -> pair 1; ...
                sinks[(int(m.group(1)) - 1) // 2] = props['node.name']
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return sinks


class MonitorMeter:
    """Peak metering from PipeWire sink monitors, one stream per sink.

    Virtual channels are fed by the host on the playback side and never come
    back on the ALSA capture stream -- verified with a tone on playback
    AUX18/19, which left capture VIRTUAL 1/2 reading silence, because looping
    them back is the DSP mixer's job and its programs are still x4-native.
    macOS does not read them back either; UA computes virtual meters in
    software in CMxMeter. This does the same thing.

    Loopback sinks only. An ALSA device sink exposes a monitor that stays
    silent -- measured on pro-output-0, all 32 channels zero while the sink
    was RUNNING -- whereas apollo_virtual_12.monitor carried the same tone at
    -11.2 dBFS.
    """

    def __init__(self, rate=48000, period_frames=480, channels=2):
        self._rate = rate
        self._period_frames = period_frames
        self._ch = channels
        self._sinks = {}          # key -> node name
        self._state = {}          # key -> dict of per-channel meter state
        self._threads = []
        self._running = False
        self._lock = threading.Lock()

    def add_sink(self, key, node_name):
        self._sinks[key] = node_name
        self._state[key] = {
            'levels': [SILENCE_DB] * self._ch,
            'peaks': [SILENCE_DB] * self._ch,
            'peak_times': [0.0] * self._ch,
            'clips': [False] * self._ch,
            'clip_times': [0.0] * self._ch,
        }

    @property
    def available(self):
        return bool(self._sinks)

    def start(self):
        if not self._sinks:
            return
        self._running = True
        for key, node in self._sinks.items():
            t = threading.Thread(target=self._loop, args=(key, node),
                                 daemon=True, name="mon-meter-%s" % key)
            t.start()
            self._threads.append(t)

    def stop(self):
        self._running = False
        for t in self._threads:
            t.join(timeout=1.0)
        self._threads = []

    def get_meter(self, key, ch):
        st = self._state.get(key)
        if st is None or ch < 0 or ch >= self._ch:
            return (SILENCE_DB, SILENCE_DB, False)
        with self._lock:
            return (st['levels'][ch], st['peaks'][ch], st['clips'][ch])

    def _loop(self, key, node):
        try:
            import alsaaudio
        except ImportError:
            return

        # PIPEWIRE_NODE/PIPEWIRE_PROPS are process-global and are only read
        # when the PCM is opened, so opens must not overlap -- serialise them
        # and clear the props again immediately.
        with _MONITOR_OPEN_LOCK:
            os.environ['PIPEWIRE_NODE'] = node
            os.environ['PIPEWIRE_PROPS'] = '{ stream.capture.sink=true }'
            try:
                pcm = alsaaudio.PCM(
                    type=alsaaudio.PCM_CAPTURE,
                    mode=alsaaudio.PCM_NONBLOCK,
                    device='pipewire',
                    channels=self._ch,
                    rate=self._rate,
                    format=alsaaudio.PCM_FORMAT_S32_LE,
                    periodsize=self._period_frames)
            except Exception as e:
                log.error("Monitor metering: failed to open %s: %s", node, e)
                return
            finally:
                os.environ.pop('PIPEWIRE_PROPS', None)
                os.environ.pop('PIPEWIRE_NODE', None)

        log.info("Monitor metering started: %s (key=%s, %d ch)",
                 node, key, self._ch)
        while self._running:
            try:
                length, data = pcm.read()
            except Exception as e:
                log.error("Monitor meter read error on %s: %s", node, e)
                time.sleep(0.1)
                continue
            if length > 0:
                self._process(key, data, length)
            elif length != -32:
                time.sleep(0.002)
        pcm.close()
        log.info("Monitor metering stopped: %s", node)

    def _process(self, key, data, frames):
        ch = self._ch
        expected = frames * ch * 4
        if len(data) < expected:
            return
        samples = array.array('i')
        samples.frombytes(data[:expected])
        now = time.monotonic()
        st = self._state[key]

        with self._lock:
            for c in range(ch):
                chan = samples[c::ch]
                if not chan:
                    continue
                peak = max(max(chan), -min(chan))
                level = SILENCE_DB
                if peak > 0:
                    level = max(SILENCE_DB,
                                20.0 * math.log10(peak / float(S32_MAX)))
                st['levels'][c] = level
                if level >= st['peaks'][c]:
                    st['peaks'][c] = level
                    st['peak_times'][c] = now
                elif now - st['peak_times'][c] > PEAK_HOLD_SEC:
                    decayed = st['peaks'][c] - PEAK_DECAY_DB_SEC * (
                        now - st['peak_times'][c] - PEAK_HOLD_SEC)
                    st['peaks'][c] = max(level, decayed, SILENCE_DB)
                if peak >= S32_MAX - 1:
                    st['clips'][c] = True
                    st['clip_times'][c] = now
                elif now - st['clip_times'][c] > CLIP_HOLD_SEC:
                    st['clips'][c] = False


class NullMeter:
    """Stub meter returning silence for all channels.

    Used when --no-hardware or ALSA is unavailable.
    """

    @property
    def available(self):
        return False

    def start(self):
        pass

    def stop(self):
        pass

    def get_input_meter(self, channel):
        return (SILENCE_DB, SILENCE_DB, False)

    def get_output_meter(self, channel):
        return (SILENCE_DB, SILENCE_DB, False)
