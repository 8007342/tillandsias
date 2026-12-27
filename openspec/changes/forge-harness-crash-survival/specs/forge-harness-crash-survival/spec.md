# forge-harness-crash-survival

## ADDED Requirements

### Requirement: A crashed harness does not destroy unpushed work
When a forge's agent harness exits because of a signal or a core dump, the forge SHALL preserve every git repository under `/home/forge/src` that has commits not on its upstream, or a dirty tree, into the project's durable cache volume before the container is removed. Preservation SHALL be a git bundle of the unpushed refs plus a patch of the uncommitted changes, stored under `<project cache>/crash-salvage/<forge>/<UTC timestamp>/`. It SHALL NOT push anything.

#### Scenario: Copilot segfaults with an unpushed commit
- **WHEN** the harness process dies with SIGSEGV while `/home/forge/src/lean` holds one commit not on its upstream and one modified file
- **THEN** `<project cache>/crash-salvage/<forge>/<ts>/` holds a bundle that `git fetch` accepts and that contains that commit, plus a patch that recreates the modified file
- **AND** nothing was pushed to any remote

#### Scenario: A clean exit preserves nothing
- **WHEN** the harness exits with status 0
- **THEN** no crash-salvage directory is created

### Requirement: The crash is reported once, in plain words
The tray SHALL show one curated message for a crashed harness. It names the agent, the forge, and the signal, says that the work was kept and where (or that there was nothing to keep), and says that relaunching is the operator's choice. It SHALL NOT restart the forge on its own.

#### Scenario: Operator sees why the forge disappeared
- **WHEN** a harness dies with a core dump
- **THEN** the tray shows a single message such as "Copilot in lean crashed (segmentation fault). Your unpushed work was saved to crash-salvage. Relaunch when ready."
- **AND** the forge is not relaunched automatically

### Requirement: A failed final harvest after a crash names the credential state
When the final credential harvest fails after an abnormal exit, the forge SHALL compare the vault's copy against the last one the live watcher harvested. It SHALL then report either that the stored sign-in is current or that the next launch will ask for a sign-in.

#### Scenario: The watcher already stored the latest token
- **WHEN** the final harvest times out but the watcher harvested the current credential file earlier
- **THEN** the message says the saved sign-in is current, and the next launch does not prompt for a login
