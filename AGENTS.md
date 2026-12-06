# AGENTS.md

Guidance for AI coding agents working in this repository. `README.md` is what the tool does and the specification of the restore code; read it first.

## What this repository is

A public, generic Nix flake: `nix run` in a throwaway `nixos/nix` container restores a Vaultwarden vault from a restic backup with a printed restore code and the master password, then the follow-up restores whose codes live in the vault. It runs in an emergency, on a machine that has nothing else: every change is judged by whether it still works then, for someone under stress, from paper.

## Rules

- **Generic, no trace of any one setup.** No host names, accounts, bucket or repository names, item names, paths or people of a real deployment: not in code, tests, examples, comments or commit messages. Examples use `example.net`, `example.com` and dummy values.
- **No real secrets, ever,** not even encrypted: no real restore code, password, key or vault data in the repository, tests or fixtures. Tests generate dummy values.
- **The README's "Restore code" section is the format's specification.** Code, tests and README change together. A change that an older tool can't read (a new key, kind or meaning) is a new format: bump `VWR_FORMAT` in `lib.sh` and the format number in the README, and say what changed. Codes on paper live for years, so a new format must keep reading the old ones: the parser reads one format today (`parse_code` checks the first line against `VWR_FORMAT`), so the first new format also makes it accept a set of formats and validate each code by its own. Relaxing a rule (accepting what format 1 refuses) is a new format too: an older tool would refuse such a code. Never break format 1.
- **Refuse rather than guess.** The parser refuses anything the format doesn't allow, before any connection; it never sources or evaluates a code. Keep it that way.
- **Secrets stay out of sight:** no secret (a password, a key, an access ID) in messages, logs, files on disk or command lines (`argv` is visible to every process); pass them through pipes, file descriptors, or the environment of the restic process and what it starts (ssh, the askpass helper), as the code does now. Messages name line numbers, keys and non-secret names (a `KIND`, a `NAME`, an item or field name), never a secret. The test "no values in messages" guards this. Exception, inherent to restic: the SFTP user name is part of the repository URL on restic's and ssh's command line.
- **Once Vaultwarden runs, never exit on a failure:** exiting stops the copy, and `docker run --rm` deletes the restore. Warn and carry on to the final shell. `set -e` doesn't apply inside functions or subshells called from `if` or `||`: check every step there by hand.
- **Read-only against the backup:** every restic command keeps `--no-lock` and `--no-cache`; nothing writes to a repository or to the real vault. The copy's port is published on `127.0.0.1` only; inside the container it listens on all addresses (README, Cautions).
- **Versions:** the lock must be at least as new as the servers whose backups are restored (Vaultwarden and restic read older data, not newer). Moving the lock is a deliberate change: name the Vaultwarden and restic versions before and after in the commit message.
- **Dependencies:** only from nixpkgs, through the lock. No downloads at run time beyond what `nix run` fetches.

## Working

- `nix flake check` runs the parser and reference tests (`tests/parse-test.sh`, a stub `bw`, no network) and shellcheck on every system; run it before every commit. `nix fmt` formats the Nix files.
- The package builds on Linux only (`x86_64-linux`, `aarch64-linux`); on a Mac, build and run it in a `nixos/nix` container.
- A run against a real backup needs real credentials and is done by the owner, not by an agent. Running Docker, `nix run` of the tool or anything that listens on a port needs the owner's OK first, also against dummy repositories.
- **Commits:** show the diff and commit after the owner's OK; push only when asked. Messages carry no links to sessions, tickets or systems the public can't open (a `Co-Authored-By` line is fine).
- Comment why code looks the way it does (a tool's quirk, a security reason), next to the code; no comments that restate it.
- Keep `README.md` short and usable from a printout: the start command, the steps, the cautions, the format.
