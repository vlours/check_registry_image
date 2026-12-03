# check_registry_image

Inspect the on-disk storage of the **OpenShift integrated image registry**
(OCP 3.x and 4.x) and list, for every image — tagged or not — each blob
(config + layers) with its digest, size and media type.

The OpenShift image registry is built on the Docker **distribution**
codebase and stores its content under
`/registry/docker/registry/v2/` (on the registry PVC in OCP 4, on the node
in OCP 3). This repository contains a tool to walk that storage, plus
documentation of the layout and of how tags, manifests and blobs reference
each other.

## Contents

| File | Description |
|---|---|
| [`list-registry-images.sh`](list-registry-images.sh) | The inspector script |
| [`docs/registry-storage-layout.md`](docs/registry-storage-layout.md) | The `/registry/docker/registry/v2/` directory structure, how to link a sha256 layer to an image, how to calculate image sizes, reverse lookup (layer → images) |
| [`docs/registry-blob-relationships.md`](docs/registry-blob-relationships.md) | Diagrams: tag → manifest → blob resolution chain, garbage-collection reference edges, blob sharing/dedup |

## Requirements

The script runs **inside the image-registry pod** and only needs
`bash`, `grep`, `sed`, `awk` and `stat` — no `jq`, no Python (the registry
pod is a minimal UBI image). Read-only: it never modifies registry storage.

## Usage

From your workstation, without copying anything into the pod:

```bash
oc -n openshift-image-registry exec -i deploy/image-registry -- \
    bash -s < list-registry-images.sh
```

To show the external route in the URL column:

```bash
ROUTE=$(oc get route default-route -n openshift-image-registry \
        -o jsonpath='{.spec.host}')
oc -n openshift-image-registry exec -i deploy/image-registry -- \
    bash -s -- "$ROUTE" < list-registry-images.sh
```

Or copy it in and run it interactively:

```bash
POD=$(oc -n openshift-image-registry get pod -l docker-registry=default \
      -o jsonpath='{.items[0].metadata.name}')
oc -n openshift-image-registry cp list-registry-images.sh "${POD}":/registry/
oc -n openshift-image-registry rsh "${POD}" bash /registry/list-registry-images.sh
```

## Output

One block per manifest revision (every push ever made to a repository,
including untagged ones):

```text
#####
myproject/myapp@sha256:7b09a12d45b1... image-registry.openshift-image-registry.svc:5000/myproject/myapp@sha256:7b09a12d45b1...
  tags: latest
  #1  - sha256:0d180551d5db...: 0.02 MB (docker.container.image.v1+json)
  #2  - sha256:293df40c6202...: 74.30 MB (docker.image.rootfs.diff.tar.gzip)
  #3  - sha256:f64525d1abd1...: 16.90 MB (docker.image.rootfs.diff.tar.gzip)
  #4  - sha256:5c92929033bb...: 8.39 MB (docker.image.rootfs.diff.tar.gzip)
  TOTAL - 4 blobs: 99.61 MB
```

### Reading the output

- **`tags:`** — current tag(s) pointing at this revision, `(none currently;
  previously: ...)` if only tag history remains, or `(none - untagged
  revision)` if it was pushed by digest (typical of build pushes) and never
  tagged.
- **`#1`** is always the **config blob** (small JSON with env vars,
  entrypoint, layer history). `#2` onward are the image **layers**, in
  build order.
- **media types** (the part in parentheses) identify each blob:

  | Displayed type | What it is |
  |---|---|
  | `docker.container.image.v1+json` / `oci.image.config.v1+json` | Config blob |
  | `docker.image.rootfs.diff.tar.gzip` | Docker schema 2 layer (gzip) |
  | `oci.image.layer.v1.tar+gzip` | OCI gzip layer |
  | `oci.image.layer.v1.tar+zstd` | zstd-compressed layer (newer builds) |
  | `in-toto+json` | Build attestations (provenance/SBOM) |

- Multi-arch images (manifest lists / OCI indexes) are expanded: each
  architecture manifest is listed under `-- arch manifest`.

### Important caveats

- Sizes are **compressed** (as stored on disk / as pulled). `podman images`
  shows *uncompressed* sizes, so the numbers will differ.
- **Do not sum the TOTAL lines** to estimate disk usage — blobs are shared
  between images and stored only once. The real registry footprint is
  `du -sh /registry/docker/registry/v2` (run inside the pod).
- An **untagged revision is not necessarily garbage**: ImageStreams
  reference images by digest even without a tag, and that digest may be
  what your Deployments run. The safe cleanup path is `oc adm prune images`
  (which requires `REGISTRY_STORAGE_DELETE_ENABLED=true` on the
  `image-registry` deployment — not the default in OCP 4), then, only if
  orphaned data remains, the registry garbage collector run inside the pod
  (`registry garbage-collect`, read-only mode first) — never delete blobs
  by hand.

## Troubleshooting

If you see `!! skipped non-blob line` on stderr while it runs, the file is
corrupted — fix the structure instead of relying on the guard.

## Docs

- [Registry storage layout](docs/registry-storage-layout.md)
- [Registry blob relationships](docs/registry-blob-relationships.md)
