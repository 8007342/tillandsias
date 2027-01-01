# Design

**The wait is inside the session.** The forge's client gives up on a request
that is unanswered for 120 s, and a render can hold the card for longer. So the
host answers first, then waits, with heartbeats and a notice per change of
place. This works with clients already in running forges. The caller can leave
at any time: a signal, Ctrl-C, or a closed connection gives up its place.

**One turn per computer.** A forge opened in a terminal is served by its own
`tillandsias` process, so a queue in memory orders only that forge's jobs. The
job at the front also takes a file lock shared by all of the user's processes,
which the kernel frees if its holder dies. Order between forges is not kept. A
fault is shared the same way, as a note that ends with the boot.

**Exit 75, never 69.** The forge's front reads 69 as "the host has no Blender"
and runs the script in a CPU-only environment. A refusal for memory must be
retried, not answered with a different renderer.

**A damaged driver refuses the session.** A session that did not set
`TILLANDSIAS_GPU=0` has asked for the card, and a slow render on the processor is
not what it asked for. It exits 71, not 75, because only a restart helps. Image
and studio jobs are refused too. (Changed in review by lenovinha: the first
version ran the session without the card.)

**Exit 72: no card for this.** One code for every way a render would end up on
the processor: podman refuses the device, the computer has no usable card, or
the forge would use its cached bpy environment. The client now always says
whether it wants the card, so silence marks a client from before the setting.
That one cannot decline, so refusing it would leave its scene-building scripts
no way to run. A host without any card refuses too; there, scripts that draw
nothing must say `TILLANDSIAS_GPU=0`.

**A render node must prove itself.** Mesa falls back to software without an
error: NVIDIA's own node attaches and gives llvmpipe. So Blender is started once
with the node, in the session's image and confinement (0.7 s), and names its
driver. It runs before every session, because a driver can break between two.

**Shared memory is measured, on the card that is used.** An amdgpu chip reports
its counters; the part that is system memory never counts more than the free RAM,
less the reserve that Lemonade also keeps for the desktop. Intel's driver has no
such counters, so half the RAM is taken as its size and free RAM as its limit.
Only a discrete card without counters is still let through unmeasured. The free
RAM is read once: a program that grows during a render is not seen.

**6 GiB by default, at most half the card.** Three renders in 3.4 GB hung the
driver. 6 GiB is a chosen margin, not a measured limit; a script that knows
better says so.

**Unkillable is the proof.** `nvidia-smi` gets 10 s, then SIGKILL, then 2 s. A
process that survives SIGKILL is waiting inside the driver. It is kept, and the
driver is asked again only after it is gone. A slow one that dies is only slow.

**One log line.** Only the mapping failure counts. The `gpu_vaspace.c`
assertions beside it are also reported for ordinary low memory
(issue 1453), and stopping all GPU work for those would be wrong.

**The watch sleeps.** `journalctl --follow` blocks until the kernel logs the
line; there is no timer. A waiting job also checks every 10 s, because a job
that hangs never ends its turn.

**The turn ends when the container does.** Ending podman's client does not end
a render that hangs in the driver. If the container cannot be removed, that is
remembered as a fault, so the next job does not start on the same card. The
proof is the container's own process, still alive after SIGKILL. Podman being
slow is not proof: it would stop all GPU work until a restart for nothing.
