# Volter
Lightweight menubar app for controlling sleep, with CPU core parking and fixed-frequency pinning for Apple silicon, and turbo/power limit/fan control for Intel.

<img width="379" height="214" alt="image" src="https://github.com/user-attachments/assets/1e60aa0a-652b-4401-84be-a481ef9b896c" />
<img width="379" height="214" alt="image" src="https://github.com/user-attachments/assets/72d912cb-13ad-47a4-97bd-bfde5734ab2d" />

**How it works**: 
- Apple silicon: adjust the CPU frequency via `ApplePMGR%sFixedFreq`
  - pin each core type (or even each cluser) to any allowed frequency interval
  - disables core parking via `kern.suspend_cluster_powerdown=1` first so writes never hit a DOWN cluster
- Intel: modified VoltageShift for Turbo Boost/PKG PL control and hholtmann's `smc` binary for fan speed
  - lazy kext loading so applies are near-instant, and control the fan beyond the system's advertised limits
  - uses `0x438...` instead of `0x428...` so the iGPU won't starve core power beyond base clock in a limited envelope
- Keeps the system awake even when the lid is closed using `pmset`, and keeps the display (and compositor) awake with an idle display sleep assertion
- Stealth mode (available only when sleep is disabled) locks the screen as soon as the lid opens via the private SAC lock API (`pmset displaysleepnow` fallback), while the system stays awake so remote sessions stay on
- Persistent helper tool that only requires password on first-apply
