---
name: serverforge
description: Set up, harden or change a Linux server with serverforge on the user's instructions (SSH hardening, firewall, Docker, NAS, media stack, VPN, Nextcloud, Immich, backups, the Anvil identity). Use when the user asks to set up, provision, harden or reconfigure a server or VPS with this repository, or asks what serverforge would change.
---

# Operating serverforge for a user

The full rules are in `AGENTS.md` at the repository root, section "Operating a server". Read it
before the first run in a session. In short:

1. Learn what the modules do and which settings they read:
   `sudo ./setup.sh --list --json`, and `config.example.env` for every option.
2. Write `config.env` from what the user asked for (`chmod 600`). Add nothing they did not ask for.
3. Dry run: `sudo ./setup.sh -c config.env -n --json > plan.json`. Show the user the plan and each
   module's `changes` in plain words, and name every hard stop that applies (RAID erases disks; SSH
   changes on the machine you are connected through; anything published to the LAN or internet;
   reboots; the Anvil rename and zsh login shell on a machine already in use). On a machine serverforge
   already manages, run `sudo ./setup.sh --drift --json` too: files listed there were edited by hand and
   the real run would put them back, so name them and ask.
4. Wait for the user's explicit go for that plan. Then: `sudo ./setup.sh -c config.env -y --json > report.json`.
5. Report `modules`, `failed` (with `output_tail`), `manual_steps` word for word, and
   `reboot_required`. After SSH changes, prove a fresh SSH login works before you finish.

Never paste generated passwords into the chat unless the user asks for that one; point to the
root-only file instead. Never set `RAID_I_UNDERSTAND_DATA_LOSS="yes"` without the user naming the
disks and confirming they may be erased.
