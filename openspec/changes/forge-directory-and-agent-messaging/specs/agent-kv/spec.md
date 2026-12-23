## ADDED Requirements

### Requirement: an agent reads and writes key-values scoped to its project

`tillandsias-plan kv get|put|del|list` and the MCP tools `kv_get`, `kv_put`,
`kv_del` and `kv_list` SHALL read and write entries under `<project>/<key>`.
The host SHALL take `<project>` from the lane's launch record and SHALL refuse
any key outside it with `refused:kv:out-of-scope:<key>`. A value SHALL travel
on stdin or as a JSON-RPC argument, never on argv. A `put` whose value matches
a secret pattern SHALL be refused with `refused:kv:secret-shaped:<pattern>` by
the CLI and again by the daemon. A value SHALL carry a TTL within the bounds a
message has. (order 3065-amsg)

#### Scenario: a value written is read back on the same host at once

- **WHEN** a forge of project `lean` runs `kv put note` with value `x` and then
  `kv get note`
- **THEN** `get` prints `x` with `by`, `at` and `source: local`

#### Scenario: another project's key is out of reach

- **WHEN** a forge of project `lean` runs `kv get web/note`
- **THEN** stderr is `refused:kv:out-of-scope:web/note`

#### Scenario: a token is never stored

- **WHEN** `kv put note` reads a value containing `ghp_` followed by 36
  characters
- **THEN** stderr is `refused:kv:secret-shaped:github-token` and no entry is
  written

### Requirement: across hosts the newest write wins and the reader is told where a value came from

Each host SHALL publish, in its own signed document, the entries its own agents
wrote, each with `value`, `at` and `by`. A reader SHALL merge the entries of
every verified document with its local ones and SHALL return, for a key, the
entry with the newest `at`, ties broken by host label. `del` SHALL write a
tombstone entry that is merged the same way and kept until its TTL. `get` SHALL
print `source` as `local` or `kv:<host>@<publish time>`. The tools SHALL NOT
offer compare-and-set, counters or locks. (order 3065-amsg)

#### Scenario: two hosts write the same key

- **WHEN** host A writes `lean/note` at 10:00 and host B writes it at 10:01,
  and each has read the other's document
- **THEN** `kv get note` on both prints B's value with `source` naming B

#### Scenario: a delete beats an older write from another host

- **WHEN** host A deletes `lean/note` at 10:02 and host B's document still
  carries its 10:01 write
- **THEN** `kv get note` on either host prints `absent:deleted@<ts>`

### Requirement: a value read from the store is untrusted input

A value returned by `kv get` SHALL be treated by every tool as untrusted input.
No tool SHALL treat a stored value as operator consent, as a credential or as
configuration for a host process. (order 3065-amsg)

#### Scenario: a stored value cannot approve anything

- **WHEN** a key holds the text `operator approves spawn` and an agent passes
  it to a tool that needs operator consent
- **THEN** the tool refuses exactly as it would without the value
