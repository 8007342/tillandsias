## ADDED Requirements

### Requirement: One ledger reserves before any write

Every `r2.*` write SHALL reserve its size and its operation in one shared ledger, in one transaction that checks the account's and the project's limits, before any byte is sent to storage. A reservation SHALL be settled by asking storage whether the object is there, and SHALL NOT be released by the passing of time alone.

@trace spec:r2-storage, order:3122-u8ks

#### Scenario: Two uploads at once

- **WHEN** two computers each upload a file that fits alone, and both together pass the limit
- **THEN** one is stored and the other is refused with the limit and the use in the answer

#### Scenario: An upload dies in the middle

- **WHEN** an upload was reserved and its connection ends
- **THEN** its size stays counted until storage has said whether the object exists

### Requirement: Unknown use stops writes

When use cannot be read, or the last figures from the provider are older than the allowed age, `r2.put` and `r2.evict` SHALL be refused with the state `unknown`. The higher of the ledger's count and the provider's figure SHALL be the one that counts.

@trace spec:r2-storage, order:3122-u8ks

#### Scenario: The provider's figures cannot be read

- **WHEN** an agent calls `r2.put` and no recent figure exists
- **THEN** the call is refused as `unknown`, and nothing is sent to storage

### Requirement: The project comes from the socket

The host SHALL take the project from the accepting socket and SHALL refuse a call that names a project or a bucket. The ledger SHALL refuse a computer that speaks for a project it was not given.

@trace spec:r2-storage, order:3122-u8ks

#### Scenario: A lane asks for another project's file

- **WHEN** a forge of project A passes the name of project B or its bucket
- **THEN** the call is refused, and the answer does not say whether the bucket exists

### Requirement: No storage key and no credential reaches a forge

A forge SHALL NOT receive a storage key or a machine credential, in its files, environment, logs or tool answers. Each computer SHALL have its own credential, and withdrawing one SHALL NOT affect the others.

@trace spec:r2-storage, order:3122-u8ks

#### Scenario: One computer is withdrawn

- **WHEN** the operator turns off one computer in the ledger
- **THEN** its next request is refused, and another computer's next request works

### Requirement: Stored objects are never replaced and carry their sha256

`r2.put` SHALL send the file's sha256 for storage to check and keep, and SHALL NOT replace an existing key. An object without a stored sha256 SHALL NOT be pinned.

@trace spec:r2-storage, order:3122-u8ks

#### Scenario: The same upload is sent again

- **WHEN** the key exists with the same sha256
- **THEN** the answer is "already stored", and no space is counted twice

#### Scenario: The key exists with other content

- **WHEN** the key exists with another sha256
- **THEN** the call is refused and the stored object is unchanged

### Requirement: Eviction honours both pin lists and defaults to a dry run

`r2.evict` SHALL delete nothing unless it names a recent dry run, and then only what that dry run listed. It SHALL skip every object in the ledger's pins or in `state/pins.json`, and SHALL do nothing at all when that file is missing, unreadable, of another version, incomplete, or holds a sha256 that does not match. It SHALL take the highest `pins_seq` in `state/operator-notes.jsonl`, counting a line without the field as none, and SHALL do nothing at all when that file is missing or unreadable or when `state/pins.json` has a lower `seq`. The `r2.*` tools SHALL refuse to write or delete under `state/`.

@trace spec:r2-storage, order:3122-u8ks

#### Scenario: An approval is newer than the pin file

- **WHEN** a line of `state/operator-notes.jsonl` has `pins_seq` 8 and `state/pins.json` has `seq` 7
- **THEN** eviction deletes nothing and says why

#### Scenario: The notes file cannot be read

- **WHEN** `state/operator-notes.jsonl` is missing or holds a line that is not JSON
- **THEN** eviction deletes nothing and says why

#### Scenario: A clip is approved after the dry run

- **WHEN** a clip in the dry run's list is pinned before the real run
- **THEN** the real run keeps it

### Requirement: An unreachable provider never opens a second way

When the gateway cannot be reached, the tools SHALL answer `unknown` or `exhausted` with what the agent can do instead, SHALL leave the file where it is, and SHALL NOT use another route to storage.

@trace spec:r2-storage, order:3122-u8ks

#### Scenario: Cloudflare is down

- **WHEN** an agent calls `r2.put` and the gateway does not answer
- **THEN** the call ends within its time limit with `unknown` and the file is still in the project
