# Changelog

## v0.4.3 (2026-12-20)

### Fixes

- display Colima Siesta as the product name and keep the siesta command

## v0.4.2 (2026-12-20)

### Fixes

- request background QoS for scheduled checks and their subprocesses

### Other

- measure E-core use and document the scheduling trade-off

## v0.4.1 (2026-12-20)

### Fixes

- compare Apple silicon probe costs against Siesta v0.4.0
- share host scans and batch Docker Engine observations over Unix sockets

### Other

- highlight faster checks and shutdown safeguards in v0.4.1

## v0.4.0 (2026-12-20)

### Features

- stop Colima profiles after sustained container inactivity and verify shutdown

### Fixes

- detect connected Docker clients by their macOS socket peers
- handle help and version flags without running a VM check

### Other

- verify Colima shutdown confirmation and failure handling

## v0.3.0 (2026-11-06)

### Features

- add --force to stop every profile that is idle right now

### Fixes

- check the program the plist names instead of ~/.local/bin

## v0.2.1 (2026-11-06)

### Fixes

- keep the agent on the invoked path, not the resolved Cellar path

## v0.2.0 (2026-11-05)

### Features

- let the agent run an installed binary in place

### Other

- derive the version from conventional commits
- link the technical record and the article on why the VM is stopped
- use home-relative paths in the status example
- describe the layout, unknown probes and the Login Items switch
- command types, protocol-backed backend and store, checker selftest

