## ADDED Requirements

### Requirement: One host rule judges a request against projected use

The host SHALL judge a forge's request for a measured resource with one pure function of the reading, the project's share, the request's size and the clock. For a quota with a period, the function SHALL compare the projected use, which is the use so far plus the recent daily rate times the time left. It SHALL read the existing measurements and SHALL NOT start a second monitor.

@trace spec:host-resource-quotas, order:3122-d2zv

#### Scenario: A project is on its way past its share

- **WHEN** two projects are active, the quota is not calm, and one project's projected use passes its share
- **THEN** that project's request is throttled and the other project's request is allowed

### Requirement: A single project is never limited by its percentage

When only one project is active its share SHALL be 100 percent, with no setting by the user. A request SHALL then be refused only because the resource itself is used up or cannot be read.

@trace spec:host-resource-quotas, order:3122-d2zv

#### Scenario: One project on a 16 GB laptop

- **WHEN** one project is active, nothing was configured, and it uses all of the resource's use so far
- **THEN** its request is allowed while the resource is under its safe total

### Requirement: Every refusal has one shape

Each refusal SHALL carry `state` (`throttled`, `exhausted` or `unknown`), `resource`, `scope`, `used`, `limit`, `unit`, `retry_after_s` or `resets_at` where one applies, and `instead`, one fixed sentence that says what the agent can do. A use that cannot be read SHALL be `unknown` and never zero.

@trace spec:host-resource-quotas, order:3122-d2zv

#### Scenario: A permission is missing

- **WHEN** a remote quota cannot be read because the sign-in lacks a permission
- **THEN** the state is `unknown` and the answer names the permission

#### Scenario: Waiting cannot help

- **WHEN** a project is over its disk share and nothing will free space by itself
- **THEN** the state is `exhausted`, not `throttled`, and `instead` names what can be freed

### Requirement: The host slows down before it refuses

For a resource that comes free by itself the host SHALL wait a short bounded time before it answers `throttled`, and SHALL lengthen `retry_after_s` with each refusal, with some randomness and a cap. It SHALL NOT repeat a remote change on its own.

@trace spec:host-resource-quotas, order:3122-d2zv

#### Scenario: A slot comes free while waiting

- **WHEN** a request meets a full slot that is freed five seconds later
- **THEN** the request runs and the agent sees no refusal

### Requirement: Disk use is judged per project

The host SHALL read free space on each request that states a size, and SHALL count use per project only when space is short. A project over its share SHALL be named with its largest folder. The judge SHALL delete nothing.

@trace spec:host-resource-quotas, order:3122-d2zv

#### Scenario: One project nearly fills a shared drive

- **WHEN** space is short and one of three projects holds most of it
- **THEN** the tray names that project, its use, its share and its largest folder
- **AND** in the first release every project's forge still starts

### Requirement: Idle costs nothing and only the operator changes a share

The host SHALL measure on a request or on a kernel event and SHALL add no timer. A share SHALL be changed only on the host. No tool on a lane's socket SHALL change one.

@trace spec:host-resource-quotas, order:3122-d2zv

#### Scenario: An agent tries to raise its share

- **WHEN** a forge calls any tool with a share or a limit as an argument
- **THEN** the share does not change
