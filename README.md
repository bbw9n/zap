# zap-zig

A small model of Zap, the source control system described in
[Redesigning source control at Anthropic](https://www.anthropic.com/engineering/redesigning-source-control),
written in Zig. It is a teaching implementation, but it runs on real
files, and each piece maps to a component in the post, and the two lanes
(metadata and content) are kept separate the way the post describes.

Targets **Zig 0.17.0**. The core has no dependencies; the TUI uses [libvaxis](https://github.com/rockorager/libvaxis).

```
zig build run     # end-to-end walkthrough, prints what happens at each step
zig build test    # unit + integration tests, including a multi-threaded landing test
zig build tui     # browse history, diff/blame, and watch agents land live (r)
zig build         # everything, including the zap command in zig-out/bin
test/e2e.sh zig-out/bin/zap   # the real programs together, including a mount
```

## Using it on files

```
zap serve ~/zap-data &                 # one server per data directory
mkdir work && cd work
zap checkout ~/zap-data                # or: zap checkout ~/zap-data svc docs
zap status
zap commit "what changed"
zap land                               # all your commits, or none on a conflict
zap sync                               # move to the latest main, keeping your work
zap resolve svc/f.txt                  # after fixing a file that sync marked C
zap log
```

These work anywhere inside a checkout. `zap <command> --help` says more, the
ones that report something take `--json`, and `zap completion` prints a script
for bash, zsh or fish. The exit status is 0 for success, 1 for failure or a
conflict, and 2 for a command line zap can't use.

If main is empty, `checkout` works in a directory that already has files, and
they become the first commit. `commit` takes every change `status` lists.
Untracked files that match `.zapignore` in the top directory are left out; it's
written like a `.gitignore`, which is used instead if there is no `.zapignore`.
`sync` turns commits that haven't landed back into uncommitted edits, merged
with main.

The server listens on a Unix socket in its data directory. There are no
accounts: anyone who can open that directory can read and write the repository,
so `serve` creates it readable by you only. To use a server on another machine,
forward its socket and give the socket's path instead of a directory:
`ssh -N -L /tmp/zap.sock:/srv/zap-data/sock host`.

### A local cache

```
zap daemon ~/zap-data ~/.cache/zap &   # then use ~/.cache/zap as the server
```

It keeps every object it has fetched, so the next checkout doesn't fetch it
again, and passes everything else on. It never deletes anything by itself, but
you can delete files in its `objects` directory at any time.

### Without fetching everything

```
zap mount ~/.cache/zap work            # until Ctrl-C or `umount work`
```

`work` shows all of main at once, and a file's contents are fetched when it's
first read. Your changes, and files you've read, are kept in `work.zap`, so
mounting again continues where you were. It's an NFS server inside `zap`, which
macOS can mount as it is; Linux needs root and `nfs-common`.

- Renaming a directory with tracked files returns `EXDEV`, as in other overlay
  filesystems. `mv` then copies instead; a few programs don't.
- Hard links aren't supported.
- Security software that checks each file as it's opened slows builds in a
  mount much more than elsewhere. Pointing the build's cache directory outside
  the mount helps.
- If the `zap mount` process is killed with `kill -9`, clean up with
  `umount -f work`. Nothing written is lost.

### Storage that several servers share

```
export AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=...
zap serve ~/zap-data s3://bucket/prefix
```

The bucket then holds the repository, and the data directory is a local copy
that can be lost. Run as many servers on it as you like. An existing data
directory is uploaded the first time. `AWS_ENDPOINT_URL` selects other storage
with the same protocol; it has to support `If-None-Match` on writes, which
`serve` checks before it starts.

To try it without a cloud account, `compose.yaml` runs RustFS, an S3-compatible
server, on 127.0.0.1:9000 and creates a bucket named `zap`:

```
(umask 077; printf 'AWS_ACCESS_KEY_ID=zap\nAWS_SECRET_ACCESS_KEY=%s\nAWS_ENDPOINT_URL=http://127.0.0.1:9000\n' $(openssl rand -hex 20) > .env)
docker compose up -d --wait
set -a; . ./.env; set +a
zap serve ~/zap-data s3://zap/demo
```

`.env` is ignored by git. `docker compose down` keeps the data, and
`docker compose down -v` deletes it. If port 9000 is taken, set `ZAP_S3_PORT`
and change `AWS_ENDPOINT_URL` to match.

### Which filesystems work

Use a local disk: APFS, HFS+, ext4, XFS, Btrfs, tmpfs and Docker volumes all
work. No special features such as reflinks or extended attributes are needed.

- The data and cache directories need Unix sockets, file locks, atomic renames
  and an `fsync` that means it. FAT and exFAT have no sockets. A Mac folder
  shared into a Docker container has neither working sockets nor reliable
  locks. Network filesystems are untested.
- Their full path can be at most 98 bytes, because the socket is inside.
- A checkout needs file locks and atomic renames.
- Two tracked names that differ only in case, such as `Case` and `case`,
  overwrite each other in a checkout on a case-insensitive disk, the macOS
  default. Don't commit from such a checkout.

## Map to the post

| Post                                                 | Here                                                       | File                        |
|------------------------------------------------------|------------------------------------------------------------|-----------------------------|
| Content-addressed objects                            | `hash.of(kind, bytes)` (SHA-256)                           | `hash.zig`                  |
| Cloud blob storage                                   | `ObjectStore`: write-once, keyed by hash, no packfiles     | `store.zig`                 |
| Changeset (WAL entry, files changed vs first parent) | `Changeset`, `Change`                                      | `changeset.zig`             |
| Spanner: changeset log and refs                      | `MetaStore`: append-only log, ref compare-and-swap         | `meta.zig`                  |
| Derived data, defined recursively from parents       | `Table(V)` + `Server.ensure`                               | `derived.zig`, `server.zig` |
| Root trees                                           | derived eagerly; only trees on changed paths are rewritten | `tree.zig` (`apply`)        |
| Skip lists for the commit graph                      | `GraphNode.skip[k]` = ancestor 2^k back                    | `server.zig`                |
| Blame, path history                                  | path index + lazily derived, memoized blame                | `server.zig`                |
| Server-side diff, merge base, bisect, revert         | `Server.diff`, `mergeBase`, `bisect`, `revert`             | `server.zig`                |
| Durable log and blobs                                | `Disk`: one file per blob, plus a checksummed log          | `persist.zig`               |
| Storage shared by a fleet of servers                 | `Bucket`: log entry N is created with a conditional write  | `persist.zig`, `s3.zig`     |
| Client-server RPC                                    | `Handlers` over a Unix socket; `Remote` mirrors `Server`   | `rpc.zig`, `wire.zig`       |
| Merges and rebases on the server                     | `Server.land` → `rebaseOnto` → `merge3`                    | `server.zig`, `merge.zig`   |
| zap-daemon / zap-cache / zap-server                  | `cache.Tier`, all speaking one `ObjectSource` RPC          | `cache.zig`                 |
| zap-daemon as a process, cached on disk              | `Daemon` answers objects, forwards the rest upstream       | `rpc.zig`                   |
| Virtual filesystem                                   | `View` lays a revision over local changes, served as NFS   | `mount.zig`, `nfs.zig`      |
| Strict tiering                                       | each tier is built with exactly one upstream               | `cache.zig`                 |
| zap client, sparse and virtualized checkouts         | `Client` with `.sparse` and `.virtual` modes               | `client.zig`                |
| Checkout on disk, `zap` command                      | `Workspace` compares files with the base revision          | `workspace.zig`, `cli.zig`  |

## How a change flows

**Metadata lane** (client → server, direct):

1. The client uploads only the new file versions (`putBlob`), then sends a
   `CreateChangeset` with its parent and the changed paths plus their hashes.
2. The server validates it and appends one entry to the log. No ref moves and
   no lock is taken, so any number of agents can do this at once.
3. Root tree and graph node for the new changeset are derived from the
   parent's values. Cost scales with the size of the change.
4. `land` does a compare-and-swap on the `main` row. If main moved, the
   server rebases the change, and any parents that haven't landed, onto the
   new head:
   - paths nobody else touched are carried over without reading content;
   - paths both sides touched get a line-level three-way merge;
   - overlapping edits come back as a `ConflictInfo` for the author to fix.
   Then it swaps again.
5. After a conflict, `sync` merges main into the working copy with conflict
   markers. Nothing can be committed until each conflict is marked resolved.

**Content lane** (client → daemon → regional cache → server, by hash):

1. The client asks the server for a revision's root tree hash.
2. It requests that tree from its daemon, then only the subtrees and blobs it
   wants. Requests name objects; they never describe what the client has.
3. Each tier that misses forwards the same request upstream, verifies the hash
   of what comes back, and keeps a copy.

## What's modeled vs. made up

The post describes the architecture, not the wire protocol, so some details
here are guesses: the exact land/rebase/retry loop, how conflicts are reported,
how blobs are uploaded, the tree encoding, and the API names. Things the post
does say, such as server-side commits, CAS on a single ref row, changesets
relative to the first parent, recursive derived data, identical RPCs across
tiers and hash-only negotiation, are modeled as described.

Simplifications: a log of objects in a bucket instead of Spanner, so all
servers together append one entry at a time, no compression, no access control
beyond file permissions, no copy detection, and an O(n·m) LCS diff. Trees and
the commit graph are rebuilt from the log after a restart, and a new server
reads the shared log one entry at a time. The daemon also carries the metadata
lane, so a client only needs one address. Executable bits, symlinks, empty
directories and files over 64 MiB aren't tracked. History queries follow first parents,
which matches trunk-based development on a monorepo.
