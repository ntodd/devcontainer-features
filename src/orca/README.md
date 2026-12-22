
# Orca runtime (orca)

Runs the container's own headless Orca runtime (orca serve), installing and updating Orca on every start, so a new Orca release takes a restart rather than an image rebuild. Its pairings, repos, sessions, worktrees and install are kept in a volume, so they survive a rebuild.

## Example Usage

```json
"features": {
    "ghcr.io/ntodd/devcontainer-features/orca:1": {}
}
```

## Options

| Options Id | Description | Type | Default Value |
|-----|-----|-----|-----|
| version | Orca version to run. 'latest' tracks GitHub releases, which is what the desktop app auto-updates to; pin one (1.4.256 or later, say 1.4.317) to hold it. ORCA_VERSION overrides it at runtime. | string | latest |
| port | Port the runtime listens on inside the container. ORCA_SERVE_PORT overrides it at runtime. | string | 6768 |
| pairingAddress | Address clients reach the runtime at, advertised in pairing offers. Empty uses TS_HOSTNAME (a Foreman environment's tailnet name), else 127.0.0.1. ORCA_PAIRING_ADDRESS overrides it at runtime. | string | - |

## How it works

Orca isn't baked into the image. On every container start, `orca-serve` (the
feature's `postStartCommand`):

1. Installs or updates Orca in `~/.local/share/orca-runtime/<version>` (in the
   feature's volume, see State and rebuilds), verified against the release's
   sha256, with `current` pointing at the active one. It tracks the latest
   release, which is what the desktop app auto-updates to, so a new Orca
   release takes a restart rather than an image rebuild. This is Orca's
   server build (x64 and arm64), which has its own Node and no desktop app:
   about 180 MB, and no X or GTK libraries in the image. Releases have one
   since 1.4.256, so that's the oldest version you can pin.
2. Starts `orca serve --supervise`, which restarts the server if it dies, and
   waits until it's serving.

Updates only take effect while nothing is serving. One found while the runtime
is up is staged and taken on the next start, so the server and the CLI agents
call are always the same build. If GitHub can't be reached, or a download fails
its checksum, the installed version keeps serving. Downgrades are refused unless
`ORCA_ALLOW_DOWNGRADE=1`, because newer builds migrate profile state that older
ones can't read. The two newest versions are kept: current plus one to roll back
to.

A paired desktop can also update the server itself, on x64 with Orca 1.4.311 or
later. That build runs from `.orca-remote` in Orca's profile, and Orca starts
whichever is newer, that one or `current`. So a pinned version holds what the
feature installs, but not what a client updates to. The CLI on PATH is
`current`'s until the next restart installs the release the client moved to.

The feature also:

- sets `init: true`. **This is required, not optional.** orcad's instance lock
  treats an unreaped zombie orcad as still alive, so without an init the runtime
  can never restart after orcad dies, and `--supervise` gives up after six tries.
- puts `orca` and `orca-ide` on PATH for agents
- installs the `orca-cli` and `orchestration` Orca skills for Claude Code and
  Codex whenever the active version changes

## Pairing

In a Foreman environment, the environment's page has **Pair a desktop** and
**Pair a phone** buttons (see below). Elsewhere, ask for an offer over SSH:

```bash
code=$(ssh <user>@<host> orca-serve --pair desktop | grep -o 'orca://pair?code=[^"]*')
orca environment add --name <name> --pairing-code "$code"
```

`orca-serve --pair desktop|mobile` asks the running server for an offer
(`orca pair`) and prints it as one line of JSON on stdout
(`{"value": "orca://pair?code=…", "qr": false, "note": "…"}`; `qr` is true for
a phone, whose app scans the same URL as a QR code). Nothing restarts: agents,
terminals and paired clients carry on. If nothing is serving, it starts the
runtime first. An offer that hasn't been used is the same one next time.

Offers name the address the runtime started with, so this works from an SSH
session, which doesn't have the container's `TS_HOSTNAME`.
`ORCA_PAIRING_ADDRESS` puts another one in a single offer.

The code is a bearer secret. `--pair` prints it to stdout only, and it's never
in `~/orca-serve.log`.

To see or remove paired clients, use Orca's CLI in the container:

```bash
orca pair devices
orca pair revoke <id>
```

### Foreman

The feature installs a Foreman connect hook at
`/usr/local/share/foreman/connect.d/orca`. Foreman finds it when the environment
comes up and lists its actions on the environment's page; running one shows the
offer, with a QR code for a phone, to the environment's owner. Outside Foreman
nothing reads it.

## Restarting

`orca-serve --restart` replaces the server, taking any staged update. Terminals
and the agents in them keep running, in a process of their own that the new
server takes over, including when the restart moves to a newer Orca. The version
they were started from stays installed until they end. It works from one of
those terminals as well.

A **structured chat** isn't a terminal: the server runs it, so a restart
interrupts it. Orca resumes it afterwards, or offers to, depending on
**Settings → Chat UI → Behavior** in the desktop app.

`orca-serve --restart --all` stops the terminals too, for a runtime that's stuck.
So does rebuilding or restarting the container. If the server has died and the
terminals haven't, `orca-serve` starts a new one for them.

A restart keeps the port, the pairing address and the `ORCA_VERSION` Orca was
last started with, so it does the same thing from an SSH session as from the
container. Set `ORCA_SERVE_PORT`, `ORCA_PAIRING_ADDRESS` or `ORCA_VERSION` on the
command to change one. If whatever has the port isn't a server it recognizes,
`--restart` fails and stops nothing.

Use these rather than `pkill -f <path>` over ssh: that pattern is on the ssh
shell's own command line, so it kills your session too.

## State and rebuilds

A rebuild discards `$HOME` unless the repo mounts it as a volume, and with it
Orca's keypair and paired devices, so every client would have to pair again,
and the worktrees Orca made in it, with any work not pushed. So
the feature mounts a volume of its own per environment,
`orca-state-${devcontainerId}`, at `/var/lib/orca-feature`, and `orca-serve`
keeps Orca's state there, in a directory only the remote user can open (0700),
with links at the paths Orca and its CLI use:

| In `/var/lib/orca-feature` | Linked from | |
|---|---|---|
| `<user>/config` | `~/.config/orca` | Orca's profile: the E2EE keypair, paired devices, the runtime's id, repos, worktrees and sessions |
| `<user>/data` | `~/.orca` | Orca's credential directory |
| `<user>/runtime` | `~/.local/share/orca-runtime` | The runtime install, so a rebuild doesn't download it again |
| `<user>/workspaces` | `~/orca/workspaces` | The worktrees Orca makes, in its default worktree directory |
| `machine-id` | `/etc/machine-id` | See below |

Orca is given the profile's real path (`ORCA_USER_DATA_PATH`); it has no such
setting for `~/.orca`, which is why that one is a link. The mount point lets
anyone create in it, like `/tmp`, because the remote user's uid can change
after the image is built (`updateRemoteUserUID`).

**Worktrees.** Orca has no setting for its worktree directory that the feature
can pass it either. A host with no worktree directory of its own (the host's
override in Orca's settings) uses `~/orca/workspaces`, so that's where the
link goes; the rest of `~/orca` stays in `$HOME`. Orca resolves the link when
it makes a worktree, so Orca and git list it at its path in the volume,
`/var/lib/orca-feature/<user>/workspaces/<repo>/<name>`, which a rebuild
keeps. A host override is used as it is, and survives a rebuild only if it
points into a volume.

After a rebuild a paired client reconnects without pairing again, and its
repos, sessions and worktrees are still there.
Rebuilding keeps the volume; removing the environment (`docker compose down
-v`, or destroying it in Foreman) removes it.

**Machine ID.** Orca seals the credentials it saves (integration API keys and
tokens) with a key mixed with `/etc/machine-id`. An image may not have one, and
one that a package generated changes whenever its layer is rebuilt, after which
saved credentials would no longer open. The feature makes an id if there's
none, and keeps it at
`/var/lib/orca-feature/machine-id` instead, with `/etc/machine-id` a link to
it: a new volume starts with the image's copy and keeps it from then on.

**Moving in.** The first start with the volume moves state already in `$HOME`
into it once, so a repo whose `$HOME` is a volume keeps its pairings. If the
volume already has a profile, the volume's wins, and the one in `$HOME` is set
aside as `~/.config/orca.before-volume-<time>`; `orca-serve` says where.

**Without the volume.** If nothing is mounted at `/var/lib/orca-feature`, or
the remote user can't make its directory there, `orca-serve` says so in one
line and keeps the state in `$HOME`, as before.

**Stale state.** A rebuilt container finds whatever the last one's runtime
left in the profile. When nothing is serving, `orca-serve` treats all of it as
stale: it kills orphaned runtime processes, removes the `Singleton*` files,
`orcad.lock` and `o-*.sock`, and starts the supervised runtime with `--force`,
so the supervisor's give-up record (6 failures in 15 minutes) from the old
container doesn't stop the new one.

**Coming from 1.3 or earlier.** Those versions ran Orca's desktop AppImage. The
first start on 1.4 replaces it with the server build and deletes the AppImage
versions, with the orcad they put in the profile. Pairings, repos, worktrees and
saved credentials stay.

## Runtime overrides

Environment variables override the options at runtime:

| Variable | |
|---|---|
| `ORCA_VERSION` | Version to run (empty or `latest` tracks the latest release) |
| `ORCA_SERVE_PORT` | Port |
| `ORCA_PAIRING_ADDRESS` | Address in pairing offers |
| `ORCA_ALLOW_DOWNGRADE=1` | Allow moving to an older version |
| `ORCA_STATE_VOLUME` | Where the state volume is mounted; empty keeps Orca's state in `$HOME` |

## Foreman environments

Leave `pairingAddress` empty: the runtime advertises `TS_HOSTNAME`, the
environment's tailnet name, and Foreman's userspace tailscaled delivers tailnet
connections to the runtime's port. Use one port (the default 6768) everywhere,
since each environment has its own tailnet address. If a client can't resolve
short MagicDNS names, set `pairingAddress` to the `<slug>.<tailnet>.ts.net` FQDN.

## Known limits

- **No browser panes, dictation or web client.** Those are in the desktop app.
  Agents can use a browser the image has, for example Playwright's. The
  libraries earlier versions of this feature installed are gone, so install a
  browser's own with `playwright install --with-deps`.
- **No phone push notifications from a headless runtime** (stablyai/orca#24932).
  In-app status and desktop notifications work.
- **Debian and Ubuntu images only** (apt).
- **Per-terminal memory caps** (`ORCA_TERMINAL_MEMORY_MAX`) need systemd, which
  containers don't have. Use container memory limits.


---

_Note: This file was auto-generated from the [devcontainer-feature.json](https://github.com/ntodd/devcontainer-features/blob/main/src/orca/devcontainer-feature.json).  Add additional notes to a `NOTES.md`._
