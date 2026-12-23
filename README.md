# sys1-fan

**A lightweight native Swift "System 1" predictive fan controller for Apple Silicon Macs.**

Apple's built-in `thermalmonitord` is acoustic-first and reactive: it leaves fans near minimum RPM until the silicon is already heat-soaked and throttling. `sys1-fan` reads power and temperature sensors directly from `AppleSMC` in under a millisecond, predicts die temperature 12 seconds ahead using an online-adaptive 2-state thermal model, and ramps fans *before* heat soak hits.

Zero external dependencies. One Swift binary + an optional tiny menu bar toggle. Retrains on your own Mac in 90 seconds.

---

## Measured Results (14" MacBook Pro, Apple M2 Max / `Mac14,5`)

| Metric | Apple `AUTO` (~56 W load) | `sys1-fan` (`SYS1`, ~61 W load) | Delta |
| :--- | :---: | :---: | :---: |
| **CPU Peak (`TCMz`)** | **108.7 °C** | **84.6 °C** | **−24.1 °C** |
| **Die Control (composite)** | **102.0 °C** | **76.9 °C** | **−25.1 °C** |
| **Heatsink average** | **61.3 °C** | **52.4 °C** | **−8.9 °C** |
| **Fan speed** | `2317 / 2499 RPM` | `6872 / 6841 RPM` | Preemptive ramp |

---

## Architecture

```text
AppleSMC (<0.5 ms)          2-State Thermal Model              System 1 Reflex
┌──────────────────┐       ┌──────────────────────┐       ┌─────────────────────────┐
│ Power (PSTR)     │──────▶│ Die (Td) + HS (Th)   │──────▶│ 12s Horizon MPC (21 u)  │
│ CPU/GPU/HS/Amb   │       │ Online RLS (λ=0.995) │       │ + Power FF + dT/dt      │
│ Fans (F0/F1)     │◀──────│ ~/.config/sys1-fan/  │◀──────│ Asymmetric Slew Limit   │
└──────────────────┘       └──────────────────────┘       └─────────────────────────┘
```

---

## Quick Start

Requires macOS 13+ and Swift 5.10+ (Xcode Command Line Tools).

```bash
git clone https://github.com/enzopizzoferrato24/sys1-fan.git
cd sys1-fan
swift build -c release
```

### 1. Probe your hardware (read-only, no `sudo`)
```bash
.build/release/sys1-fan probe
```

### 2. Calibrate on your own Mac (90 seconds)
See [Retrain on Your Own Mac](#retrain-on-your-own-mac) below.

### 3. Dry-run monitor (read-only, no `sudo`)
```bash
.build/release/sys1-fan --dry-run --profile balanced --log ~/sys1_fan.csv
```

### 4. Install always-on background daemon + menu bar toggle
Run once with `sudo` to start automatically on boot and add the lightweight `Sys1FanMenu.app` icon to your menu bar:

```bash
sudo ./scripts/install.sh
```

After installation, **no `sudo` is needed to toggle**:
- **Menu bar icon:** Click the fan icon in the top-right menu bar for live die temp, 1-click ON/OFF toggle, and `Balanced` / `Performance` / `Quiet` switching.
- **Terminal:**
  ```bash
  sys1-fan status                  # Live daemon state, temps, RPMs, RLS RMSE
  sys1-fan toggle                  # Instant ON <-> OFF (OFF restores Apple AUTO)
  sys1-fan on                      # Resume System 1 control
  sys1-fan off                     # Pause and restore Apple AUTO
  sys1-fan profile performance     # balanced | performance | quiet
  ```

Logs: `/var/log/sys1-fan.log` and `/var/log/sys1-fan.err.log`.

To uninstall cleanly (restores Apple `AUTO` mode, preserves your learned `model_state.json`):
```bash
sudo ./scripts/uninstall.sh
```

---

## Retrain on Your Own Mac

Every Mac chassis has different heatsink thermal mass, fan curves, and ambient airflow. `sys1-fan` gives you three ways to fit the model to your exact hardware:

### 1. Guided 90-second calibration
Runs idle → load → cooldown phases and fits a fresh `model_state.json` tagged with your `hw.model`:

```bash
# Read-only with built-in multi-core CPU excitation (no sudo)
.build/release/sys1-fan calibrate --stress

# Active fan-sweep identification (best separation of power vs. cooling)
# If the background daemon is running, pause it first with `sys1-fan off`.
sudo .build/release/sys1-fan calibrate --apply --stress
```

You can also omit `--stress` and run your own workload (compile, render, ML inference) during the load phase (15%–55% of `--duration`).

### 2. Offline training from any CSV log
Fit or retrain from telemetry captured with `--log`:

```bash
.build/release/sys1-fan train ~/sys1_fan.csv
```

Runs a closed-form prior-regularized ridge (MAP) fit over your trace, prints before/after die & heatsink RMSE, observed power/temp span, and learned physical parameters, and saves to `~/.config/sys1-fan/model_state.json`.

### 3. Continuous online adaptation
While running, the controller continuously updates its 2-state weights using forgetting-factor Recursive Least Squares (`lambda = 0.995`), tracking seasonal room temperature changes, dust buildup, or dock airflow automatically.

---

## How It Works (Digestible Math)

Instead of a heavy neural net, `sys1-fan` uses a tiny 2-state RC thermal circuit with **7 learned parameters**:

```text
dTd/dt = θd0 · P  −  θd1 · (Td − Th)  −  θd2 · u_eff · (Td − Ta)  +  θd3
dTh/dt = θh0 · (Td − Th)              −  θh1 · u_eff · (Th − Ta)  +  θh2
```

- **Die control temperature (`Td`):** Uses a low-jitter composite `max(0.65 * cpuMean + 0.35 * cpuPeak, gpuPeak)` so single-core spikes do not whipsaw the fans, while keeping raw `cpuPeakC` (`TCMz`) for safety gating.
- **Leading indicator (`P`):** System total power (`PSTR`) jumps seconds before the die reaches thermal saturation, letting the controller spin up proactively.
- **Receding-horizon cost (`12s`):** Evaluates 21 candidate fan efforts `u ∈ [0, 1]` to minimize projected thermal overshoot plus **cubic acoustic cost (`u³`)** and step-change jitter (`Δu²`).
- **Swift ABI detail:** On arm64 macOS, `SMCKeyData_t` must be explicitly padded to **80 bytes** (`result=40, data8=42, data32=44, bytes=48`). Naive Swift struct packing shrinks it to 76 bytes and fails with `kIOReturnBadArgument` (`0xe00002c2`).

---

## Hardware Compatibility & Safety

- **Supported:** Apple Silicon Macs with active fans (M1/M2/M3/M4 Pro/Max/Ultra MacBook Pro, Mac Studio, Mac mini). Fanless MacBook Airs can run `probe` for telemetry only.
- **Dry-run by default:** Writing SMC fan keys requires explicit `--apply` and root privileges.
- **Always restores Apple `AUTO`:** Traps `SIGINT`/`SIGTERM`/`SIGHUP`, pauses cleanly on `sys1-fan off`, and fails safe after 3 consecutive read failures or any write error.
- **Emergency ceiling:** Bypasses slew limits to command 100% `maxRPM` if composite die hits the emergency threshold (`balanced`: `96 °C`), raw `cpuPeakC` hits `104 °C`, or macOS reports `.critical` thermal pressure.
- **One controller at a time:** Close or set Macs Fan Control / other fan utilities to Automatic before running `--apply`.

## License

MIT — see [LICENSE](LICENSE).
