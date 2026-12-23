---
name: Bug report
about: Something serverforge did wrong, or failed to do
labels: bug
---

**What happened**

**What you expected**

**How to reproduce**
- Distribution and version:
- serverforge version (`./setup.sh --version`):
- Modules (`MODULES=`) and the settings involved (remove secrets, domains and addresses you don't want public):

**Output**
The dry run report, `sudo ./setup.sh -c config.env -n --json`, and the part of
`/var/log/serverforge.log` around the failure.

Security problems: please report them privately instead (see SECURITY.md).
