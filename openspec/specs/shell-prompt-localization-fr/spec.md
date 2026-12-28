<!-- @trace spec:shell-prompt-localization-fr -->
# shell-prompt-localization-fr Specification

## Status

status: active

## Purpose
A complete French locale bundle for the forge's shell prompts, so a forge whose user locale is French greets them in French. Synced from openspec change i18n-localization-wave-17 (archived 2026-12-06, order 1935-9upa), corrected to what shipped: 792-7bt5 cut every bundle to the 50 L_* keys something reads, and removed the installation-message keys.

## Requirements

### Requirement: French locale bundle for Tillandsias Forge
<!-- req-id: 6c14e5a7 -->

The forge SHALL ship `/etc/tillandsias/locales/fr.sh` defining every `L_*` name that `en.sh` defines (50 at 792-7bt5), each carrying French text. `scripts/lua/check-locale-coverage.lua` (build.sh) refuses a full bundle missing a name `en.sh` defines.

#### Scenario: French locale is sourced automatically
- **WHEN** the first set of `LC_ALL`, `LC_MESSAGES`, `LANG` is `fr_FR` or `fr_FR.UTF-8`
- **THEN** forge-welcome.sh reduces it to the code `fr` and sources `/etc/tillandsias/locales/fr.sh`
- **AND** translated strings display in French (for example `L_WELCOME_PROJECT` is "Projet")

#### Scenario: French bundle provides all required variables
- **WHEN** `fr.sh` is sourced
- **THEN** every `L_*` name `en.sh` defines is defined
- **AND** `bash -n` accepts the file

#### Scenario: Fallback to English if the bundle is missing
- **WHEN** the locale code is `fr` but `/etc/tillandsias/locales/fr.sh` does not exist
- **THEN** forge-welcome.sh sources `/etc/tillandsias/locales/en.sh`
- **AND** the user receives English prompts (degraded but functional)

#### Scenario: Welcome banner and tips in French
- **WHEN** forge-welcome.sh renders under the French locale
- **THEN** the section headers, descriptions and rotating tips come from `fr.sh`
- **AND** the brand title and emoji glyphs are unchanged from English

## Sources of Truth

- `images/default/forge-welcome.sh` — locale detection (LC_ALL, then LC_MESSAGES, then LANG) and the en.sh fallback
- `images/default/locales/fr.sh`, `images/default/locales/en.sh` — the bundle and its key list
- `scripts/lua/check-locale-coverage.lua` — coverage and syntax check, run by build.sh
- `cheatsheets/runtime/forge-localization.md` — locale detection, sourcing pattern, variable naming
