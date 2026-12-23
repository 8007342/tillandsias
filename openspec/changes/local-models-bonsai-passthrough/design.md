# Design — local-models-bonsai-passthrough

@trace order:3065-amsg

Status: **proposed, design only.** Labels: **[code]** what the repository does
today; **[cited]** read from a named file here; **[proposed]**; **[open]**;
**[to be measured]**. No number here is new.

## 1. What "front" means

**[proposed]** One small chat model per host is the **front**:

- loaded by the host when the Local Models lane starts, with a fixed context
  size, and kept resident for the life of the lane;
- the first model to see every user turn in that lane;
- it answers by itself only what is short and conversational (a greeting, a
  clarifying question, a status line, a restatement of what will be done);
- everything else it **passes through**: the turn goes to a larger model, local
  or cloud, chosen by the existing Local Router, and the user is told which
  one is answering.

It is a fast voice in front of slow workers, not a second router. The routing
decision stays where `local-experts-router-pipeline` puts it (FORGE-ROUTER-7:
one Local Router).

## 2. Why it must not compete for memory

**[cited]** `local-experts-router-pipeline`, ZC-2: "The main model comes
first". **[cited]** the role map's windows profile note: only one FastFlowLM
model is resident on the NPU, and loading one evicted another, live on doris
2026-12-17.

**[proposed]**

- The front's memory (weights plus its context cache at the chosen context
  size) is a measured figure per engine and device, recorded in the role map
  beside its `param_set`.
- The host subtracts that figure from what it offers every other model. The
  main model's fit is computed on what is left.
- The front is exempt from eviction, and it is never the cause of one: if
  loading it would evict or shrink the main model on a host, that host has no
  front and says why (`would-evict-main`, an existing typed reason).
- Where a device can hold only one model (the NPU case above), the front does
  not take that device unless the profile's owner says so.

**Tension to settle, not hide:** "large context" costs memory. **[cited]** The
role map's context-cache table gives 144 MiB per 1k tokens at f16 for the
Qwen3-4B shape, and records a 4B model at about 12.5 GB with a 65,536 context
on doris. Bonsai's figure is **[to be measured]**; the table has no Bonsai
row. A tiny model with a very large context may not be tiny in memory.

## 3. Which model

**[cited]** `cheatsheets/runtime/local-small-models-capability.md` has
measured rows (local measurements on yoga and yolanda, context 8192) for
Bonsai-1.7B, Bonsai-8B, Ternary-Bonsai-2-2B, Ternary-Bonsai-2-4B and
Ternary-Bonsai-8B, with decode speed and memory. It also records that some
Bonsai files load only on a fork of the engine, that Bonsai-4B failed to pull
through Lemonade, and that the windows-small profile rejected
Ternary-Bonsai-2.5-27B on 15 GB. None of those rows measures a large context,
and none measures the conversational pass-through job.

So the choice is **[open]**. The design fixes only the rule for choosing:

1. the licence is ungated Apache-2.0 or MIT (`design.md` §7 of
   `local-experts-router-pipeline`), checked per model file;
2. it loads on the engine the host already runs, with no fork;
3. it meets a pass-through quality bar on a fixed turn set (§4);
4. among those, the smallest measured memory at the chosen context.

## 4. The pass-through decision

**[proposed]** The front must be good at one thing: telling "I can answer
this in a sentence" from "this is work". That is measured, not assumed:

- a fixed set of turns, labelled answer-or-pass, kept in the repository;
- a candidate passes when it hands on every "work" turn (missing one is the
  failure that matters: a tiny model doing real work badly) and answers most
  "chat" turns itself;
- the bar's numbers are **[open]**.

A passed turn is not rewritten by the front. The user's turn goes on unchanged
(the same rule as R14 of the grounded pipeline: no model rewrite).

When no larger model is available, the front says so with the typed reason,
and does not attempt the work.

## 5. Open questions

For the operator:

1. **Which Bonsai size** is the default front: the 1.7B, a 2B-class ternary,
   or larger on hosts that have room?
2. **How large is "large context"?** A target in tokens, or "as large as fits
   the budget of question 3"?
3. **Memory budget per host class.** How much may the front take on a 16 GB
   laptop, a 16 GB Mac, a 64 GB class host, and a floor-tier host?
   Is "no front" acceptable on the smallest hosts?
4. **Cloud pass-through.** May the front hand a turn to a cloud model by
   default, or only when the user has chosen a cloud lane?
5. **Engine forks.** Some Bonsai files need a fork of the engine. Are those
   excluded, or is shipping the fork acceptable?
6. **Device.** On a host with an NPU that holds one model, does the front take
   the NPU, or stay on CPU so the NPU keeps its current role?

For memo and doris (the owning hosts):

7. Does the front replace the profile's FAST and ROUTER home, or sit in front
   of them?
8. Who measures Bonsai's context-cache cost per 1k tokens, and on which hosts?

## 6. Not verified here

- No Bonsai model was loaded or measured for this change.
- The licence of each Bonsai file was not re-read; the earlier change records
  the family "as the operator named it".
- Host memory classes are taken from the role map's profile notes, not
  measured again.
