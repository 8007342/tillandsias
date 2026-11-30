# Smoke findings: v56.11.29.1 on Windows (doris), 2026-11-30

Release: v56.11.29.1 (run 46326778055). Host: doris, Windows 11, msys/WSL2. Run by the operator; recorded by doris-windows.
Verdict: IN PROGRESS. The full reboot (step 3) has not been run yet.

## 1. Install and restart the tray (the #1757 check)
- The operator quit the tray, installed the unstable channel's v56.11.29.1, and launched it.
- It reached Ready and reused the stored credentials. No unregister and no files moved.
- PASS. Quitting the tray restarts the distro, which is the restart that wedged v56.11.28.2.

## 2. Pi and Oh My Pi lanes (finding, order 2480-pilr)
- The Pi terminal built the forge and launched. Lemonade was not running on the host, and the Pi session crashed.
- With Lemonade started, relaunching Pi failed with the same error: it could not connect to Lemonade.
- Omp started. Its model picker's Lemonade tab showed "Discovery Failed: ECONNREFUSED", and no default model was selected.
- Cause, as observed: TILLANDSIAS_LEMONADE_RELAY is not set on this host. Lemonade answered 200 on the host's
  127.0.0.1:13305. Off is the flag's designed state (2466-lflg), so a forge cannot reach host Lemonade.
  That ECONNREFUSED is expected while the flag is off.
- Bugs, regardless of the flag:
  - The lane crashes instead of failing soft.
  - The message does not say "the relay is off".
  - There is no default model. It should default to the local router.

## 3. Full reboot
- Pending.
