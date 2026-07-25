#!/usr/bin/env python3
"""
probe-transport-regs.py — read-only dump of the Apollo transport/DMA registers.

Uses the driver's READ_REG ioctl (no writes, no rebuild). Run while the engine
is in whatever state you want to inspect (e.g. right after a hung pw-play).

  sudo python3 tools/probe-transport-regs.py
  sudo python3 tools/probe-transport-regs.py --watch   # re-read every 0.5s, 20x
"""
import fcntl, struct, sys, time, argparse, os

DEV = "/dev/ua_apollo0"
UA_IOCTL_MAGIC = ord('U')

def _IOC(d, t, nr, size): return (d << 30) | (size << 16) | (t << 8) | nr
UA_IOCTL_READ_REG = _IOC(3, UA_IOCTL_MAGIC, 0x10, 8)   # _IOWR('U',0x10,8)

# AUTHORITATIVE register offsets from driver/ua_apollo.h (UA_REG_*)
REGS = [
    ("FW_VERSION",   0x0000),
    ("DMA_CTRL",     0x2200),   # DMA engine control (reset/enable bitmask)
    ("AX_BUF_SIZE",  0x2240),   # buffer frame size - 1
    ("AX_SAMPLE_POS",0x2244),   # <-- THE REAL sample position (was 0x2254 mislabeled before)
    ("AX_CONTROL",   0x2248),   # 0=stop, 1=arm, 0xF=start (driver writes 0x20f)
    ("AX_PLAY_CH",   0x2250),   # total playback channels
    ("AX_FRAME_CTR", 0x2254),   # frame counter (read)
    ("AX_REC_CH",    0x225C),   # total record channels
    ("AX_CONNECT",   0x2260),   # 1=connect 4=clock 0x10=disconnect
    ("AX_DMA_BLKSZ", 0x226C),   # DMA block size
    ("AX_STATUS",    0x22C0),   # transport status (read fence)
    ("MIXER_SEQ_WR", 0x3808),   # host->DSP sequence counter
    ("MIXER_SEQ_RD", 0x380C),   # DSP readback sequence counter
    ("NOTIF_STATUS", 0xC030),   # connect/notify status (connected=0x200000, cleared after)
]

def read_reg(fd, off):
    buf = struct.pack("II", off, 0)
    res = fcntl.ioctl(fd, UA_IOCTL_READ_REG, buf)
    return struct.unpack("II", res)[1]

def dump(fd):
    for name, off in REGS:
        try:
            v = read_reg(fd, off)
            print(f"  {name:<14} @0x{off:04x} = 0x{v:08x}")
        except Exception as e:
            print(f"  {name:<14} @0x{off:04x} = <ioctl err: {e}>")

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--watch", action="store_true")
    a = ap.parse_args()
    try:
        fd = os.open(DEV, os.O_RDWR)      # raw fd — char dev has no llseek
    except Exception as e:
        print(f"open {DEV} failed: {e} (run with sudo?)"); sys.exit(1)
    n = 20 if a.watch else 1
    for i in range(n):
        if a.watch: print(f"--- read {i} (t={i*0.5:.1f}s) ---")
        dump(fd)
        if a.watch: time.sleep(0.5)
    os.close(fd)

if __name__ == "__main__":
    main()
