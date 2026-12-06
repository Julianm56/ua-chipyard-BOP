#!/bin/bash
# apply_patches.sh - apply every prefetcher / L2 patch in this folder to the Chipyard
# submodules, in order. Safe to run any number of times.
#
# Everything under /workspace/chipyard is reset when the container exits, so run this
# at the start of every session. run_matrix.sh and check_nextline.sh call it for you.
#
#   bash /workspace/student-work/Patchs/apply_patches.sh           apply, or confirm applied
#   bash /workspace/student-work/Patchs/apply_patches.sh --check   report only; exit 1 if not applied
#   bash /workspace/student-work/Patchs/apply_patches.sh --hash    print the patch-stack hash
#
# For each submodule it compares the working tree with the pinned HEAD plus the first
# k patches of the stack, for every k:
#   whole stack          -> already applied, nothing touched
#   first k patches      -> apply the remaining ones (k = 0: a fresh container)
#   anything else        -> stop with an error and list the files; nothing is changed
# After applying, the patched files get the newest patch file's mtime instead of
# "now", so their timestamps change only when a patch changes. (Chipyard's classpath
# jar lives outside the persisted sims volume, so the first build in a new container
# re-elaborates regardless; the run scripts' per-config stamps guarantee no simulator
# built from unpatched sources is ever reused.)
set -euo pipefail

PATCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHIPYARD="${CHIPYARD:-/workspace/chipyard}"

# <submodule>|<patches, in the order they must be applied>
STACKS=(
  "generators/bar-fetchers|ampm-forward-map.patch ampm-queue-handshake.patch ampm-page-limit.patch nextline-retrain.patch tlprefetcher-tracker-ready.patch"
  "generators/rocket-chip-inclusive-cache|l2-demand-misses.patch l2-prefetch-issued.patch l2-prefetch-accuracy.patch"
)

stack_hash() {
  local entry p
  for entry in "${STACKS[@]}"; do
    for p in ${entry#*|}; do cat "$PATCH_DIR/$p"; done
  done | sha256sum | cut -c1-16
}

MODE=apply
case "${1:-}" in
  --check) MODE=check ;;
  --hash)  stack_hash; exit 0 ;;
  "")      ;;
  *) echo "usage: $0 [--check|--hash]" >&2; exit 2 ;;
esac

process_stack() (  # subshell: its temp dir is always cleaned up
  local sub="${1%%|*}" patches="${1#*|}"
  local repo="$CHIPYARD/$sub" p f
  if [ ! -d "$repo" ]; then echo "  ERROR: $repo not found"; exit 1; fi

  local files=()
  for p in $patches; do
    if [ ! -f "$PATCH_DIR/$p" ]; then echo "  ERROR: missing $PATCH_DIR/$p"; exit 1; fi
    while IFS= read -r f; do files+=("$f"); done < <(sed -n 's|^+++ b/||p' "$PATCH_DIR/$p")
  done
  mapfile -t files < <(printf '%s\n' "${files[@]}" | sort -u)

  local tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  # stage_k = pinned HEAD with the first k patches applied
  local plist=($patches) n k
  n=${#plist[@]}
  mkdir -p "$tmp/stage_0"
  for f in "${files[@]}"; do
    mkdir -p "$tmp/stage_0/$(dirname "$f")"
    git -C "$repo" show "HEAD:$f" > "$tmp/stage_0/$f"
  done
  for ((k = 1; k <= n; k++)); do
    cp -r "$tmp/stage_$((k - 1))" "$tmp/stage_$k"
    if ! (cd "$tmp/stage_$k" && git apply "$PATCH_DIR/${plist[k-1]}"); then
      echo "  ERROR: ${plist[k-1]} does not apply on top of the patches before it (pinned $(git -C "$repo" rev-parse --short HEAD))"
      exit 1
    fi
  done

  # Which prefix of the stack is the working tree at? (-1 = none)
  local at=-1 same
  for ((k = n; k >= 0; k--)); do
    same=1
    for f in "${files[@]}"; do cmp -s "$repo/$f" "$tmp/stage_$k/$f" || { same=0; break; }; done
    if [ $same = 1 ]; then at=$k; break; fi
  done

  if [ $at -eq $n ]; then
    echo "  $sub: all patches already applied"
  elif [ $at -ge 0 ]; then
    if [ "$MODE" = check ]; then echo "  $sub: NOT applied ($at of $n patches in place)"; exit 1; fi
    for ((k = at; k < n; k++)); do
      git -C "$repo" apply "$PATCH_DIR/${plist[k]}"
      echo "  $sub: applied ${plist[k]}"
    done
    [ $at -gt 0 ] && echo "  $sub: (the first $at patches were already in place)"
    for f in "${files[@]}"; do
      if ! cmp -s "$repo/$f" "$tmp/stage_$n/$f"; then echo "  ERROR: $f differs after applying"; exit 1; fi
    done
    local newest=0 t p
    for p in $patches; do
      t=$(stat -c %Y "$PATCH_DIR/$p")
      [ "$t" -gt "$newest" ] && newest=$t
    done
    for f in "${files[@]}"; do touch -d "@$newest" "$repo/$f"; done
  else
    echo "  ERROR: $sub has local changes that are not part of this patch stack:"
    for f in "${files[@]}"; do
      if cmp -s "$repo/$f" "$tmp/stage_0/$f"; then echo "    $f  (unpatched)"
      elif cmp -s "$repo/$f" "$tmp/stage_$n/$f"; then echo "    $f  (fully patched)"
      else echo "    $f  (modified)"; fi
    done
    echo "  Inspect with: git -C $repo diff"
    echo "  To start clean: git -C $repo checkout -- ${files[*]}   (then re-run this script)"
    exit 1
  fi
)

echo "Prefetch patch stack $(stack_hash) (mode: $MODE)"
rc=0
for entry in "${STACKS[@]}"; do
  process_stack "$entry" || rc=1
done
if [ $rc -ne 0 ]; then echo "Patch stack NOT in place."; fi
exit $rc
