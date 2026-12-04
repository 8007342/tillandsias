# Smoke findings: v56.11.29.1 on Windows (doris), 2026-11-30

Release: v56.11.29.1 (run 46326778055). Host: doris, Windows 11, msys/WSL2. Run by the operator; recorded by doris-windows.
Verdict: PASS, with the defect filed as 2480-pilr. The installed tillandsias-tray.exe sha256 is 7597b890...782b, matching SHA256SUMS-windows.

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
- The operator rebooted Windows and relaunched the tray. It reached Ready, the credentials survived, and there was no unregister.
- 2472-ckmr evidence: the guest journal from this boot (boot_id f57412b1-0637-4fde-a6ef-6cb4fae8351b) shows the
  2444 prior-boot path running live:
  - `warn:ca-key-prior-boot` for intermediate.key and for vault.key
  - then `warn:ca-reminted:key-missing`
  - the proxy came up on the new intermediate
- After the reboot, Pi and Omp again could not reach host Lemonade. The cause and the open bug are the same as in step 2.
- OpenCode launched and opened tlatoani.net in the local dev browser.

## Verdict reasoning
- Pi and Omp are in the default tray menu (LeafAction::ALL), so they are not behind the dark flag. Their failure
  counts against this smoke, not as a finding only.
- With the relay flag off by default, a forge cannot reach host Lemonade. That much is designed. The crash, the
  missing cause line and the missing default model are the defect, filed as 2480-pilr (spec req 487605c4).
- The core forge flow passes on this release:
  - Install and Ready
  - Quitting and relaunching the tray (the #1757 distro restart)
  - A full reboot, with credentials kept
  - An OpenCode forge serving a dev site
- So: PASS, with the defect filed. The Windows local-model lanes do not work out of the box on this release.
