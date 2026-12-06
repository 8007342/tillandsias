<!-- @trace spec:help-system-localization -->
# help-system-localization Specification

## Status

status: active

## Purpose
A forge help command that answers in the user's language. Synced from openspec change i18n-localization-wave-17 (archived 2026-12-06, order 1935-9upa), corrected to what shipped: the help scripts live in images/default/ (moved there by 792-7bt5, which also staged them in the nix/VM path), the locale comes from LC_ALL/LC_MESSAGES/LANG, and there is no pager.

## Requirements

### Requirement: Localized help command
<!-- req-id: 2e41fbd4 -->

The forge SHALL install `help.sh` at `/usr/local/share/tillandsias/help.sh`, linked as `/usr/local/bin/tillandsias-help`, with Spanish, French, German and Japanese variants `help-{es,fr,de,ja}.sh` beside it. `help.sh` SHALL dispatch to the variant for the user's locale and fall back to its own English text.

#### Scenario: Help command detects user locale
- **WHEN** the user runs `tillandsias-help`
- **THEN** help.sh reduces the first set of `LC_ALL`, `LC_MESSAGES`, `LANG` to a language code
- **AND** sources `/usr/local/share/tillandsias/help-<code>.sh` when it exists

#### Scenario: English help is the baseline
- **WHEN** the locale is English, unset, or has no help variant
- **THEN** help.sh prints its own English help: forge commands, tips and troubleshooting

#### Scenario: Translated help for es, fr, de and ja
- **WHEN** the locale code is `es`, `fr`, `de` or `ja`
- **THEN** the matching `help-<code>.sh` prints the help in that language

#### Scenario: No self-source loop through the link
- **WHEN** help.sh is invoked through the `tillandsias-help` link and the resolved help file is itself
- **THEN** the `_THS` re-entry guard stops it sourcing itself (the exit-139 segfault of 2026-07-30)

## Sources of Truth

- `images/default/help.sh` and `images/default/help-{es,fr,de,ja}.sh`
- `images/default/Containerfile` — the COPY of the help scripts and the tillandsias-help link
- `scripts/lua/check-locale-coverage.lua` — the help scripts exist and parse, run by build.sh
- `openspec/litmus-tests/litmus-forge-localization-staged-shape.yaml` — both image paths stage help and every bundle
