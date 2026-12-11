#!/usr/bin/env bash
# cxn-release.sh: build, package, verify, smoke-test, and optionally publish a
# cxn release. `.github/workflows/cxn-release.yml` runs this same script, so a
# local release and a CI release produce the same files. docs/cxn/RELEASING.md
# describes the whole process.
#
# Release contract (`cxn upgrade` and the ACP Registry entry both read it):
#   tag       v<version>, where <version> is `pub const version` in
#             src/constellation/runtime.zig
#   assets    latest.txt                 body "v<version>", no newline
#             cxn-<platform>.tar.gz      cxn (regular file), LICENSE, and
#                                        THIRD_PARTY_NOTICES.md at the root
#             cxn-<platform>.tar.gz.sha256   "<hex>  cxn-<platform>.tar.gz"
#             SHA256SUMS                 every .sha256 line, one per archive
#   platforms linux-x86_64 linux-aarch64 macos-x86_64 macos-aarch64
#   Asset names never contain the version.
#
# Each build also writes cxn-<platform>.tar.gz.stamp next to the archive. The
# stamp is not a release asset. It ties the archive to the commit that built it:
#   tag v<version>
#   commit <git rev-parse HEAD>
#   tree clean|dirty
#   sha256 <hex of the archive>
# Every archive the script verifies needs a stamp that matches the current tag,
# HEAD, and the archive's bytes, and --publish also needs tree clean. A build
# run first deletes SHA256SUMS, latest.txt, and every other platform's archive
# whose stamp is not this tag at a clean HEAD, so leftovers from an earlier run
# never join this one.
#
# Usage:
#   scripts/cxn-release.sh [--out DIR] [--platform P]... [--no-build] [--smoke]
#                          [--publish] [--repo OWNER/NAME]
#   scripts/cxn-release.sh --print-version
#
#   --out DIR       where the assets go (default: zig-out/dist, which git ignores)
#   --platform P    limit building, packaging, and smoke tests to P (repeatable)
#   --no-build      use the archives already in DIR instead of building; each
#                   needs a stamp that matches the current tag and HEAD
#   --smoke        smoke-test every selected platform's archive; the host must
#                   run that platform. Without it, a build smoke-tests only the
#                   archive for the host platform, when it built one.
#   --publish       create the GitHub release as a draft, upload every asset,
#                   then publish it. Refuses on a dirty tree, when HEAD is not
#                   tagged v<version>, when an archive's stamp is not this tag
#                   at this clean commit, or when the release is already
#                   published.
#   --repo R        GitHub repository (default: $GITHUB_REPOSITORY, then
#                   OpenSecurity-Infosec/cxn)
#   --print-version print <version> and exit
#
# Without --publish, nothing leaves this machine: the script prints the tag and
# gh commands instead of running them.
set -euo pipefail

ALL_PLATFORMS=(linux-x86_64 linux-aarch64 macos-x86_64 macos-aarch64)
ARCHIVE_MEMBERS=(cxn LICENSE THIRD_PARTY_NOTICES.md)
DEFAULT_REPO="OpenSecurity-Infosec/cxn"

die() {
  printf 'cxn-release: %s\n' "$*" >&2
  exit 1
}

usage() {
  sed -n '/^# Usage:/,/^# gh commands instead/p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

out_dir="zig-out/dist"
selected=()
build=1
smoke_all=0
publish=0
repo="${GITHUB_REPOSITORY:-$DEFAULT_REPO}"
print_version=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --out)
      [ "$#" -ge 2 ] || usage
      out_dir="$2"
      shift 2
      ;;
    --platform)
      [ "$#" -ge 2 ] || usage
      selected+=("$2")
      shift 2
      ;;
    --no-build) build=0; shift ;;
    --smoke) smoke_all=1; shift ;;
    --publish) publish=1; shift ;;
    --repo)
      [ "$#" -ge 2 ] || usage
      repo="$2"
      shift 2
      ;;
    --print-version) print_version=1; shift ;;
    -h | --help) usage ;;
    *) printf 'cxn-release: unknown argument: %s\n' "$1" >&2; usage ;;
  esac
done

read_version() {
  local v
  v="$(sed -n 's/^pub const version = "\(.*\)";$/\1/p' src/constellation/runtime.zig)"
  [[ "$v" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
    die "src/constellation/runtime.zig version '$v' is not X.Y.Z"
  printf '%s\n' "$v"
}

version="$(read_version)"
tag="v$version"
if (( print_version )); then
  printf '%s\n' "$version"
  exit 0
fi

zig_target() {
  # Linux builds pin musl so the binary is static and runs on any distribution.
  case "$1" in
    linux-x86_64) echo x86_64-linux-musl ;;
    linux-aarch64) echo aarch64-linux-musl ;;
    macos-x86_64) echo x86_64-macos ;;
    macos-aarch64) echo aarch64-macos ;;
    *) die "unknown platform '$1' (expected one of: ${ALL_PLATFORMS[*]})" ;;
  esac
}

host_platform() {
  local os arch
  case "$(uname -s)" in
    Darwin) os=macos ;;
    Linux) os=linux ;;
    *) return 0 ;;
  esac
  case "$(uname -m)" in
    arm64 | aarch64) arch=aarch64 ;;
    x86_64 | amd64) arch=x86_64 ;;
    *) return 0 ;;
  esac
  printf '%s-%s\n' "$os" "$arch"
}

sha256_line() {
  # Prints "<hex>  <name>" for a file in the current directory.
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1"
  else
    shasum -a 256 "$1"
  fi
}

if [ "${#selected[@]}" -eq 0 ]; then
  selected=("${ALL_PLATFORMS[@]}")
fi
for p in "${selected[@]}"; do
  zig_target "$p" >/dev/null
done

mkdir -p "$out_dir"
out_dir="$(cd "$out_dir" && pwd)"
work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

# The stamps record the commit and tree state each archive was built from.
head_commit="$(git rev-parse --verify HEAD)" || die "cannot read HEAD; run from a git checkout"
exclude=()
case "$out_dir/" in
  "$repo_root/"*) exclude=(":(exclude)${out_dir#"$repo_root/"}") ;;
esac
dirty="$(git status --porcelain --untracked-files=all -- . ${exclude[@]+"${exclude[@]}"})"
if [ -z "$dirty" ]; then
  tree_state=clean
else
  tree_state=dirty
fi

# A published release must come from the tagged, clean commit, so check that
# before spending minutes on a build.
if (( publish )); then
  command -v gh >/dev/null 2>&1 || die "--publish needs the gh CLI"
  [ "$tree_state" = clean ] || die "the working tree is not clean:
$dirty"
  git tag --points-at HEAD | grep -qx "$tag" || die "HEAD is not tagged $tag"
fi

archive_sha256() {
  # Prints the hex SHA-256 of a file in the current directory.
  sha256_line "$1" | awk '{ print $1 }'
}

stamp_field() {
  # Prints the value of the "<key> <value>" line in a stamp file.
  sed -n "s/^$2 //p" "$1"
}

write_stamp() {
  local archive="$1"
  (
    cd "$out_dir"
    printf 'tag %s\ncommit %s\ntree %s\nsha256 %s\n' \
      "$tag" "$head_commit" "$tree_state" "$(archive_sha256 "$archive")" >"$archive.stamp"
  )
}

stamp_problem() {
  # Prints why an archive's stamp does not tie it to this release, or nothing
  # when it does. A dirty stamp passes only while the tree is dirty too, which
  # --publish never allows.
  local archive="$1" stamp s_tag s_commit s_tree s_sha
  stamp="$out_dir/$archive.stamp"
  if [ ! -f "$stamp" ]; then
    printf 'it has no stamp %s.stamp' "$archive"
    return 0
  fi
  s_tag="$(stamp_field "$stamp" tag)"
  s_commit="$(stamp_field "$stamp" commit)"
  s_tree="$(stamp_field "$stamp" tree)"
  s_sha="$(stamp_field "$stamp" sha256)"
  if [ "$s_tag" != "$tag" ] || [ "$s_commit" != "$head_commit" ]; then
    printf 'its stamp says %s at %s, not %s at %s' \
      "${s_tag:-?}" "${s_commit:-?}" "$tag" "$head_commit"
  elif [ "$s_tree" != clean ] && [ "$tree_state" != dirty ]; then
    printf 'its stamp says it was built from a %s tree' "${s_tree:-?}"
  elif [ "$s_sha" != "$(cd "$out_dir" && archive_sha256 "$archive")" ]; then
    printf 'its stamp records SHA-256 %s, which is not the archive' "${s_sha:-?}"
  fi
}

remove_platform_files() {
  rm -f "$out_dir/cxn-$1.tar.gz" "$out_dir/cxn-$1.tar.gz.sha256" "$out_dir/cxn-$1.tar.gz.stamp"
}

# SHA256SUMS and latest.txt are written again below only when every archive
# passes, so a run that stops early never leaves an older pair behind.
rm -f "$out_dir/SHA256SUMS" "$out_dir/latest.txt"

# A build keeps another platform's archive only when its stamp is this tag at
# a clean HEAD, so a subset run never mixes in leftovers from an older build.
if (( build )); then
  for p in "${ALL_PLATFORMS[@]}"; do
    [[ " ${selected[*]} " == *" $p "* ]] && continue
    a="cxn-$p.tar.gz"
    [ -e "$out_dir/$a" ] || [ -e "$out_dir/$a.sha256" ] || [ -e "$out_dir/$a.stamp" ] || continue
    if [ ! -f "$out_dir/$a" ] || [ ! -f "$out_dir/$a.stamp" ] ||
      [ "$(stamp_field "$out_dir/$a.stamp" tree)" != clean ] ||
      [ -n "$(stamp_problem "$a")" ]; then
      printf '==> removing stale %s from %s\n' "$a" "$out_dir"
      remove_platform_files "$p"
    fi
  done
fi

build_platform() {
  local platform="$1" target prefix stage archive
  target="$(zig_target "$platform")"
  prefix="$work_dir/build-$platform"
  stage="$work_dir/stage-$platform"
  archive="cxn-$platform.tar.gz"

  printf '==> building %s (%s)\n' "$platform" "$target"
  remove_platform_files "$platform"
  zig build -Doptimize=ReleaseSafe -Dtarget="$target" -Dcpu=baseline -p "$prefix"

  # install copies bytes, so the archived cxn is a regular file even if the
  # build ever installs it as a link.
  mkdir -p "$stage"
  install -m 755 "$prefix/bin/cxn" "$stage/cxn"
  install -m 644 LICENSE THIRD_PARTY_NOTICES.md "$stage/"

  # ustar carries no extended attributes, COPYFILE_DISABLE keeps macOS tar
  # from adding ._ files, and gzip -n leaves out the name and timestamp.
  if tar --version 2>/dev/null | grep -q 'GNU tar'; then
    tar --format=ustar --owner=0 --group=0 --numeric-owner \
      -C "$stage" -cf - "${ARCHIVE_MEMBERS[@]}"
  else
    COPYFILE_DISABLE=1 tar --format ustar --uid 0 --gid 0 \
      -C "$stage" -cf - "${ARCHIVE_MEMBERS[@]}"
  fi | gzip -n -9 >"$out_dir/$archive"

  (cd "$out_dir" && sha256_line "$archive" >"$archive.sha256")
  write_stamp "$archive"
}

verify_platform() {
  local platform="$1" archive listing expected dest problem
  archive="cxn-$platform.tar.gz"
  [ -f "$out_dir/$archive" ] || die "missing $out_dir/$archive"
  [ -f "$out_dir/$archive.sha256" ] || die "missing $out_dir/$archive.sha256"

  (cd "$out_dir" && [ "$(cat "$archive.sha256")" = "$(sha256_line "$archive")" ]) ||
    die "$archive.sha256 does not match $archive"

  problem="$(stamp_problem "$archive")"
  [ -z "$problem" ] || die "refusing $out_dir/$archive: $problem. Rebuild it from this commit."

  listing="$(tar -tzf "$out_dir/$archive" | LC_ALL=C sort)"
  expected="$(printf '%s\n' "${ARCHIVE_MEMBERS[@]}" | LC_ALL=C sort)"
  [ "$listing" = "$expected" ] ||
    die "$archive holds [$(echo "$listing" | tr '\n' ' ')], expected [$(echo "$expected" | tr '\n' ' ')]"

  dest="$work_dir/verify-$platform"
  mkdir -p "$dest"
  tar -xzf "$out_dir/$archive" -C "$dest"
  if [ ! -f "$dest/cxn" ] || [ -L "$dest/cxn" ]; then
    die "$archive: cxn is not a regular file"
  fi
  [ -x "$dest/cxn" ] || die "$archive: cxn is not executable"
  printf '==> verified %s\n' "$archive"
}

smoke_platform() {
  local platform="$1" dest home reported
  dest="$work_dir/verify-$platform"
  home="$work_dir/home-$platform"
  mkdir -p "$home"
  printf '==> smoke-testing %s\n' "$platform"
  HOME="$home" scripts/smoke-binary.sh "$dest/cxn"
  reported="$(HOME="$home" "$dest/cxn" --version)"
  case "$reported" in
    "cxn $version "*) printf 'cxn --version: %s\n' "$reported" ;;
    *) die "$platform reports '$reported', expected 'cxn $version ...'" ;;
  esac
}

if (( build )); then
  for p in "${selected[@]}"; do
    build_platform "$p"
  done
fi

for p in "${selected[@]}"; do
  verify_platform "$p"
done

host="$(host_platform)"
for p in "${selected[@]}"; do
  if (( smoke_all )) || { (( build )) && [ "$p" = "$host" ]; }; then
    smoke_platform "$p"
  fi
done

complete=1
for p in "${ALL_PLATFORMS[@]}"; do
  [ -f "$out_dir/cxn-$p.tar.gz" ] || complete=0
done

if (( ! complete )); then
  if (( publish )); then
    die "--publish needs every platform's archive in $out_dir"
  fi
  printf '==> %s holds only some platforms; skipped SHA256SUMS and latest.txt\n' "$out_dir"
  exit 0
fi

for p in "${ALL_PLATFORMS[@]}"; do
  if [[ " ${selected[*]} " != *" $p "* ]]; then
    verify_platform "$p"
  fi
done

assets=()
: >"$out_dir/SHA256SUMS"
for p in "${ALL_PLATFORMS[@]}"; do
  cat "$out_dir/cxn-$p.tar.gz.sha256" >>"$out_dir/SHA256SUMS"
  assets+=("$out_dir/cxn-$p.tar.gz" "$out_dir/cxn-$p.tar.gz.sha256")
done
printf '%s' "$tag" >"$out_dir/latest.txt"
assets+=("$out_dir/SHA256SUMS" "$out_dir/latest.txt")

printf '==> release %s assets in %s\n' "$tag" "$out_dir"
cat "$out_dir/SHA256SUMS"

# The notes are the `## <version>` section of docs/cxn/CHANGELOG.md, when it
# has one; otherwise GitHub generates them.
notes_file="$work_dir/notes.md"
if [ -f docs/cxn/CHANGELOG.md ]; then
  awk -v heading="## $version" '
    $0 == heading { found = 1; next }
    found && /^## / { exit }
    found { print }
  ' docs/cxn/CHANGELOG.md | sed '/./,$!d' >"$notes_file"
fi
if [ -s "$notes_file" ]; then
  notes_args=(--notes-file "$notes_file")
  notes_hint="--notes-file <docs/cxn/CHANGELOG.md section $version>"
else
  notes_args=(--generate-notes)
  notes_hint="--generate-notes"
fi

if (( ! publish )); then
  cat <<EOF

Not published. To publish $tag from a clean tree at the release commit:
  git tag $tag
  git push origin refs/tags/$tag
Pushing the tag starts .github/workflows/cxn-release.yml, which publishes the
release itself. Only when that workflow cannot run, publish from here with
  scripts/cxn-release.sh --out $out_dir --no-build --publish
which runs:
  gh release create $tag --repo $repo --draft --verify-tag --title "cxn $tag" $notes_hint <assets>
  gh release edit $tag --repo $repo --draft=false --latest
EOF
  exit 0
fi

# The registry's hourly updater reads every published release, so the release
# stays a draft until every asset is uploaded.
if state="$(gh release view "$tag" --repo "$repo" --json isDraft --jq .isDraft 2>/dev/null)"; then
  [ "$state" = "true" ] || die "release $tag is already published on $repo"
  printf '==> resuming draft release %s\n' "$tag"
  gh release upload "$tag" --repo "$repo" --clobber "${assets[@]}"
else
  gh release create "$tag" --repo "$repo" --draft --verify-tag \
    --title "cxn $tag" "${notes_args[@]}" "${assets[@]}"
fi
gh release edit "$tag" --repo "$repo" --draft=false --latest
printf '==> published %s on %s\n' "$tag" "$repo"
