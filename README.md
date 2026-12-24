# zap-zig

A small, single-process model of Zap, the source control system described in
[Redesigning source control at Anthropic](https://www.anthropic.com/engineering/redesigning-source-control),
written in Zig. It is a teaching implementation: everything runs in memory in
one process, but each piece maps to a component in the post, and the two lanes
(metadata and content) are kept separate the way the post describes.

Targets **Zig 0.17.0**. The core has no dependencies; the TUI uses [libvaxis](https://github.com/rockorager/libvaxis).

```
zig build run     # end-to-end walkthrough, prints what happens at each step
zig build test    # unit + integration tests, including a multi-threaded landing test
zig build tui     # browse history, diff/blame, and watch agents land live (r)
```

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
| Merges and rebases on the server                     | `Server.land` → `rebaseOnto` → `merge3`                    | `server.zig`, `merge.zig`   |
| zap-daemon / zap-cache / zap-server                  | `cache.Tier`, all speaking one `ObjectSource` RPC          | `cache.zig`                 |
| Strict tiering                                       | each tier is built with exactly one upstream               | `cache.zig`                 |
| zap client, sparse and virtualized checkouts         | `Client` with `.sparse` and `.virtual` modes               | `client.zig`                |

## How a change flows

**Metadata lane** (client → server, direct):

1. The client uploads only the new file versions (`putBlob`), then sends a
   `CreateChangeset` with its parent and the changed paths plus their hashes.
2. The server validates it and appends one entry to the log. No ref moves and
   no lock is taken, so any number of agents can do this at once.
3. Root tree and graph node for the new changeset are derived from the
   parent's values. Cost scales with the size of the change.
4. `land` does a compare-and-swap on the `main` row. If main moved, the
   server rebases the change onto the new head:
   - paths nobody else touched are carried over without reading content;
   - paths both sides touched get a line-level three-way merge;
   - overlapping edits come back as a `ConflictInfo` for the author to fix.
   Then it swaps again.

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

Simplifications: one process with threads instead of a fleet, in-memory maps
instead of Spanner and blob storage, no compression, no access control, no
copy detection, and an O(n·m) LCS diff. History queries follow first parents,
which matches trunk-based development on a monorepo.
