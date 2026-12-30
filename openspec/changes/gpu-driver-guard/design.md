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

**A damaged driver means no card, not no Blender.** The session runs without the
device and says so, as it already does when podman cannot attach the card.
Image and studio jobs, which cannot run without it, are refused.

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
remembered as a fault, so the next job does not start on the same card.
