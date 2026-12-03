# Registry Blob Relationships — How Everything Links Together

There are only **two kinds of edges** in the registry storage graph:

1. A `link` file that *contains the digest as text* (`sha256:<digest>`).
2. A JSON field inside the manifest blob that *names the digest*
   (`"digest": "sha256:..."`).

Everything else is those two, repeated. See also
[registry-storage-layout.md](registry-storage-layout.md) for the directory
structure itself.

## The resolution chain (what happens on `pull myapp:latest`)

```
(1) TAG — the human pointer
    repositories/myproject/myapp/_manifests/tags/latest/current/link
        contents: "sha256:2f57c1d3b8f6..."
                │
                │  read the text inside the link file
                ▼
(2) MANIFEST REVISION — every push ever made, tagged or not
    repositories/myproject/myapp/_manifests/revisions/sha256/2f57c1d3.../link
        contents: "sha256:2f57c1d3..."        (same digest, stated again)
                │
                │  digest → blob path rule:  sha256:XY...  ⇒  blobs/sha256/XY/XY.../data
                │  (the 2-char shard exists ONLY under blobs/, never for links)
                ▼
(3) MANIFEST BLOB — small JSON, the "recipe"
    blobs/sha256/2f/2f57c1d3.../data
        contents:
        ┌──────────────────────────────────────────────────────────────┐
        │ { "config":  { "digest": "sha256:9b9c1d...", "size": 7581,   │
        │                "mediaType": "...container.image.v1+json" },  │
        │   "layers": [ { "digest": "sha256:ae3bd9e...",               │
        │                 "size": 75116864,                            │
        │                 "mediaType": "...rootfs.diff.tar.gzip" },    │
        │               { "digest": "sha256:c4f2a1e...",               │
        │                 "size": 4212345,                             │
        │                 "mediaType": "...rootfs.diff.tar.gzip" } ] } │
        └──────────────────────────────────────────────────────────────┘
                │                        │                 │
                ▼                        ▼                 ▼
(4) CONTENT BLOBS — the actual bytes, stored once each
    blobs/sha256/9b/9b9c1d.../data    config JSON (env, entrypoint, history)
    blobs/sha256/ae/ae3bd9e.../data   layer 1: tar+gzip, 74.3 MB
    blobs/sha256/c4/c4f2a1e.../data   layer 2: tar+gzip,  4.2 MB
```

## The bookkeeping edges (what garbage collection walks)

```
    repositories/myproject/myapp/

    _manifests/tags/latest/
    ├── current/link ────────────► revision 2f57c1d3...   ("latest" points HERE now)
    └── index/sha256/
        ├── 2f57c1d3.../link ─────► revision 2f57c1d3...   (tag history: "latest"
        └── 9a71f0e2.../link ─────► revision 9a71f0e2...    has pointed at these)

    _layers/sha256/
    ├── ae3bd9e.../link ─────────► blob ae3bd9e...   ("this repo uses this blob")
    └── c4f2a1e.../link ─────────► blob c4f2a1e...

    GC rule: a blob dies only when NO link file and NO manifest
    anywhere in repositories/ still names its digest.
```

The `index/` entries are why untagged revisions are found with a
"previously tagged" status: deleting or moving a tag removes `current/link`
but leaves the `index/` history behind.

## Why blobs are stored once — the sharing edge

```
                        blobs/sha256/ae/ae3bd9e.../data
                        (base layer, 74.3 MB, ONE copy on disk)
                                 ▲            ▲
                                 │            │
        referenced by:           │            │   referenced by:
        myproject/myapp manifest ┘            └── myproject/other-app manifest
        myproject/myapp/_layers/.../link          myproject/other-app/_layers/.../link
        (via its layers[0].digest)                 (via ITS layers[0].digest)
```

Two images built `FROM` the same base share `ae3bd9e...` — both manifests
name it, both repos have a `_layers` link for it, but the storage holds one
`data` file. That is the whole dedup mechanism, and it is why per-image
TOTALs cannot be summed to get disk usage.

## Summary of the edge types

| From | To | How the pointer is expressed |
|---|---|---|
| `tags/<tag>/current/link` | a manifest revision | link file contains `sha256:<digest>` |
| `tags/<tag>/index/.../link` | a manifest revision | same — tag *history* |
| `revisions/.../link` | manifest blob | link file contains `sha256:<digest>` |
| `_layers/.../link` | content blob | link file contains `sha256:<digest>` |
| manifest blob (JSON) | config + layer blobs | `"digest": "sha256:..."` fields |

## Mapping to the inspector script

`list-registry-images.sh` executes this diagram top-to-bottom, starting at
step (2) (it walks all revisions, not just tagged ones), resolves step (3)
via the shard rule, and prints step (4) from the manifest's own fields —
including each blob's `mediaType`.
