# Security policy

serverforge runs as root and configures SSH, the firewall and network-facing services, so security
reports are taken seriously.

## Reporting a vulnerability

Please **do not open a public issue**. Report it privately through GitHub: on the repository page,
**Security > Report a vulnerability**. Include what is affected (module, setting, file), how to
reproduce it, and what an attacker could do.

You will get an answer, and a fix will be released before details are made public. Credit is given
in the release notes unless you prefer otherwise.

## Supported versions

Only the latest release gets security fixes. Re-running a newer serverforge on a server is the way
to apply them (runs are idempotent).

## Scope

In scope: anything serverforge writes or runs (configs it generates, permissions of files it creates,
secrets handling, firewall and binding defaults, the dashboard). Vulnerabilities in the software it
installs (Jellyfin, Nextcloud, Docker, ...) belong to those projects, unless serverforge configures
them insecurely.
