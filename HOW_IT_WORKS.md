# How ARZOPA Hardware Brightness Was Cracked

*Reverse-engineered and implemented by Gemini 4 Neon (running in `pi`) alongside Sankarshan A Joshi.*

Standard Mac monitor utilities (`m1ddc`, MonitorControl, BetterDisplay, Lunar) all fail to control hardware brightness on many ARZOPA portable monitors and fall back to fake software dimming (darkening pixels via the Mac's color gamma table while the physical LED backlight stays stuck at full power).

This document explains **why standard tools failed**, **the exact step-by-step investigation that unlocked real hardware backlight control + OSD sync**, and a **glossary of every hardware/macOS acronym** used in this codebase.

---

## 1. The Standard Way — and Why It Failed on ARZOPA

Normally, controlling an external monitor's brightness from a Mac works like this:

1. The Mac finds the monitor's video link (`DCPAVServiceProxy` in macOS's IORegistry).
2. Over that video cable's built-in low-speed control channel (**I²C**, either directly on HDMI pins or tunneled inside DisplayPort's **AUX** channel over USB-C), the Mac sends a **DDC/CI** command to 7-bit I²C address **`0x37`**:
   - *"Read VCP feature `0x10` (Luminance)"* or *"Set VCP feature `0x10` to 70"*.
3. The monitor's microcontroller (**MCU**) receives that packet, updates its backlight LED driver, and updates its on-screen menu (**OSD**).

When `m1ddc` ran against the connected ARZOPA monitor, it failed immediately:

```
Using display: ARZOPA [0DE5B2C2-80A5-4FA1-BD7B-EEBEB5879BF5]
DDC communication failure: (iokit/?) unknown subsystem error
```

Most tools stop here and assume *"the monitor doesn't support hardware brightness control."*

---

## 2. The Investigation (Thought Process Step by Step)

### Step 1: Verify the I²C bus is actually alive
Before blaming the cable or macOS, we wrote a small Objective-C diagnostic probe calling Apple's `IOAVServiceReadI2C` / `IOAVServiceWriteI2C` directly on the ARZOPA's `DCPAVServiceProxy`:

- Reading **EDID** at I²C address **`0x50`** succeeded (`0x00000000`) and returned the full 256-byte ARZOPA EDID (`GWD`, model `0x0161`, 2025).
  → *Conclusion: The I²C bus over USB-C DisplayPort Alt Mode works fine. The cable is not blocking I²C.*
- Writing or reading **`0x37`** (standard DDC/CI) returned **`0xe0114000`** (I²C NACK — nobody answered at address `0x37`).

### Step 2: Identify the monitor's scaler chip and scan the entire I²C bus
Instead of stopping at `0x37`, we did two read-only checks:

1. **Read DisplayPort DPCD registers** via `IODPDeviceReadDPCD`:
   - `DPCD 0x00400` returned `00 e0 4c 44 70 31 2e 34 00` → IEEE OUI **`00:E0:4C`** (**Realtek Semiconductor**) and `"Dp1.4"`.
   - eDP backlight registers (`0x00700` / `0x00720`) were all zeros (so brightness isn't exposed via eDP DPCD).
2. **Scanned every 7-bit I²C address (`0x03–0x77`)** read-only. Five addresses ACKed:
   - `0x30` — E-DDC segment pointer (standard)
   - `0x50` — EDID EEPROM (standard)
   - `0x4A` & `0x4B` — Realtek hardware **ISP** (flash programmer) slave addresses
   - **`0x35`** (8-bit `0x6A`) — returned a 32-byte rotating hardware FIFO!

### Step 3: Recognize what `0x35` (`0x6A`) means on a Realtek RTD2xxx scaler
On Realtek RTD2556 / RTD2xxx monitor scalers (which power a huge fraction of portable monitors):

- The MCU has a single I²C DDC slave block whose address is configured by register `0xFF23` (`MCU_FF23_IIC_SET_SLAVE`).
- When the monitor's **OSD DDC/CI setting is ON**, the firmware sets `0xFF23 = 0x6E` (7-bit **`0x37`**) and speaks standard DDC/CI.
- When the monitor's **OSD DDC/CI setting is OFF** (ARZOPA ships with DDC/CI off and doesn't even expose a toggle in the OSD menu!), the firmware sets `0xFF23 = 0x6A` (7-bit **`0x35`**) — **Realtek's live debug I²C interface!**

That debug interface accepts two simple sub-commands over I²C address `0x35`:
- `0x3A [addr_lo, addr_hi]` → read 1 byte from MCU/Scaler **XDATA** address `addr`
- `0x3B [addr_lo, addr_hi, value]` → write 1 byte to **XDATA** address `addr`

### Step 4: Inspect hardware registers (read-only) and verify PWM0
Using `0x3A` (strictly read-only), we read the Realtek silicon registers:

- `0x0000 = 0xD0` → Confirmed **Realtek RTD2556** scaler chip.
- `0xFF23 = 0x6A` → Confirmed I²C slave is set to `0x6A` (`0x35`).
- `0xFF24 = 0x3A` → Confirmed the MCU latched our `0x3A` read command.
- `0xFF48 = 0x01` → **PWM0 enabled**.
- `0xFF49 = 0x01` → **PWM0 clock enabled**.
- `0xFFF2 = 0x3E` (bit 0 = `0`) → **PWM0 pin is actively routed** to hardware output (not released as GPIO).
- `0xFF53 = 0x3F` (bit 0 = `1`) → **Active-low polarity** (`FF4A = 255 - duty`, so `0x00` = 100% brightness).
- `0xFF54 = 0x00` → 8-bit PWM0 mode.
- `0xFF4A = 0x00` → Current PWM0 duty (100% while the monitor's OSD was at 100%).

We briefly wrote `0xFF4A = 0x80` for 1.5 seconds and restored `0x00`:
- `0xFF4A` stayed at `0x80` (the firmware didn't overwrite it in its main loop).
- The ARZOPA's physical LED backlight visibly dimmed to 50% and came right back to 100%!

### Step 5: Sync the monitor's physical OSD menu via a read-only XRAM diff
Writing `0xFF4A` controlled the real LED backlight immediately, but the monitor's own OSD menu still displayed the old brightness number until you pressed a physical button.

To find the firmware's OSD brightness variable cleanly (without dumping or flashing the monitor's firmware):

1. Set the physical OSD brightness to **50**, let the OSD close, and took Snapshot 1 of MCU XRAM (`0xD900–0xDEFF`) + `0xFF4A`:
   - `0xFF4A` read `0x71` → duty = `255 - 0x71 = 142 (0x8E)`.
2. Set the physical OSD brightness to **60**, let the OSD close, and diffed against Snapshot 1:
   - `0xFF4A` changed `0x71 → 0x5A` → duty = `255 - 0x5A = 165 (0xA5)`.
   - **`0xDAC8`** changed `0x8E (142) → 0xA5 (165)` — exact match to `255 - FF4A`!
   - Those numbers (`0% = 0x1E = 30`, `50% = 0x8E = 142`, `100% = 0xFF = 255`) matched Realtek's exact piecewise `PercentToRealValue` formula to the single bit.
3. Wrote `70%` to `0xFF4A` (`0x43`) and `0xDAC8` (`0xBC`) and opened the physical ARZOPA OSD menu:
   - The ARZOPA's own on-screen menu showed **`BRIGHTNESS 70`**!

### Step 6: Hardening for safety and real-world use
During testing, we also caught and fixed two subtle edge cases:

- **I²C timing when the OSD is open**: `IOAVServiceReadI2C(av, 0x35, 0x00, ...)` writes a 1-byte `0x00` offset before reading, which briefly triggers the MCU's debug loop. Adding a 10 ms post-read settle delay plus an automatic 45 ms retry whenever a busy read echoes the address high byte made reads and writes reliable even while the monitor's OSD is open.
- **Strict safety gating (never write blindly to unknown monitors)**:
  - Before touching `0xFF4A`, `Sources/RealtekPWM.m` verifies `0xFF23 == 0x6A`, `0xFF24 == 0x3A`, and that PWM0 is enabled, clocked, 8-bit, and pin-routed.
  - Before touching `0xDAC8` (which is a firmware RAM address, unlike silicon register `0xFF4A`), it verifies vendor (`0x1EE4`), model (`0x0161`), RTD2556 chip ID (`0x0000 == 0xD0`), `0xDAC7 == 0x00`, and that `0xDAC8` currently agrees with `255 - FF4A` within ±2. On any other firmware build where that RAM address moved, OSD sync safely disables itself while `0xFF4A` hardware backlight control still works.
  - Because `0xFF4A` and `0xDAC8` live in volatile scaler RAM (zero flash writes = zero flash wear and zero backlight blinks), unplugging the monitor or entering standby resets them to the monitor's boot brightness. The app saves your last brightness per monitor UUID in `UserDefaults` and reapplies it automatically after disconnect/reconnect or sleep/wake (waiting ~2 seconds for the scaler MCU to finish booting, with retries).

---

## 3. Glossary (In the Context of This Codebase)

| Term | Full Name & What It Is | Why It Matters Here | Why We Did It This Way vs. the Standard Way |
|---|---|---|---|
| **I²C** | **Inter-Integrated Circuit** — a simple 2-wire low-speed serial bus where a host (your Mac) talks to addressed chips (7-bit addresses like `0x50`, `0x37`, `0x35`). | Every HDMI and DisplayPort/USB-C video cable includes an I²C control channel alongside the high-speed video lanes. That's how macOS reads a monitor's name/resolutions and sends control commands. | Standard tools only talk to address `0x37`. We probed the whole I²C bus and discovered the Realtek debug interface listening on `0x35`. |
| **ACK / NACK** | **Acknowledge / Not Acknowledge** — the 1-bit reply on an I²C bus saying whether a chip at that address is listening (`ACK`) or nobody answered (`NACK`). | `0x37` returned `NACK` (`0xe0114000`), while `0x50` (EDID), `0x35` (Realtek debug), and `0x4A` (ISP) returned `ACK`. | Standard tools treat `NACK` on `0x37` as "no hardware brightness." Scanning for `ACK` across the bus revealed `0x35`. |
| **DDC/CI** | **Display Data Channel / Command Interface** — the VESA standard protocol (at I²C address `0x37`, 8-bit `0x6E`) for computers to adjust monitor settings (brightness, contrast, volume, input). | Used first by this app (via bundled `m1ddc`) for standard monitors like the HP M24f FHD. | Standard way requires DDC/CI to be enabled on the monitor. ARZOPA disabled DDC/CI in firmware with no OSD toggle, so we added a second hardware backend via `0x35`. |
| **VCP** | **Virtual Control Panel** — numbered feature codes inside DDC/CI (e.g., `0x10` = Luminance/Brightness, `0x12` = Contrast, `0x62` = Volume). | `m1ddc get luminance` sends a DDC/CI packet asking for VCP `0x10`. | Bypassed on the ARZOPA because the monitor doesn't listen on `0x37`; we talk to the hardware PWM register directly instead. |
| **EDID** | **Extended Display Identification Data** — a 128- or 256-byte block stored in the monitor at I²C address `0x50` containing manufacturer (`GWD` / `0x1EE4`), model (`0x0161`), name (`ARZOPA`), and supported resolutions. | Proved I²C over USB-C was working, and identifies the exact monitor (`0x1EE4:0x0161`) to safely gate ARZOPA-specific OSD RAM sync. | Same standard read as macOS uses; we also use vendor/model IDs as part of our safety gate. |
| **DP / DP Alt Mode** | **DisplayPort / DisplayPort Alternate Mode** — carrying native DisplayPort video + control signals over a USB-C cable. | Your ARZOPA connects over USB-C DP Alt Mode (`Upstream=DP, Downstream=DP`). | Works the same over both USB-C DP and HDMI because Apple's `IOAVService` exposes I²C transparently for both transports. |
| **AUX / DPCD** | **Auxiliary Channel / DisplayPort Configuration Data** — DisplayPort's sideband channel for link setup, tunneling I²C, and reading sink chip metadata (`DPCD`). | Reading `DPCD 0x00400` revealed the Realtek OUI (`00:E0:4C`) and confirmed eDP DPCD backlight registers (`0x00720`) were unused. | Standard brightness tools don't inspect DPCD; checking it immediately identified the Realtek scaler family inside the sealed monitor. |
| **OUI** | **Organizationally Unique Identifier** — a 3-byte vendor ID assigned by IEEE (`00:E0:4C` = Realtek Semiconductor Corp.). | Identified the scaler chip maker without opening the monitor case. | Diagnostic fingerprint used during investigation. |
| **Scaler / MCU** | **Display Scaler & Microcontroller Unit** — the single chip inside the monitor that decodes HDMI/DP video, drives the LCD panel, runs the OSD menu, and controls the LED backlight. | Inside the ARZOPA, this is a **Realtek RTD2556** (an 8051-core MCU + video scaler). | Normally you only talk to the MCU's high-level DDC/CI handler. Here we talk to its built-in Realtek debug handler on `0x35`. |
| **RTD2556** | **Realtek RTD2556** — a popular Realtek DisplayPort/HDMI/USB-C monitor scaler chip (chip ID `0xD0` at `0x0000`). | Its hardware PWM registers (`0xFF48–0xFF56`, `0xFFF2`) are fixed in silicon across all RTD2556 boards. | Using fixed silicon registers means hardware backlight control works across RTD2556 firmware variants without modifying firmware. |
| **PWM** | **Pulse-Width Modulation** — switching the monitor's LED backlight power on and off thousands of times per second (~1.6–3.1 kHz here) so the ratio of on-time controls true physical brightness. | Hardware register `0xFF4A` controls **PWM0** directly. Lowering it reduces real LED power draw and preserves full color contrast/bit-depth. | Much better than software/gamma dimming, which leaves the LEDs blazing at 100% and crushes dark colors into washed-out grays. |
| **Duty Cycle & Active-Low** | **Duty Cycle** is the fraction of time the LED backlight is on (`0/255` to `255/255`). **Active-Low** (`0xFF53` bit 0 = `1`) means the register value is inverted: `0x00` = 100% on, `0xFF` = 0% (off). | ARZOPA maps `0–100%` to duty `30–255` (`0x1E–0xFF`), written inverted to `0xFF4A` (`0xE1–0x00`) so `0%` stays dimly visible instead of turning pitch black. | Matching ARZOPA's exact `0x1E / 0x8E / 0xFF` curve makes the Mac slider match the monitor's physical buttons 1:1. |
| **OSD** | **On-Screen Display** — the monitor's built-in settings menu controlled by its physical side buttons. | Reads its brightness bar from RAM variable `0xDAC8` (`usBacklight`). | Updating `0xDAC8` alongside `0xFF4A` keeps the monitor's OSD bar and physical +/- buttons in sync with the Mac slider. (An already-open OSD repaints when reopened or when focus moves.) |
| **XDATA / XRAM** | **External Data RAM** — the 16-bit address space (`0x0000–0xFFFF`) of the RTD2556's 8051 MCU, containing scaler registers (`0x0000+`), internal SRAM variables (`0xD800–0xDEFF`), GPIO (`0xFE00+`), and MCU peripheral registers (`0xFF00+`). | Sub-commands `0x3A` (read) and `0x3B` (write) on I²C `0x35` access this exact address space. | Gives us direct read/write access to both silicon PWM registers (`0xFF4A`) and the OSD brightness variable (`0xDAC8`) without touching flash. |
| **RAM vs. Flash (and ISP)** | **RAM** is fast, volatile memory (resets on power-off/standby); **Flash** is persistent storage holding the monitor's firmware/settings; **ISP** (In-System Programming, at I²C `0x4A`) halts the MCU to read/rewrite Flash. | We intentionally **never** touch `0x4A` (ISP) or Flash. Writing RAM (`0xFF4A` / `0xDAC8`) is instant, flicker-free, safe, and causes zero flash wear. | Patching the monitor's flash firmware via `0x4A` could permanently enable `0x37` DDC/CI, but carries bricking risk and requires per-unit firmware patching. RAM writes over `0x35` work out-of-the-box on any stock ARZOPA with zero risk. |
| **IOKit / IORegistry / `DCPAVServiceProxy` / `IOAVService`** | Apple's macOS hardware driver framework (`IOKit`), its live device tree (`IORegistry`), and the private Display Coprocessor proxy (`DCPAVServiceProxy`) used by `IOAVServiceReadI2C` / `IOAVServiceWriteI2C` on Apple Silicon Macs. | Apple Silicon Macs don't expose standard Linux `/dev/i2c-*` devices; `IOAVService` is how `m1ddc` and `Sources/RealtekPWM.m` send I²C packets to a specific external display. | We match each display's CoreGraphics UUID → `IODisplayLocation` (`dispext0`) → external `DCPAVServiceProxy` in-process, avoiding subprocess overhead on every slider move. |
| **Software / Gamma Dimming** | Scaling the Mac GPU's RGB color lookup table (`CGSetDisplayTransferByTable`) to output darker pixel values while the monitor's backlight stays at 100%. | Previously used as a workaround before hardware PWM was discovered; now completely removed from this codebase. | Real hardware PWM dims the actual LEDs, saves power, keeps blacks truly dark, and avoids a background polling timer. |
| **`m1ddc`** | An open-source (MIT) Apple Silicon CLI helper vendored unmodified in `vendor/m1ddc/`. | Handles standard DDC/CI (`0x37`) monitors like the HP M24f FHD. | Kept completely untouched at its upstream commit; Realtek `0x35` hardware PWM lives cleanly in `Sources/RealtekPWM.{h,m}`. |
