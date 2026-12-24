# Security Policy

## Reporting a vulnerability

Please do not open a public issue for security problems.

Report vulnerabilities privately through GitHub's private vulnerability reporting:
open https://github.com/lynjsx/lyn-erlang/security/advisories/new (or the **Security** tab of
the repository, then **Report a vulnerability**).

Include the affected version or commit, a description of the problem, and steps or a
proof of concept to reproduce it. We aim to acknowledge reports within 5 working days,
and to agree a disclosure date with you once a fix is ready.

## Supported versions

| Version | Supported |
|---------|-----------|
| 0.3.x   | Yes       |
| 0.1.x   | No        |

## Scope

This policy covers the Erlang/OTP package `lyn` (`src/`, `include/`, `c_src/`, the `lyne` CLI in `bin/`),
and the browser runtime in `runtime/`. Editor plugins are in [lynjsx/lyn-editors](https://github.com/lynjsx/lyn-editors).
The apps in `examples/` are demos: some of them sign every visitor in as a made-up user.

[docs/security.md](docs/security.md) says what Lyn protects by itself, what it needs from you, and what it leaves out.
