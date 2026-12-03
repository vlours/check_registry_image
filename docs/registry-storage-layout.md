# OpenShift Integrated Image Registry — Storage Layout

The OpenShift integrated image registry (OCP 3.x `registry` and OCP 4.x
`image-registry`) is built on the upstream Docker **distribution** codebase.
The on-disk layout under `/registry/docker/registry/v2/` is therefore the
standard registry v2 filesystem storage layout.

## Directory structure

```
/registry/docker/registry/v2/
├── blobs/
│   └── sha256/
│       └── ae/
│           └── ae3bd9e13a56.../
│               └── data                 <- the actual blob content
│                                          (SHARDED by the first 2 hex chars)
└── repositories/
    └── myproject/                       <- OpenShift namespace / project
        └── myapp/                       <- repository name (= ImageStream name)
            ├── _layers/
            │   └── sha256/
            │       └── ae3bd9e13a56.../
            │           └── link         <- text file: "sha256:ae3bd9e..."
            │                               (link files are NOT sharded)
            ├── _manifests/
            │   ├── revisions/
            │   │   └── sha256/
            │   │       └── 2f57c1d3.../
            │   │           └── link     <- EVERY manifest ever pushed
            │   └── tags/
            │       └── latest/
            │           ├── current/
            │           │   └── link     <- digest of the current manifest
            │           └── index/
            │               └── sha256/
            │                   ├── 2f57c1d3.../link   <- tag history
            │                   └── 9a71f0e2.../link   <- (every digest this
            │                                              tag ever pointed at)
            └── _uploads/                <- temporary chunks of in-flight pushes
```

### Sharding rule (important!)

| Path type | Sharded by first 2 hex chars? |
|---|---|
| `blobs/sha256/<xx>/<digest>/data` | **Yes** |
| `_manifests/revisions/sha256/<digest>/link` | No |
| `_layers/sha256/<digest>/link` | No |
| `_manifests/tags/<tag>/index/sha256/<digest>/link` | No |

Only the blob **data** files are sharded. All `link` files sit directly under
their algorithm directory.

## Content-addressable storage

The core design principle: **the name is the hash**. `sha256:<digest>` is the
SHA-256 hash of the blob's content. `blobs/` holds the actual bytes exactly
once; `repositories/` holds only tiny `link` files (containing the single line
`sha256:<digest>`) that reference those blobs. A layer shared by 20 images is
stored on disk only once.

## Linking a sha256 layer to an image

The chain of indirection is: **tag → manifest digest → manifest blob →
layer digests → layer blobs**.

1. Start at the tag:

   ```bash
   cat /registry/docker/registry/v2/repositories/myproject/myapp/_manifests/tags/latest/current/link
   # sha256:2f57c1d3b8f6...
   ```

2. Read the manifest blob (small JSON):

   ```bash
   MD=2f57c1d3b8f6...
   cat /registry/docker/registry/v2/blobs/sha256/${MD:0:2}/$MD/data
   ```

3. A **schema 2 / OCI manifest** looks like:

   ```json
   {
     "schemaVersion": 2,
     "mediaType": "application/vnd.docker.distribution.manifest.v2+json",
     "config": {
       "mediaType": "application/vnd.docker.container.image.v1+json",
       "size": 7581,
       "digest": "sha256:9b9c1d..."
     },
     "layers": [
       { "mediaType": "application/vnd.docker.image.rootfs.diff.tar.gzip",
         "size": 75116864,
         "digest": "sha256:ae3bd9e..." },
       { "mediaType": "application/vnd.docker.image.rootfs.diff.tar.gzip",
         "size": 4212345,
         "digest": "sha256:c4f2a1e..." }
     ]
   }
   ```

   Each `layers[].digest` resolves to a blob at
   `blobs/sha256/<first-2>/<digest>/data` — that is the layer↔image link.
   The `_layers/sha256/.../link` files record which blobs a repository
   references (used by garbage collection).

Caveats:

- **Multi-arch images**: a *manifest list / OCI index*
  (`mediaType: ...manifest.list.v2+json` or `...index.v1+json`) contains no
  layers directly — it points to per-arch manifests, which each have their
  own layers. Follow one more hop.
- From the OpenShift API side, `oc get istag myapp:latest -n myproject
  -o jsonpath='{.image.name}'` gives the same manifest digest.

## Calculating image size

Three different "sizes" — they all differ:

1. **Compressed size** (what the registry stores / what gets pulled):

   ```bash
   jq '[.layers[].size, .config.size] | add' < manifest.json
   ```

   The `size` fields match the on-disk byte counts of the blobs
   (schema 2 layers are stored gzip-compressed).

2. **Uncompressed size** (what `docker images` / `podman images` reports):
   the manifest does not contain it. Decompress each layer:

   ```bash
   gzip -l /registry/docker/registry/v2/blobs/sha256/${D:0:2}/$D/data
   ```

3. **Actual disk usage**: do not sum per-image sizes across repositories —
   blobs are shared. `du -sh /registry/docker/registry/v2/blobs` is the real
   footprint.

## Reverse lookup: which images use a given layer?

Manifests are small JSON blobs, so grep for the digest across all blobs and
map hits back to repos/tags:

```bash
D=ae3bd9e...   # layer digest without "sha256:" prefix

# manifests referencing it
grep -l "sha256:$D" /registry/docker/registry/v2/blobs/sha256/*/*/data

# for each hit, find which repo/tag points at that manifest
for M in $(grep -l "sha256:$D" $REG/blobs/sha256/*/*/data); do
  H=$(echo $M | sed "s|.*/sha256/../\([^/]*\)/data|\1|")
  grep -rl "sha256:$H" $REG/repositories/*/*/_manifests/tags/*/current/link
done
```

## Housekeeping

- Deleting an ImageStream/tag removes the `repositories/` links but **not**
  the blob data. The cleanup path is `oc adm prune images`, which removes
  `Image` objects from the API and — only when the registry has deletion
  enabled (`oc -n openshift-image-registry set env deploy/image-registry
  REGISTRY_STORAGE_DELETE_ENABLED=true`, not the default in OCP 4) — the
  corresponding registry data. Content that no API operation can attribute
  (orphaned blobs, interrupted `_uploads`) is reclaimed by the distribution
  garbage collector, run inside the registry pod in read-only mode:

  ```bash
  oc -n openshift-image-registry set env deploy/image-registry \
      REGISTRY_STORAGE_MAINTENANCE_READONLY_ENABLED=true
  oc -n openshift-image-registry rsh deploy/image-registry
  sh-5.1$ registry garbage-collect --dry-run /etc/docker/registry/config.yml
  sh-5.1$ registry garbage-collect /etc/docker/registry/config.yml
  ```

  (There is no `oc` wrapper for garbage collection in RHOCP 4 — verify the
  binary and config paths inside the pod with `command -v registry`.)
- `_uploads/` with stale content indicates interrupted pushes; GC cleans
  those too.
- In OCP 4, `/registry` lives on the registry's PVC: `oc rsh` into an
  `image-registry` pod (or mount the PVC) rather than looking on a node
  as in OCP 3.

## See also

- [Registry blob relationships](registry-blob-relationships.md) — diagrams of
  how tags, revisions, manifests and blobs reference each other.
- [../README.md](../README.md) — the `list-registry-images.sh` inspector tool.
