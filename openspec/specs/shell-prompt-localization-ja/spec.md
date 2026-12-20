<!-- @trace spec:shell-prompt-localization-ja -->
# shell-prompt-localization-ja Specification

## Status

status: active

## Purpose
A complete Japanese locale bundle for the forge's shell prompts, so a forge whose user locale is Japanese greets them in Japanese. Synced from openspec change i18n-localization-wave-17 (archived 2026-12-06, order 1935-9upa), corrected to what shipped: 792-7bt5 cut every bundle to the 50 L_* keys something reads, and removed the installation-message keys.

## Requirements

### Requirement: Japanese locale bundle for Tillandsias Forge
<!-- req-id: 48d1b9ff -->

The forge SHALL ship `/etc/tillandsias/locales/ja.sh` defining every `L_*` name that `en.sh` defines (50 at 792-7bt5), each carrying Japanese text. `scripts/lua/check-locale-coverage.lua` (build.sh) refuses a full bundle missing a name `en.sh` defines.

#### Scenario: Japanese locale is sourced automatically
- **WHEN** the first set of `LC_ALL`, `LC_MESSAGES`, `LANG` is `ja_JP` or `ja_JP.UTF-8`
- **THEN** forge-welcome.sh reduces it to the code `ja` and sources `/etc/tillandsias/locales/ja.sh`
- **AND** translated strings display in Japanese (for example `L_WELCOME_PROJECT` is "プロジェクト")

#### Scenario: Japanese bundle provides all required variables
- **WHEN** `ja.sh` is sourced
- **THEN** every `L_*` name `en.sh` defines is defined
- **AND** `bash -n` accepts the file

#### Scenario: Fallback to English if the bundle is missing
- **WHEN** the locale code is `ja` but `/etc/tillandsias/locales/ja.sh` does not exist
- **THEN** forge-welcome.sh sources `/etc/tillandsias/locales/en.sh`
- **AND** the user receives English prompts (degraded but functional)

#### Scenario: Welcome banner and tips in Japanese
- **WHEN** forge-welcome.sh renders under the Japanese locale
- **THEN** the section headers, descriptions and rotating tips come from `ja.sh`
- **AND** the brand title and emoji glyphs are unchanged from English

## Sources of Truth

- `images/default/forge-welcome.sh` — locale detection (LC_ALL, then LC_MESSAGES, then LANG) and the en.sh fallback
- `images/default/locales/ja.sh`, `images/default/locales/en.sh` — the bundle and its key list
- `scripts/lua/check-locale-coverage.lua` — coverage and syntax check, run by build.sh
- `cheatsheets/runtime/forge-localization.md` — locale detection, sourcing pattern, variable naming
