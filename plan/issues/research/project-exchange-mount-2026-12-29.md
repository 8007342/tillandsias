# A project "exchange" folder on a drive the user picks

- classification: research (feasibility and proposed design)
- filed: 2026-12-29 (linux/macuahuitl, coordinator), order 3119-xdrv
- status: PROPOSAL, for discussion with the operator. Nothing is implemented.
- labels: **M** = measured, **D** = documented, **I** = inferred
- first customer: EXPLāiN, whose frames and scenes do not go in Git

## Question

Can every forge have an "exchange" mountpoint that is empty until the user picks
a host folder or external drive in the tray, while the forge is running?

## Linux: yes, without root and without restarting the forge

Measured on macuahuitl, podman 6.2.1 rootless, with the forge's own options
(`--cap-drop=ALL`, `no-new-privileges`, `label=disable`):

- **M** A hub folder, made a shared mount inside podman's own mount namespace, is
  given to the container with `:rslave`. `podman unshare mount --bind <chosen>
  <hub>/drive` then appears in the RUNNING container, and `umount` removes it.
- **M** The host's own view of the hub stays empty.
- **M** Remounting read-only AFTER attaching does not reach the container: a write
  still succeeded. Preparing a read-only mount first and attaching that one works;
  container root was refused.
- **M** The forge user (uid 1000) can read the user's files and cannot write them.
  They appear owned by container root.
- **M** Detaching a folder that is in use fails with "target is busy".
- **I** The mounts live in podman's namespace, so a reboot drops them. The tray
  must attach them again at start.
- **I** A drive plugged in later becomes visible to podman, because `/run` is a
  slave mount there. Not tested with a real drive.

## The picker

- **Linux:** the desktop portal's file chooser. **D** `OpenFile` has a `directory`
  option since version 3; **M** this desktop offers version 4. The tray already
  speaks D-Bus (`zbus`), so no new dependency.
- **macOS, Windows:** the native folder dialogs (`NSOpenPanel`,
  `IFileOpenDialog`). No code uses them today.

## macOS and Windows: likely, not proven

- **macOS:** the guest sees only folders shared through virtiofs. The tray owns the
  VM through Virtualization.framework, whose device has a settable `share`; whether
  a change reaches a running Linux guest needs a test on a Mac. **D** krunkit takes
  its shares on the command line and its REST service only reads or stops the VM, so
  there the fallback is a VM restart. **D** macOS also asks the user once for access
  to removable volumes.
- **Windows:** automount is off in our distro on purpose. **D** One folder can be
  mounted by hand with `drvfs`. An earlier `drvfs` mount of the source folder was
  removed as destructive, so this one starts read-only.

## Proposed design

1. **One `/exchange` per project,** always present, empty until the user picks. Not
   one folder shared by all forges: that would let any project read or damage
   another's work. The user may pick the same folder for two projects.
2. **Read-only inside the forge.** Agents save through a tool
   (`exchange.put` / `exchange.get`), carried out by the host side, which owns the
   files. This follows from the ownership result above and protects the drive from a
   stray delete.
3. **Named by content.** Files live under `objects/<sha256>`; Git keeps a manifest
   with id, hash, size, type and recipe. A put is complete only after the copy has
   been read back and hashed, then renamed into place. A separate `inbox/` holds
   files the user drops in by hand.
4. **Drive absent is a normal state.** Reads say "offline"; new results wait in the
   project cache, within a size limit, until the drive returns.
5. **Only the user picks.** An agent may ask; the tray opens the dialog. Refused:
   the home folder itself, hidden folders, system folders and Tillandsias' own.
   Mounted `nosuid,nodev,noexec`.
6. **The studio and Blender containers get the same mount,** or large files would be
   copied through the forge.

`forge-as-only-runtime`, "Mount Categories Are Exhaustive", allows four kinds of
mount and forbids folders under the user's home. This needs a fifth, named one.

## What it does not solve

- One drive is not a backup.
- A drive serves one computer. Other hosts need a network store. Content names let
  one be added later without renaming anything.
- FAT32 cannot hold a file over 4 GB, and exFAT has no links or owners, so the
  layout must not rely on them.

## Beyond storage: what long video needs

- **Graphics memory hand-over.** **M** Idle Lemonade models held about 20 GB of 24 GB.
  `gpu_queue.rs` moves them out for a render only on cards under 16 GiB. The
  `resource-aware-agents` change covers this and is unfinished.
- **Time.** **M** (macron.dev note, 2026-11-14) Wan VACE, 640x480, 20 steps, warm: 49
  frames in about 8.5 minutes, 10.4 s a frame. **I** A 90-minute film at 24 fps is
  129,600 frames: about 375 hours for one pass at that size, before retakes and
  upscaling. The 4-step LoRAs should cut this; not measured.
- **Resumable renders.** A shot needs to restart at the missing frame. Today a studio
  run is one job.
- **Final assembly.** **M** The forge has no `ffmpeg`; Blender's build includes it. A
  repeatable step for cutting, sound and encoding is missing.

## Order of work, if approved

1. Spec change and the tray picker on Linux, attached read-only.
2. `exchange.put` / `exchange.get` and the manifest.
3. The same mount in the studio and Blender containers.
4. Probes on a Mac and a Windows host before promising either.
