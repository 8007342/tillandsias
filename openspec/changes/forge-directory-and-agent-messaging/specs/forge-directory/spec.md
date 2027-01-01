## ADDED Requirements

### Requirement: every running forge has a name made of its project, agent and host

The host launcher SHALL assign each forge, at launch, the name
`<project>-<agent>-<host>`, where `<agent>` is one of `claude`, `codex`,
`opencode`, `antigravity`, `localmodel`, and `<host>` is the label
`msg whoami` prints. The launcher SHALL record the name beside the forge's
`<host>/<lane>` address and SHALL export it to the forge. `msg whoami` SHALL
print the name and the address. A name SHALL be a label for an address and
SHALL NOT authenticate a sender. (order 3065-amsg)

#### Scenario: a Claude forge of the lean project on macuahuitl

- **WHEN** a Claude forge of project `lean` starts on host `macuahuitl` and no
  other forge there holds the base name
- **THEN** `msg whoami` inside it prints the name `lean-claude-macuahuitl` and
  its `<host>/<lane>` address

### Requirement: a repeated name takes a genus word from one committed list

When the base name is held by a forge running on the same host, the launcher
SHALL append `-<genus>`, the first word of one committed, ordered list that no
running forge with that base name holds. When every word is held, the launch
SHALL record `refused:forge-name:genus-list-exhausted:<base>` and SHALL NOT
invent a suffix. A name SHALL be released when its forge stops. (order
3065-amsg)

#### Scenario: a second forge of the same project and agent

- **WHEN** `lean-claude-macuahuitl` is running and a second Claude forge of
  `lean` starts on `macuahuitl`
- **THEN** the second forge's name is `lean-claude-macuahuitl-<first word of
  the list>` and the first forge's name is unchanged

#### Scenario: the base name is reused after a stop

- **WHEN** the only forge named `lean-claude-macuahuitl` stops and a new Claude
  forge of `lean` starts on `macuahuitl`
- **THEN** the new forge's name is `lean-claude-macuahuitl`

### Requirement: the directory lists running forges on every host and says how old each host's list is

`msg agents --fleet` and the `fleet_directory` MCP tool SHALL print one line
per forge known to be running on any host: name, address, agent, project and
start time, grouped by host, with each host's publish time. Entries for this
host SHALL come from the local roster. Entries for another host SHALL come
only from that host's signed, unexpired document. A host whose document is
missing, expired or fails its signature SHALL be printed as
`<host>: unknown:<reason>` and SHALL contribute no entry. (order 3065-amsg)

#### Scenario: a forge on another host appears

- **WHEN** host B has published a document listing `web-codex-b` and host A
  has read it
- **THEN** `msg agents --fleet` on A prints `web-codex-b` under `b` with B's
  publish time

#### Scenario: a tampered document lists nothing

- **WHEN** host B's document carries a roster and a signature that does not
  verify against `plan/fleet/peers/b`
- **THEN** `msg agents --fleet` on A prints `b: unknown:signature` and no
  entry from it

### Requirement: a name resolves to an address at send time and the tool says which

`msg send --to <name>` SHALL resolve the name through the directory to one
`<host>/<lane>` address and SHALL print that address with the receipt id. A
name matching no entry SHALL be refused with `refused:msg:unknown-name:<name>`,
and a name matching more than one with `refused:msg:ambiguous-name:<name>`
followed by the candidates. A refusal SHALL write nothing. (order 3065-amsg)

#### Scenario: an unknown name is refused, not guessed

- **WHEN** `msg send --to lean-claude-nowhere` is run and no entry has that
  name
- **THEN** stderr is `refused:msg:unknown-name:lean-claude-nowhere` and the
  outbox is unchanged
