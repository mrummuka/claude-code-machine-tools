# Probe fixtures

Outputs of the commands the probe layer reads (`lib/Heavy/Probe.pm`), served to it through the stub variables
(`HEAVY_SYSCTL`, `HEAVY_VM_STAT`, `HEAVY_NOTIFYUTIL`, `HEAVY_PMSET`). The unit tests read these files and no real command
(`tests/test_probe.sh` also reads the live machine once).

- `real_*`: captured on the design machine (macOS 27.2, Apple Silicon, 32 GiB), read-only commands, one moment. Redacted: the
  battery's `id=` number is `1000000`, and the processes named in `pmset -g`'s "prevented by" notes are generic.
  `real_sysctl_xcpm_missing.txt` is the error a machine without `machdep.xcpm.*` prints (Apple Silicon has none);
  `real_memory_pressure.txt` shows that `kern.memorystatus_level` is the "free percentage" of `memory_pressure`.
- everything else is synthetic, written to the formats `pmset`, `notifyutil`, `sysctl` and `vm_stat` print: a battery at
  69%, 20% and 15%, charging, finishing, charged, a desktop with no battery, a UPS, an unknown source, an absent battery,
  a percentage out of range, each thermal level, low power mode on and off, decimal-comma `sysctl` output (what a locale
  other than C prints), an unknown key, and `vm_stat` of the design's table (`docs/design/machine-probes.md` section 5), with
  4 KiB pages, and without a field the formula needs.
