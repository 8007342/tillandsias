## ADDED Requirements

### Requirement: Every forge has an input and an output folder
Every forge MUST have `/exchange/input`, read-only, and `/exchange/output`,
writable by the forge user. Both MUST belong to one project: no forge of another
project MUST be able to read or write them, unless the user picked the same input
folder for both. Input MUST be empty until the user picks a folder.

#### Scenario: Nothing picked yet
- **WHEN** a forge starts and the user has picked no folder
- **THEN** `/exchange/input` exists and is empty
- **AND** a file can be written in `/exchange/output`

#### Scenario: Two projects
- **WHEN** forges of projects A and B run and A writes to its output folder
- **THEN** B does not see the file

### Requirement: The user attaches a folder while forges run
Attaching and detaching MUST take effect in the project's running forges, without
root rights and without restarting them. The attached folder MUST be read-only for
every process in the forge, container root included, from the moment it appears.

#### Scenario: Attach to a running forge
- **WHEN** the user picks a folder while a forge of the project runs
- **THEN** its files can be read under `/exchange/input` in that forge
- **AND** a write there fails, also as container root

#### Scenario: Detach while in use
- **WHEN** a forge process has a file open in the input folder and the user detaches it
- **THEN** the user is told it is in use, and nothing is detached without their choice

### Requirement: Only the user chooses the folder
An agent MUST NOT be able to attach, change or name the folder. These MUST be
refused: the filesystem root, system folders, the user's home folder itself, any
path with a hidden part under home, and Tillandsias' own folders. The check MUST be
made on the resolved path, so a link cannot pass it.

#### Scenario: A link to a refused folder
- **WHEN** the picked folder is a link to `~/.ssh`
- **THEN** it is refused, and the reason names the rule

### Requirement: A result is saved only when it was read back
A result MUST be reported as saved to a destination only after the copy was flushed,
read back, matched by sha256 and renamed into place. Until then it MUST be reported
as local only. A result that is only local MUST NOT be deleted to free space.

#### Scenario: The drive is removed during a copy
- **WHEN** the drive goes away before the copy was read back
- **THEN** the result stays reported as local only, and is copied when the drive returns
