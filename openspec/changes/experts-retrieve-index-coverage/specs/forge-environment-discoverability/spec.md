## ADDED Requirements

### Requirement: A partial experts index states what it does not cover yet

@trace order:2937-xdxy

Pending operator review: this changes the ratified envelope format.

While a forge's project corpus is still embedding in the background, the
experts_retrieve envelope MUST carry a top-level `index_coverage` string
naming each top-level directory whose chunks are not all embedded yet, in the
embed order, as `<dir> partial <done>/<total>` or `<dir> pending`, joined by
`, ` (for example `lib partial 412/1290, test pending`). When every project
chunk is embedded, or the index has no project queue, the key MUST be absent,
and the envelope MUST be byte-identical to the envelope without this
requirement.

#### Scenario: A partial index
- **WHEN** experts_retrieve answers while lib/ is 412 of 1290 chunks embedded and test/ has not started
- **THEN** `index_coverage` is `lib partial 412/1290, test pending`

#### Scenario: A complete index
- **WHEN** the project queue is fully embedded
- **THEN** the envelope has no `index_coverage` key and is byte-identical to the pre-change envelope
