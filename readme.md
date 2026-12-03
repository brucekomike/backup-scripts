# backup scripts
bash scripts to automate backup process

## config tree

**Site configs are never committed to this repo.** `conf` is a symlink into a
site-managed tree outside the checkout (e.g. `../.nodes`), and `zz-backup` points
at the snapshot store the same way; both targets are gitignored. The tool ships
generic; the host groups, their READMEs (payload sizes, parked `.conf.disabled`
hosts, known gaps) and any site-specific exclusion rules live in the conf tree,
where the site can version them privately. Site-specific `%volumes` exclusions go
in `conf/.volume-exclude` and site-specific benign rsync denials in
`conf/.benign-paths` (`glob<TAB>reason` per line); the shipped code carries only
generic rules, and the tool applies the union of both sources.

## usage
```
./lnmp-full.sh [-s|--silent] [-n|--dry-run] <target> [<target>...]
```
A target is `conf/<name>.conf`, a `conf/<name>` file, or a `conf/<name>/` group.
A bare name with no slash is resolved too: the single host if exactly one group has
`<name>.conf`, the group if `conf/<name>/` exists and no config carries that name. If
a bare name is **both** a group and a host, it is refused with exit 2 and both
addresses are printed, because the two readings differ by the whole group's blast
radius and branch order must not decide which one a remediation run gets. Say what
you mean: `group/` or `conf/group` for the group, `group/host` for the host.
`all` means every config in every group under `conf/`, in sorted order —
so the whole fleet is one command:

```
./lnmp-full.sh -s all      # every group, unattended
```

### flags
- `-s`, `--silent`: run unattended — skip opening the config file in nano and
  assume "Y" for all prompts. Fails fast if no config file/group exists for the
  target. A host that cannot be reached or has no `rsync` is skipped and named in
  the summary instead of aborting the other twenty, because at 3 a.m. one dead
  node must not cost the fleet its snapshot.
- `-n`, `--dry-run`: ask rsync what it *would* transfer and take no dump. `%mariadb`
  and `%om-ct` are skipped (the first stages a file on the remote host, the second
  runs scripts there). The local snapshot folders are still created — rsync will not
  receive into a directory that does not exist — so use a disposable store:
  `BACKUP_ROOT=/tmp/dry-run ./lnmp-full.sh -n -s all`.

A config file can contain regular directories (one per line), root-elevated
paths and special flags:
- `sudo /abs/path`: capture a path the login user cannot read, with the remote
  rsync running as root (`--rsync-path="sudo -n rsync"`). The copy lands under
  `<snapshot>/sudo/<abs/path>` so a restore can tell privileged files from
  ordinary ones. This lowercase form is the only one the parser consumes —
  `#SUDO` stays inert comment — and an active line that looks like the
  directive but is malformed (uppercase, relative path) aborts the run rather
  than silently matching nothing. Directories are the contract; single files
  work too (the helper branches on `test -d`). Every conf that uses it is
  pre-flighted with `ssh <host> sudo -n true`, and each conf reports
  `parsed N / root-captured M / declined K`: a conf whose lines were parsed but
  never ran fails the run, because that is the signature of a parser that never
  reached the directive.
- `%mariadb`: run the mariadb dump steps for that host. When the remote login
  user has passwordless `sudo`, the dump runs as OS root over the unix socket —
  `root@localhost` with the `unix_socket` plugin needs no password — so a plain
  `[Y/n]` is enough and `--silent` works too. Otherwise it falls back to
  `mysqldump -u root -p` and always asks for manual confirmation, even in silent
  mode (because the password must be typed in manually).
- `%postgres [container]`: stream `pg_dumpall` for the whole cluster into
  `<snapshot>/postgres/<label>-pgall.sql`. With a container name the dump runs
  `docker exec <container> pg_dumpall -U "$POSTGRES_USER"` — the role always comes
  from the container's own environment, never from a literal, because hosts run
  whatever role their image created and `-U postgres` fails on any image that did
  not create it. `docker` is used directly where the login can reach the socket
  and through `sudo -n` where it cannot. With no container name the dump runs as
  the `postgres` OS user (`sudo -n -u postgres pg_dumpall`), for a cluster installed
  on the host — e.g. a PGDG datastore pair where the `postgres` peer role is the
  superuser and the application name is a *database* whose owning role is **not** a
  superuser, so `-U <app>` would be rejected by the probe below rather than silently
  omitting that database. The dump is piped through ssh,
  so nothing is staged on the production host, and it is only kept if it ends
  with pg_dumpall's `-- PostgreSQL database cluster dump complete` line — a
  truncated dump restores cleanly and quietly loses everything after the cut,
  which is worse than absent.
  A role that is not a superuser is rejected rather than trusted: `pg_dumpall`
  skips unreadable databases and still exits 0. A dump that fails to land is a
  **real gap**, not a partial: nothing else in the run covers that database.
- `%volumes [name-glob ...]`: archive each **docker volume** of that host into
  `<snapshot>/docker-volumes/<name>.tar.gz`, plus a `volumes.txt` manifest giving
  name, bytes, member count and mountpoint (or the reason it was not taken). The
  data is read on the far side as `sudo -n tar -C <mountpoint> -czf - .` and
  streamed straight into the store over the same ssh connection, so nothing is
  staged on the production host and nothing lands under `/root` — the store is the
  only copy. No container and no helper image is involved: a fleet may have no
  Docker Hub egress and no registry token on any node, so an image-based
  method cannot be assumed to work, and the mountpoint is readable through passwordless sudo
  anyway. Volume names come from `docker volume inspect`'s `Mountpoint`, never
  from assembling `/var/lib/docker/volumes/<name>/_data`, because that guess is
  wrong on any host with a non-default graph root. Existence is tested
  **privileged**: `/var/lib/docker/volumes` sits under a 711 parent, so an
  unprivileged `[ -d ]` answers "absent" for volumes holding 25 GB.
  Failures are per-volume and skip-and-continue: one unreadable volume cannot
  abort the run and cannot destroy the archives already taken, which is exactly
  what the `set -e` + EXIT-trap-cleanup reference implementation did. Any volume
  that was listed but not archived is a **real gap** (exit 2) naming itself.
  A filter that matches **none** of the host's volumes is the same class of gap and
  not a clean run: `%volumes nextcloud-dat` (underscore mistyped as a hyphen) on a
  host with five volumes archives nothing, so it names the filter, reports that it
  matched `0 of 5`, prints the host's actual volume names to correct the typo with,
  writes a `FILTER-MISS` line to `volumes.txt` and exits 2. The consumption proof
  cannot catch this one — the directive *did* parse and run — so the zero-archive
  case has to be reported where it happens. A host that genuinely has no volumes
  and no filter stays exit 0, and a `docker volume ls` that *fails* is an unknown
  volume set, never an empty one.
  The volume-exclude rules (`lib/.volume-exclude` for generic rules plus the
  site overlay `conf/.volume-exclude`) carry name globs that are never archived
  (live database datadirs whose consistent capture is `%postgres`, and multi-GB
  volumes that are mostly crash dumps); excluded volumes stay *named* in the
  manifest rather than disappearing. A conf states that intent with a
  `#HAND-ONLY <volume-name>` marker line, and the two must agree in BOTH directions
  — `tests/volumes-handonly.sh` fails if a marker has no rule (conf/behaviour drift:
  a conf claimed a live datadir was a hand-only fallback while `%volumes`
  cold-copied it on every run of the directive) or a rule has no marker
  (an exclusion no conf claims is data quietly leaving scope).
- `%om-ct`: run the om-ct backup steps (back up and download ct configs
  and volumes) for that host.

## exit codes
`0`, `1` and `2` are different claims about the backup, and the run always says
which one it is applying in its closing report.
- `0` — every host ran, every configured path transferred completely, and every
  rsync permission denial ended up in one of the classified lists below.
- `1` — documented partial. Some hosts captured data and the run lost only
  things that are named and accounted for: a denial already captured as root
  under `<dest>/sudo/`, a denial benign by rule (`lost+found`, live database
  datadirs, `.cache`), a path the operator declined at the prompt, or
  **a host that was unreachable**. An unreachable host is reported under *real
  gaps*, never as coverage and never as benign — nothing was captured there and
  nothing was classified — but it does not zero a fleet run on its own, because
  one transient ssh reset at 3 a.m. must not destroy twenty-three hosts' worth
  of snapshot.
- `2` — hard failure. `NO` host produced any data; or a real gap (a denied path
  no root capture covers); or a failed root capture; or a failed dump; or a
  `%volumes` filter that matched none of the host's volumes; or a non-permission
  rsync error; or an `rc=23` that reported no denial at all (unattributed); or a
  malformed conf line; or a conf that listed a directive the parser never consumed;
  or a target name that is both a group and a host (see *config group*). A run never
  ends green on missing data.

## tests
```
tests/run.sh        # or individually: tests/volumes-filter.sh,
                    #                tests/volumes-handonly.sh,
                    #                tests/resolve-config.sh
```
All three suites are hermetic: they run the real `lnmp-full.sh` against `tests/stub-ssh`
over a local directory tree, a fixture `conf/` in `$TMPDIR`, or the static conf/rule
pairing itself. No fleet host
is contacted and no store is written, so they are safe to run any time. They exist
because two shipped defects were silent-green — a `%volumes` filter matching nothing
returned 0 with no manifest, and a bare target that was both a group and a host took
the group — and because a hand-only claim written only in prose drifted from what the
tool did; each case here **fails on the code before that fix**, so the suite
pins the behaviour rather than the rewrite.

## config group
instead of a single `conf/<host>.conf` file, create a `conf/<host>/` folder
containing multiple `*.conf` files. All of them are executed (in sorted order),
effectively running the group of configs for the host. Note what that layout costs:
if the folder and a config inside it share a name (`conf/group/group.conf`),
the bare word `group` addresses both, and it is refused with exit
2 rather than resolved by whichever branch happens to come first — see *usage*.

## backup destination
The store is `$BACKUP_ROOT` (absolute), defaulting to the **main checkout's**
`zz-backup` — resolved through `git worktree list`, not the working directory, so
launching a run from a linked worktree cannot strand a snapshot inside a checkout
that gets pruned. That is what happened to the 2026-11-20 full run (29 GB landed in
a disposable Orca worktree). Override it with `BACKUP_ROOT=/path ./lnmp-full.sh ...`
to put snapshots on a mounted store. `zz-backup/` is gitignored, so nothing in the
store is ever committed.

- single file: `conf/bk-401.conf` → `$BACKUP_ROOT/backup-bk-401-YYYYMMDD/`
- group: `conf/oss/ossmedia.conf` → `$BACKUP_ROOT/oss/backup-ossmedia-YYYYMMDD/`
  each config group gets its own subfolder under `$BACKUP_ROOT/`.

## scheduled (unattended) runs
`bin/backup-scheduled.sh` is the cron entry point: it loads a `PATH`/`HOME`/`TZ`
that cron does not provide, finds an ssh agent that actually holds an identity
(cron never inherits `SSH_AUTH_SOCK`; the fleet key is expected to be
passphrase-free, so the operational risk is an agent that is running but
empty, not a locked key), refuses to overlap a run that is
still going, and logs to `$BACKUP_ROOT/logs/`. It exits with `lnmp-full.sh`'s
status, not `tee`'s.

`bin/install-cron.sh` writes the managed block into the user's crontab and changes
nothing else in it:

```
bin/install-cron.sh --once 2026-11-23 20:00        # one run, today only
bin/install-cron.sh --daily 20:00                  # recurring
bin/install-cron.sh --remove
```

cron has no year field, so `--once` installs `0 20 23 11 *` (which repeats every
year) and passes `--on 2026-11-23` to the wrapper, which exits 0 on any other date.
Cron fires on the machine's local zone — Asia/Shanghai, CST +0800, no DST — so the
clock in the crontab is the clock on the wall. Missed runs are **not** replayed
(`anacron` is inactive here), so the laptop has to be awake; a suspended machine
simply has no backup that night.

There is **no retention policy**. Every run writes a new dated directory and nothing
deletes an old one, and because the folders are separate trees rather than
hard-linked increments, a `--daily` schedule costs roughly the full payload again
each night (~25 GB). Settle retention — or switch the store to
`rsync --link-dest` increments — before making the entry recurring.


## ssh host name
the ssh host is derived from the config file name (without the `.conf` suffix).
- single file: `conf/bk-401.conf` → ssh host `bk-401`
- group: `conf/myhost/db1.conf`, `conf/myhost/db2.conf` → ssh hosts `db1`, `db2`

## presets
```
# gitlab
/var/opt/gitlab/backups
# web root
/opt/www
/var/www
# nginx
/etc/nginx
```