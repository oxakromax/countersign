# Security

Countersign handles secrets, so reports are very welcome.

## Reporting a vulnerability

Please report privately through GitHub: **Security → Report a vulnerability** in this repository. Do not open a public
issue. Write in English or Spanish. You will get an answer within a week.

Please include what an attacker needs (for example: network access only, the relay's data, a process running as the
same user on the PC, physical access to an unlocked phone), the steps, and what they gain.

## Scope

In scope: the `csign` CLI and agent, the Android and desktop apps, the Worker relay, the install scripts and the
protocol itself. The [threat model](docs/AMENAZAS.md) lists what the design already assumes an attacker can do; a way
around any of its guarantees is in scope.

Out of scope: attacks that need a rooted phone or root on the PC, denial of service by volume against
countersign.slimes.dev, and reports from automated scanners without a working scenario.

## Testing

Test against your own Worker (`worker/README.md`) and your own devices. Do not test against other people's mailboxes or
try to degrade countersign.slimes.dev.
