#!/usr/bin/env bash
# Build a KernelSU-family loadable kernel module (.ko) for a YAAP/cerro (nubia Z60 Ultra)
# style kernel, from the *exact* kernel source revision that the ROM was built from.
#
#   ./scripts/build-lkm.sh            # reads env vars, see config/env.example
#
# Required env:
#   KERNEL_REPO        git URL of the kernel tree (must be the tree the ROM was built from)
#   KERNEL_COMMIT      full 40-char commit that produced the phone's kernel
#   VARIANT            kernelsu | kernelsu_next | bakasu | kowx712
#   KSU_REPO, KSU_REF  source + branch of the chosen KernelSU fork
#
# Optional env:
#   CONFIG_FILE        kernel .config to use (default: config/cerro-6.1.173.config)
#   MODULES_REPO       external modules tree, needed when drivers/base/touchpanel_notify
#                      is a dangling symlink into a sibling modules tree
#   MODULES_COMMIT     commit of that modules tree
#   LOCALVERSION_OVERRIDE  force an exact UTS_RELEASE suffix, e.g. '-@b1dc9ab0'
#   CLANG_BIN          directory containing the matching clang (default: CLANG_URL download)
#   CLANG_URL          tarball with the matching Android clang toolchain
#   WORK               scratch dir (default: ./work)
#   JOBS               parallelism (default: nproc)
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=${WORK:-$here/work}
JOBS=${JOBS:-$(nproc)}
CONFIG_FILE=${CONFIG_FILE:-$here/config/cerro-6.1.173.config}

: "${KERNEL_REPO:?KERNEL_REPO is required}"
: "${KERNEL_COMMIT:?KERNEL_COMMIT is required}"
: "${VARIANT:?VARIANT is required}"
: "${KSU_REPO:?KSU_REPO is required}"
: "${KSU_REF:?KSU_REF is required}"

KERNEL_DIR=$WORK/kernel
OUT=$WORK/out
DIST=$WORK/dist
KSU_DIR=$WORK/ksu-$VARIANT

log() { printf '\n=== %s ===\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

need() {
  local missing=0 t
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || { printf 'missing tool: %s\n' "$t" >&2; missing=1; }
  done
  [ "$missing" -eq 0 ] || die 'install the tools above (Ubuntu: sudo apt install build-essential bc bison flex libssl-dev libelf-dev lz4 zstd cpio rsync python3 git curl xz-utils kmod openssl)'
}

mkdir -p "$WORK" "$OUT" "$DIST"

# ---------------------------------------------------------------- toolchain ----
# Ubuntu ships versioned llvm binaries; expose the unsuffixed names the kernel
# build system expects.
shim=$WORK/toolshim
mkdir -p "$shim"
for t in clang clang++ ld.lld llvm-strip llvm-readelf llvm-nm llvm-ar llvm-objcopy llvm-objdump; do
  if ! command -v "$t" >/dev/null 2>&1; then
    for v in -18 -19 -17 -20 -21 -22 ""; do
      if command -v "$t$v" >/dev/null 2>&1; then
        ln -sf "$(command -v "$t$v")" "$shim/$t"
        break
      fi
    done
  fi
done
export PATH="$shim:$PATH"

if [ -n "${CLANG_BIN:-}" ]; then
  export PATH="$CLANG_BIN:$PATH"
elif [ -n "${CLANG_URL:-}" ] && [ ! -x "$WORK/clang/bin/clang" ]; then
  log "download toolchain"
  curl --fail --location --retry 5 --retry-all-errors "$CLANG_URL" -o "$WORK/clang.tar.gz"
  [ -n "${CLANG_SHA256:-}" ] && \
    printf '%s  %s\n' "$CLANG_SHA256" "$WORK/clang.tar.gz" | sha256sum -c - || true
  mkdir -p "$WORK/clang"
  tar -xzf "$WORK/clang.tar.gz" -C "$WORK/clang"
  bin=$(find "$WORK/clang" -type f -path '*/bin/clang' -print -quit)
  [ -n "$bin" ] || die 'clang not found in toolchain tarball'
  export PATH="$(dirname "$bin"):$PATH"
fi

need clang ld.lld llvm-strip llvm-readelf make bc bison flex git curl python3

log "toolchain"
clang --version | head -n 2

# ------------------------------------------------------------------ sources ----
clone_commit() { # repo commit dir
  local repo=$1 commit=$2 dir=$3
  rm -rf "$dir"
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" remote add origin "$repo"
  # Public hosts usually allow fetching a bare SHA; fall back to fetching every ref.
  if git -C "$dir" fetch -q --filter=blob:none --depth=1 origin "$commit" 2>/dev/null; then
    git -C "$dir" checkout -q --detach FETCH_HEAD
  else
    git -C "$dir" fetch -q --filter=blob:none origin '+refs/heads/*:refs/remotes/origin/*' '+refs/tags/*:refs/tags/*'
    git -C "$dir" checkout -q --detach "$commit"
  fi
  [ "$(git -C "$dir" rev-parse HEAD)" = "$commit" ] || die "$repo: checkout did not land on $commit"
}

log "kernel source @ $KERNEL_COMMIT"
clone_commit "$KERNEL_REPO" "$KERNEL_COMMIT" "$KERNEL_DIR"

# YAAP/nubia trees symlink drivers/base/touchpanel_notify into a sibling modules tree.
tp_link=$KERNEL_DIR/drivers/base/touchpanel_notify
if [ -L "$tp_link" ] && [ ! -e "$tp_link" ]; then
  target=$(readlink "$tp_link")
  if [ -n "${MODULES_REPO:-}" ] && [ -n "${MODULES_COMMIT:-}" ]; then
    sibling=$(printf '%s' "$target" | sed -E 's#^(\.\./)+##; s#/.*##')
    log "external modules tree -> $WORK/$sibling"
    clone_commit "$MODULES_REPO" "$MODULES_COMMIT" "$WORK/$sibling"
    [ -e "$tp_link" ] || die "touchpanel_notify still dangling ($target); check MODULES_REPO layout"
  else
    die "$tp_link -> $target is dangling; set MODULES_REPO and MODULES_COMMIT"
  fi
fi

# ------------------------------------------------------------------- config ----
log "configure"
[ -f "$CONFIG_FILE" ] || die "config not found: $CONFIG_FILE"
cp "$CONFIG_FILE" "$OUT/.config"
make_args=(-C "$KERNEL_DIR" O="$OUT" ARCH=arm64 LLVM=1 LLVM_IAS=1 CC=clang)
if [ -n "${LOCALVERSION_OVERRIDE:-}" ]; then
  make_args+=("LOCALVERSION=$LOCALVERSION_OVERRIDE")
fi
make "${make_args[@]}" olddefconfig

cfg="$OUT/.config"
grep -qx 'CONFIG_MODULES=y' "$cfg" || die 'CONFIG_MODULES is off: this kernel cannot load any .ko'
grep -qx 'CONFIG_KALLSYMS_ALL=y' "$cfg" || die 'CONFIG_KALLSYMS_ALL is off: KernelSU LKM cannot resolve symbols'
grep -qx 'CONFIG_MODVERSIONS=y' "$cfg" || die 'CONFIG_MODVERSIONS is off: this workflow expects it on (yaap/nubia trees set it)'
if grep -Eq '^CONFIG_(MODULE_SIG_FORCE|MODULE_SIG_ALL)=y' "$cfg"; then
  die 'kernel forces signed modules: an unsigned KernelSU LKM will not load'
fi
if grep -qx 'CONFIG_TRIM_UNUSED_KSYMS=y' "$cfg"; then
  die 'CONFIG_TRIM_UNUSED_KSYMS=y drops the symbols KernelSU needs'
fi

# -------------------------------------------------------------------- build ----
log "build kernel (this is the slow part: 40-120 min on 4 cores)"
make_args=(-C "$KERNEL_DIR" O="$OUT" ARCH=arm64 LLVM=1 LLVM_IAS=1 CC=clang -j"$JOBS")
if [ -n "${LOCALVERSION_OVERRIDE:-}" ]; then
  make_args+=("LOCALVERSION=$LOCALVERSION_OVERRIDE")
fi
make "${make_args[@]}" Image modules

kernel_release=$(cat "$OUT/include/config/kernel.release")
log "kernel release: $kernel_release"

# modpost must not emit __versions CRCs: KernelSU's loader relocates imports from
# /proc/kallsyms instead, and nubia's loader rejects modules with a non-empty
# __versions section under CONFIG_MODVERSIONS=y.
log "patch modpost for kallsyms-based loading"
modpost=$KERNEL_DIR/scripts/mod/modpost.c
grep -Fq 'if (fnmatch("*kernelsu", mod->name, 0))' "$modpost" \
  || die 'modpost.c layout changed upstream: re-check the sed block in scripts/build-lkm.sh'
sed -i '/^[[:space:]]*if (fnmatch("\*kernelsu", mod->name, 0))$/d' "$modpost"
sed -i -E 's/^([[:space:]]*)check_exports\(mod\);/\1\/\/ check_exports(mod);/' "$modpost"
sed -i -E 's/^([[:space:]]*)s->module = exp->module;/\1\/\/ s->module = exp->module;/' "$modpost"
sed -i 's/^static void check_exports(/static void __attribute__((unused)) check_exports(/' "$modpost"
if grep -q '__version_ext_names") =$' "$modpost"; then
  sed -i 's/__version_ext_names") =$/__version_ext_names") = ""/' "$modpost"
fi
rm -f "$OUT/scripts/mod/modpost" "$OUT/scripts/mod/modpost.o"
make "${make_args[@]}" prepare

# --------------------------------------------------------------- ksu source ----
log "clone $VARIANT"
expected=$(git ls-remote --exit-code "$KSU_REPO" "refs/heads/$KSU_REF" 2>/dev/null | awk 'NR == 1 { print $1 }' || true)
[ -n "$expected" ] || die "$KSU_REPO has no branch $KSU_REF"
rm -rf "$KSU_DIR"
git clone -q --filter=blob:none --no-tags --depth=1 --single-branch --branch "$KSU_REF" "$KSU_REPO" "$KSU_DIR"
[ "$(git -C "$KSU_DIR" rev-parse HEAD)" = "$expected" ] || die 'ksu checkout mismatch'
git -C "$KSU_DIR" fetch -q --unshallow || true

module_dir=kernel
module_file=kernelsu.ko
extra=()
case $VARIANT in
  bakasu)
    extra=(CONFIG_KSU_TRACEPOINT_HOOK=y CONFIG_KSU_MANUAL_HOOK=n CONFIG_KSU_MULTI_MANAGER_SUPPORT=y CONFIG_KSU_SUSFS=n)
    ;;
esac

log "build $VARIANT module"
make "${make_args[@]}" M="$KSU_DIR/$module_dir" "CONFIG_KSU=m" "${extra[@]}" modules
ko=$KSU_DIR/$module_dir/$module_file
[ -s "$ko" ] || die "module not produced: $ko"

# ----------------------------------------------------------------- validate ----
log "validate"
arch=$(llvm-readelf -h "$ko" | awk -F: '/Machine:/ { gsub(/^[[:space:]]+/, "", $2); print $2 }')
[ "$arch" = 'AArch64' ] || die "unexpected ELF machine: $arch"
vermagic=$(modinfo -F vermagic "$ko")
case $vermagic in
  "$kernel_release"*) ;;
  *) die "vermagic mismatch: module '$vermagic' vs kernel '$kernel_release' (set LOCALVERSION_OVERRIDE if the ROM build injects one)" ;;
esac
case " $vermagic " in
  *' modversions '*) ;;
  *) die "module lacks the modversions vermagic flag: $vermagic" ;;
esac
if llvm-readelf -S "$ko" | grep -q '\.gnu.version_r\|__versions'; then
  echo 'note: __versions section present - check it is empty (KernelSU loader rejects CRCs)' >&2
fi

llvm-strip --strip-debug "$ko"
install -m 0644 "$ko" "$DIST/$VARIANT.ko"
modinfo -F vermagic "$DIST/$VARIANT.ko" > "$DIST/$VARIANT.vermagic"
{
  echo "variant: $VARIANT"
  echo "kernel_repo: $KERNEL_REPO"
  echo "kernel_commit: $KERNEL_COMMIT"
  echo "kernel_release: $kernel_release"
  echo "ksu_repo: $KSU_REPO"
  echo "ksu_ref: $KSU_REF"
  echo "ksu_commit: $expected"
  echo "vermagic: $(cat "$DIST/$VARIANT.vermagic")"
  echo "clang: $(clang --version | head -n 1)"
} > "$DIST/$VARIANT.build-info.txt"
(cd "$DIST" && sha256sum ./*.ko > SHA256SUMS)

log "done"
ls -l "$DIST"
echo
echo "Install the .ko with the Manager of the matching fork (LKM/module flow), or feed it to"
echo "ksupatcher to patch init_boot.img. Never install two of these modules into one boot image."
