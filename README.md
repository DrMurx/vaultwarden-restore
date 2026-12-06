# vaultwarden-restore

Restores a [Vaultwarden](https://github.com/dani-garcia/vaultwarden) vault from a [restic](https://restic.net) backup into a throwaway local copy, on any machine with Docker, with nothing but a printed restore code and the master password. Once the copy runs, it restores further repositories whose codes are kept in the vault itself.

It is meant for the day the server, its admin's devices and the usual credentials are gone: no SSH key, no password manager, no configuration of the server is needed. Every tool comes from nixpkgs, pinned by this flake's lock.

## Start

On a machine with Docker (Linux, or a Mac with Docker Desktop, Rancher Desktop or similar):

```sh
docker run --rm -it -p 127.0.0.1:8443:8443 nixos/nix:<image tag> \
  nix --extra-experimental-features 'nix-command flakes' run github:DrMurx/vaultwarden-restore/<release>
```

`<image tag>` is a version of the `nixos/nix` image (e.g. `2.36.0`) and `<release>` a release tag of this repository (e.g. `v1`): print the ones last tested with your codes next to them. A newer release reads every older restore code. The machine needs at least 4 GiB of memory for Docker (see Restore code, Encryption). Options of the tool go after `--` (otherwise `nix run` takes them): e.g. another port with `… run github:DrMurx/vaultwarden-restore/<release> -- --port <port>`, published the same (`-p 127.0.0.1:<port>:<port>`). Then:

1. Paste the restore code: the armored text from `-----BEGIN AGE ENCRYPTED FILE-----` to `-----END AGE ENCRYPTED FILE-----` (from a QR scanner, or typed in). Nothing happens until the END line; spaces around the lines don't matter.
2. Enter the master password, once. It decrypts the code and logs `bw` in to the copy.
3. Pick a snapshot (the newest by default). The tool restores it, checks the database, removes two-factor login from the copy and starts Vaultwarden.
4. Pick the account to log in with, if the vault has several. The follow-up restores named in the code then run, one after the other, each asking for its snapshot. Ctrl-C ends a slow one and moves on; the vault keeps running.
5. Open `https://localhost:8443` (or the `--port`) in a **private browser window**, compare the certificate's SHA-256 fingerprint with the one printed, accept it, and log in with the master password alone. A browser that showed `https://localhost:8443` before (an earlier run, another tool on that port) may serve its cached web vault, and the login then fails: open a new private window, or force a full reload (Ctrl-Shift-R, Cmd-Shift-R on a Mac).

The tool ends in a shell inside the container with the tools on `PATH` and `bw` logged in to the copy. Once Vaultwarden runs, nothing stops it short of that shell: if `bw` can't log in, the follow-ups are skipped and the vault still runs. Leaving the shell stops Vaultwarden; `--rm` deletes the container and everything restored. Options: `vaultwarden-restore --help`.

## Cautions

- **Never point a Bitwarden app at the copy** (desktop app, browser extension, phone, a CLI outside the container). Switching an app's server logs it out of the real vault and drops its local copy. Use a private browser window.
- **Changes made in the copy stay in the copy.** It is not a way to edit the real vault.
- **The restore holds secrets** (the vault, the server's keys, whatever the follow-ups restore). Keep it inside the throwaway container.
- **The copy listens on all addresses inside the container,** so other containers on the same Docker network reach it too; run it where no other containers run, and publish its port on `127.0.0.1` only.

## Restore code

A restore code is a small text that tells `vaultwarden-restore` where one restic repository is and how to open it. There are two kinds of code, in the same format:

- **The envelope code** restores a Vaultwarden vault. It is self-contained (every value written out), encrypted with `age -p` (scrypt) and printed ASCII-armored, as a QR code and as text. The QR code holds the armored text, not the binary file, so any scanner yields text that can be pasted. It may name follow-up codes in the vault.
- **A follow-up code** is the notes of an item in the restored vault. Once the vault runs, the flake reads it through `bw` and restores it. Its secrets may be references to other items of the vault, so it never holds a copy of a password that is rotated elsewhere.

A repository kept in several places (a primary and a copy elsewhere) has a code per place: each place has its own address, login and, for a copy made with `restic copy`, its own repository password. An envelope code per place, each naming the follow-up codes of its own place, lets the whole restore run from whichever place answers.

### Syntax

- Printable ASCII (no tabs), one `KEY=value` per line, LF line ends; a CR before the LF is dropped (scanners and pastes add them).
- The key is `[A-Z][A-Z0-9_]*`; the value is everything after the first `=`, verbatim: no quoting, no escapes, no trimming, no variable expansion. A value never holds CR or LF.
- Empty lines and lines starting with `#` are ignored, except before the first line. An empty value is refused.
- The first line is `VWR_CODE=<format>`. This document is format `1`.
- The code is parsed, never sourced or evaluated. The flake **refuses** it, before it connects anywhere, on: a missing or different first line, a format it doesn't know (a higher one: "this code needs a newer vaultwarden-restore"), an unknown key or `KIND`, a key given twice (except `FOLLOWUP`), a key that doesn't belong to the repository's backend or to the kind of code, a missing required key, a secret given both as a value and as a reference.

### Keys

| Key | Required | Meaning |
|-----|----------|---------|
| `VWR_CODE` | yes, first line | Format version, `1` |
| `KIND` | yes | What the flake does with the restore: `vaultwarden` (find the one directory with `db.sqlite3`, check it, strip 2FA, serve it on `127.0.0.1`, leave `bw` logged in to it), `files` (restore, print the path), `git` (restore, clone the repository found at `INCLUDE`, run `git fsck`, print the newest commit). An envelope code is `vaultwarden`; a follow-up code is not |
| `NAME` | yes | A label, `[a-z0-9-]+`: shown in the output and the directory it is restored into |
| `REPO` | yes | The restic repository: `sftp://<host>:<port>/<path>` (no user: that is `ACCESS_ID`; as in restic, `/<path>` is relative to the login's home directory, `//<path>` absolute, `/.` the home itself; port 22 if none) or `s3:https://<endpoint>/<bucket>/<path>`. The backend follows from it |
| `ACCESS_ID` | yes | Who logs in: the SFTP user, or the S3 access key ID (`AWS_ACCESS_KEY_ID`) |
| `ACCESS_PASS` | yes | Its secret: the SFTP password (given to `ssh` through the flake's askpass helper; the only login method tried), or the S3 secret access key (`AWS_SECRET_ACCESS_KEY`) |
| `RESTIC_PASSWORD` | yes | The repository's password |
| `HOST_KEY` | `sftp` only, yes | The host's key as in `known_hosts` without the host field and without a comment (`ssh-ed25519 AAAA…`). Pinned with `StrictHostKeyChecking yes`; there is no prompt to accept another |
| `REGION` | `s3` only, yes | The region (`AWS_DEFAULT_REGION`) |
| `INCLUDE` | no (`git`: yes) | A path inside the snapshot: restore only this (`restic restore --include`); without it the whole snapshot |
| `FOLLOWUP` | no; envelope code only; may repeat | The exact name of a vault item whose notes hold a follow-up code. Restored in the order given, after the vault runs |

**References** (follow-up codes only): instead of `ACCESS_ID`, `ACCESS_PASS` or `RESTIC_PASSWORD`, a follow-up code may give `<KEY>_ITEM=<item name>` and, optionally, `<KEY>_FIELD=<field name>`. Without `_FIELD` the value is the item's login username (`ACCESS_ID`) or login password (the other two); with it, the item's custom field of that name. The item is found by its exact name and must be the only one with it; a missing item, a second one, a missing field or an empty value stops that follow-up. A resolved value obeys the same rules as one written in the code. An envelope code can't hold references: the vault isn't there yet.

Every repository is read with `--no-lock`: read-only logins refuse the lock file, and restic retries a refused write for 15 minutes before it fails. The newest snapshot is restored by default, whatever its host or paths: a repository is assumed to hold one backup set. The flake lists the snapshots and lets the user pick another. Each follow-up is restored on its own and its result reported; a failed one doesn't stop the others or the vault. Not in a code: the snapshot, the Vaultwarden version (the flake's own), anything about the envelope (printed in plain next to the codes).

### Encryption

An envelope code is encrypted with `age -p` (scrypt) and armored (`age -a`). The tool decrypts it with `age -d -j batchpass` and accepts age's default maximum work factor, 22. Memory doubles with each step of the factor (about 1 KiB × 2^factor), and so does the time: 18 (age's default) needs about 256 MiB, 20 about 1 GiB, 21 about 2 GiB and a few seconds, 22 about 4 GiB. Whoever holds a printed code can guess passphrases offline; the work factor is the cost of each guess, so choose it as high as the restore machine allows. **21 is the highest that fits the 4 GiB minimum**: 22 fails in a container limited to 4 GiB. Too little memory shows as `batchpass plugin: failed to read line: EOF`, not as an out-of-memory error. To encrypt with a chosen factor: `age -e -j batchpass -a` with `AGE_PASSPHRASE_WORK_FACTOR=<factor>` and the passphrase on `AGE_PASSPHRASE_FD` (age-plugin-batchpass(1)).

### Examples (dummy values)

An envelope code:

```
VWR_CODE=1
KIND=vaultwarden
NAME=vault
REPO=sftp://u100-sub1.example.net:23/.
ACCESS_ID=u100-sub1
ACCESS_PASS=…
HOST_KEY=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI…
RESTIC_PASSWORD=…
FOLLOWUP=restore config (primary)
```

The notes of the item `restore config (primary)`:

```
VWR_CODE=1
KIND=git
NAME=config
REPO=sftp://u100-sub2.example.net:23/.
ACCESS_ID_ITEM=backup reader config
ACCESS_PASS_ITEM=backup reader config
HOST_KEY=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI…
RESTIC_PASSWORD_ITEM=restic passwords
RESTIC_PASSWORD_FIELD=config
INCLUDE=/data/git/config.git
```

## What it does, and why

- **Restore:** `restic restore --verify` with `--no-lock` and `--no-cache`, so a read-only login is enough and nothing is cached.
- **Database check, on a copy:** `PRAGMA wal_checkpoint` first (in the first connection: closing the last connection merges the WAL into the database and deletes it), then `PRAGMA integrity_check`; anything but `ok` stops before anything is changed or started. Then counts and the newest item change: SQLite silently ignores a WAL that doesn't belong to its database file, so a newest change much older than the snapshot means recent changes are missing.
- **2FA:** every row of the table `twofactor` is deleted in the copy. Vaultwarden asks for no second factor when an account has none (`src/api/identity.rs`, `twofactor_auth`), and two-factor login is enforced by the server only: the vault's encryption depends on the master password alone (Bitwarden security whitepaper). YubiKey OTP, email codes and Duo would fail on a copy anyway. A member of an organisation with a 2FA policy loses that membership in the copy at login; the counts show such policies.
- **`config.json`** is renamed to `config.json.off`: settings saved in the admin panel override the environment.
- **HTTPS:** the web vault needs a secure context for the Web Crypto API. Vaultwarden serves a self-signed RSA certificate for `localhost` and `127.0.0.1`, made per run (Rocket can't use an ECC key).
- **Environment of the copy:** no sign-ups or invitations, scheduled jobs off (`JOB_POLL_INTERVAL_MS=0`: no trash purge, no emergency-access grants), no icon downloads, no mail, push or admin token. It listens on `0.0.0.0` inside the container; publish the port on `127.0.0.1` only.
- **SFTP:** the password reaches `ssh` through an askpass helper (`SSH_ASKPASS_REQUIRE=force`, no tty needed); the host key from the code is the only one accepted (`StrictHostKeyChecking yes`), and no other login method is tried.

## Versions

Vaultwarden and restic read data of older versions, not of newer ones: the lock of this flake must be at least as new as the server whose backups it restores. Move the lock (and test) before upgrading the server.

## Development

`nix flake check` runs the parser and reference tests (`tests/parse-test.sh`, with a stub `bw`, no network) and shellcheck on every system; the package itself builds on Linux.

## License

MIT, see `LICENSE`.
