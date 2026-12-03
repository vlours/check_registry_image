#!/usr/bin/env bash
#
# list-registry-images.sh — OpenShift integrated image registry inspector
#
# Walks the registry v2 storage on disk (/registry/docker/registry/v2) and,
# for EVERY manifest revision in every repository (tagged or not), lists
# each blob (config + layers) with its digest, size and media type.
#
# Requirements: bash, grep, sed, awk, stat (no jq / python needed).
# Tested inside the OCP image-registry pod (UBI minimal image).
#
# Usage:
#   ./list-registry-images.sh [registry-url]
#
#   registry-url   optional; defaults to the in-cluster service DNS name.
#                  Used only to build the display URL column.
#
# From your workstation (no need to copy the file into the pod):
#   oc -n openshift-image-registry exec -i deploy/image-registry -- \
#       bash -s < list-registry-images.sh
#
#   ROUTE=$(oc get route default-route -n openshift-image-registry \
#           -o jsonpath='{.spec.host}')
#   oc -n openshift-image-registry exec -i deploy/image-registry -- \
#       bash -s -- "$ROUTE" < list-registry-images.sh
#
# Output format (one block per manifest revision):
#   #####
#   <ns>/<repo>@sha256:<digest> <registry-url>/<ns>/<repo>@sha256:<digest>
#     tags: latest                            <- current tag(s) pointing here
#     tags: (none currently; previously: v1)  <- tag history only
#     tags: (none - untagged revision)        <- pushed by digest, never tagged
#     #1  - sha256:<config digest>: 0.02 MB (docker.container.image.v1+json)
#     #2  - sha256:<layer digest>: 74.30 MB (docker.image.rootfs.diff.tar.gzip)
#     TOTAL - <n> blobs: <size> MB
#
# Notes:
#   - Sizes are COMPRESSED (as stored on disk / as pulled), NOT the
#     uncompressed size shown by `podman images` / `docker images`.
#   - Do NOT sum the TOTAL lines: blobs are shared between images and
#     stored only once. Real registry footprint:
#     du -sh /registry/docker/registry/v2
#   - An "untagged revision" may still be referenced by an ImageStream and
#     running Deployments. The safe cleanup path is:
#     oc adm prune images     (requires REGISTRY_STORAGE_DELETE_ENABLED=true
#                               on the image-registry deployment, not the
#                               default in OCP 4)
#     then, only if orphaned data remains, run the registry garbage
#     collector inside the pod (read-only mode first):
#     registry garbage-collect /etc/docker/registry/config.yml
#     Never delete blobs by hand.
#   - If you see "!! skipped non-blob line" on stderr, the script file has
#     been corrupted (usually a copy/paste heredoc issue) — check that the
#     `EOF` terminator line is intact and unique.

REG=/registry/docker/registry/v2
REGURL=${1:-image-registry.openshift-image-registry.svc:5000}

fmt_mb() { awk -v b="$1" 'BEGIN{printf "%.2f MB", b/1048576}'; }

blob_size() {                                  # $1 = hex digest (no sha256: prefix)
    local f="$REG/blobs/sha256/${1:0:2}/$1/data"    # blobs ARE sharded (2-char prefix)
    if [ -e "$f" ]; then
        stat -c %s "$f" 2>/dev/null || wc -c < "$f"
    else
        echo 0
    fi
}

show_blobs() {                                 # $1 = manifest hex digest
    local mf="$REG/blobs/sha256/${1:0:2}/$1/data"
    if [ ! -e "$mf" ]; then
        echo "  (manifest blob missing on disk: $1)"
        return
    fi

    # Multi-arch image (manifest list / OCI index): recurse into each arch manifest
    if grep -q '"manifests"' "$mf"; then
        local d
        for d in $(grep -o 'sha256:[a-f0-9]*' "$mf" | sort -u); do
            echo "  -- arch manifest $d:"
            show_blobs "${d#sha256:}"
        done
        return
    fi

    local idx=0 total=0 d sz mt hex extra
    while read -r d sz mt; do
        case "$d" in
            sha256:*) ;;                       # only accept real blob lines
            *) echo "  !! skipped non-blob line: $d" >&2 ; continue ;;
        esac
        case "$sz" in
            ''|*[!0-9]*) sz=$(blob_size "${d#sha256:}") ;;   # non-numeric -> stat the file
        esac
        idx=$((idx+1))
        total=$((total+sz))                    # integer bytes ONLY (never formatted strings)
        extra=""
        [ -n "$mt" ] && extra=" ($mt)"
        printf '  #%-3d - %s: %s%s\n' "$idx" "$d" "$(fmt_mb "$sz")" "$extra"
    done <<EOF
$(awk '{
    rec = rec $0
}
END {
    while (match(rec, /\{[^{}]*\}/)) {
        p = RSTART ; l = RLENGTH              # save! inner match() clobbers them
        obj = substr(rec, p, l)
        if (obj ~ /"digest"/ && obj ~ /"size"/) {
            d = "" ; z = "" ; m = ""
            if (match(obj, /sha256:[a-f0-9]+/)) d = substr(obj, RSTART, RLENGTH)
            if (match(obj, /"size"[ ]*:[ ]*[0-9]+/)) {
                z = substr(obj, RSTART, RLENGTH)
                sub(/^"size"[ ]*:[ ]*/, "", z)
            }
            if (match(obj, /"mediaType"[ ]*:[ ]*"[^"]*"/)) {
                m = substr(obj, RSTART, RLENGTH)
                sub(/^"mediaType"[ ]*:[ ]*"/, "", m)
                sub(/"$/, "", m)
                sub(/^application\/vnd\./, "", m)     # shorten for display
            }
            print d, z, m
        }
        rec = substr(rec, p + l)              # consume exactly this object
    }
}' "$mf")
EOF
    printf '  TOTAL - %d blobs: %s\n' "$idx" "$(fmt_mb "$total")"
}

# ---- main: every namespace / repository / manifest revision ----
for nsdir in "$REG"/repositories/*/; do
    ns=$(basename "$nsdir")
    for repodir in "$nsdir"*/; do
        repo=$(basename "$repodir")
        tagsdir="$repodir/_manifests/tags"
        revdir="$repodir/_manifests/revisions/sha256"
        [ -d "$revdir" ] || continue

        # NOTE: link files are NOT sharded (revisions/sha256/<digest>/link),
        # only blob data files are (blobs/sha256/<xx>/<digest>/data).
        for revlink in "$revdir"/*/link; do
            [ -f "$revlink" ] || continue
            ref=$(cat "$revlink")
            hex=${ref#sha256:}

            # Which tags (if any) point at this revision?
            cur_tags="" ; old_tags=""
            if [ -d "$tagsdir" ]; then
                for tagdir in "$tagsdir"/*/; do
                    t=$(basename "$tagdir")
                    if [ "$(cat "$tagdir/current/link" 2>/dev/null)" = "$ref" ]; then
                        cur_tags="$cur_tags $t"
                    elif [ -e "$tagdir/index/sha256/$hex/link" ]; then
                        old_tags="$old_tags $t"
                    fi
                done
            fi

            echo "#####"
            echo "$ns/$repo@$ref $REGURL/$ns/$repo@$ref"
            if [ -n "$cur_tags" ]; then
                echo "  tags:${cur_tags}"
            elif [ -n "$old_tags" ]; then
                echo "  tags: (none currently; previously:${old_tags})"
            else
                echo "  tags: (none - untagged revision)"
            fi
            show_blobs "$hex"
        done
    done
done
