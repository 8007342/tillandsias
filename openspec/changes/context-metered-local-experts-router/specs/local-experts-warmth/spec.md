## ADDED Requirements

### Requirement: WARM-1 — The embedder and index are always warm
On every profile the tray SHALL keep the EMBED role WARM and the active project's
index FRESH while a forge is open. EMBED is never evicted.

### Requirement: WARM-2 — Event-driven transitions
Transitions SHALL be triggered by forge_open, project_switch, mirror ref update,
memory pressure, power and load results. The only timer SHALL be a reconcile of at
least 15 minutes.

### Requirement: WARM-3 — Eviction order
Eviction SHALL follow MUSIC > IMAGE > TTS/TRANSCRIBE > VISION > CODE(idle>10min) > ROUTER.
The tray alone loads and unloads (ruling b).

### Requirement: WARM-4 — Content-addressed incremental index
Chunks SHALL be keyed by sha256(normalized chunk) + embedder id + chunker version.
Only changed blobs are re-embedded. Reusing a peer index through the project mirror
SHALL require operator approval and a matching embedder id.
