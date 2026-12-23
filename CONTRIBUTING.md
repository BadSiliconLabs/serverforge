# Contributing to serverforge

Thanks for helping. A few things make a contribution easy to accept.

## Before you start

- For a bug, open an issue with the output of `sudo ./setup.sh -c config.env -n --json` (remove
  anything private: domains, keys, addresses you don't want public) and your distribution.
- For a new module or a big change, open an issue first, so we can agree on the shape.

## Making the change

- How the code is organised and the rules it follows (modules, helpers, dry runs, secrets, errexit)
  are in [AGENTS.md](AGENTS.md), section "Changing the code". They apply to people too.
- Run the tests: `tests/run_all.sh` (shellcheck, syntax, every test). Add or update the test for what
  you change. Tests run against mocks in temporary folders and must not change the machine.
- Anything destructive or service-starting should also be tried on a throwaway VM.
- Note user-visible changes in `CHANGELOG.md` under "Unreleased".

## License of contributions

serverforge is licensed under the GNU AGPL-3.0-or-later with an attribution term (see LICENSE and
NOTICE). By opening a pull request you agree that your contribution is licensed under the same
terms, and that you have the right to contribute it.
