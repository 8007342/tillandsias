# Tasks — local-models-bonsai-passthrough

@trace order:3065-amsg

Nothing is filed until the operator answers `design.md` §5, questions 1 to 6,
and memo and doris answer 7 and 8: the rows are theirs. Each task is small
(about 150 lines where possible) and names what is wrong or missing today.

## 1. Measure before choosing

- [ ] 1.1 Add a context-size sweep to the small-model benchmark and record,
      per Bonsai candidate, memory at each context size on one small and one
      large host. **Fails today:** the cheatsheet has no Bonsai row above
      context 8192 and the context-cache table has no Bonsai entry.
- [ ] 1.2 Commit the answer-or-pass turn set with its labels and a runner.
      **Fails today:** no such set; the runner has nothing to read.
- [ ] 1.3 Run 1.2 over the candidates that load without an engine fork and
      record the results in the cheatsheet with provenance. **Fails today:**
      no candidate has a pass-through score.
- [ ] 1.4 Re-read each candidate file's licence and record it beside its
      checksum. **Fails today:** the licence fixture finds no per-file record
      for a Bonsai front.

## 2. Role map

- [ ] 2.1 A `front` entry per profile (model, `param_set`, measured memory),
      with a fixture that fails on a front lacking a memory figure or a
      permissive licence record. **Fails today:** no profile has `front`.
- [ ] 2.2 The fit computation subtracts the front's figure first. **Fails
      today:** the fit fixture's "main alone fits, both do not" case loads
      both or evicts.

## 3. Host load and pinning

- [ ] 3.1 The host preload loads the front first and marks it exempt from
      eviction. **Fails today:** after loading the largest chat model the
      engine no longer lists the small model.
- [ ] 3.2 `would-evict-main` and `needs-download` for the front, and the
      start line when no front is loaded. **Fails today:** no start line
      mentions a front.

## 4. Pass-through

- [ ] 4.1 Router: every turn goes to the front first; a passed turn reaches
      the larger model byte for byte. **Fails today:** the stub main model
      receives the turn with no front consulted, and the front stub records
      zero requests.
- [ ] 4.2 Answer metadata names the answering model for front and passed
      turns. **Fails today:** a greeting's metadata names the main model.
- [ ] 4.3 No larger model available: typed reason, no attempt by the front.
      **Fails today:** the case has no fixture and the router answers busy
      without a front in the path.

## 5. Acceptance

- [ ] 5.1 Stock launch on each host class: the front is resident, the main
      model is not evicted, no swap. **Fails today:** no host reports a
      front.
