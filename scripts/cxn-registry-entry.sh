#!/usr/bin/env bash
# cxn-registry-entry.sh: write the ACP Registry's cxn/agent.json for one cxn
# release. It fills the template docs/cxn/registry/agent.json with the
# release version, each archive URL, and each archive's SHA-256. The template
# owns every other field and the registry platform to asset mapping.
#
# Usage:
#   scripts/cxn-registry-entry.sh --dist DIR [--repo OWNER/NAME] [--out FILE]
#   scripts/cxn-registry-entry.sh --release vX.Y.Z [--repo OWNER/NAME] [--out FILE]
#
#   --dist DIR       read the version from DIR/latest.txt and hash the archives
#                    in DIR, as scripts/cxn-release.sh left them
#   --release TAG    read the digests GitHub computed for a published release
#                    (gh release view TAG --json assets)
#   --repo R         GitHub repository (default: OpenSecurity-Infosec/cxn)
#   --out FILE       write here instead of stdout
#
# The ACP Registry's own updater rewrites the version and digests on each later
# release, so this is needed for the first submission and to repair an entry.
set -euo pipefail

die() {
  printf 'cxn-registry-entry: %s\n' "$*" >&2
  exit 1
}

usage() {
  sed -n '/^# Usage:/,/^#   --out FILE/p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
template="$repo_root/docs/cxn/registry/agent.json"

dist=""
release=""
repo="OpenSecurity-Infosec/cxn"
out=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dist | --release | --repo | --out)
      [ "$#" -ge 2 ] || usage
      case "$1" in
        --dist) dist="$2" ;;
        --release) release="$2" ;;
        --repo) repo="$2" ;;
        --out) out="$2" ;;
      esac
      shift 2
      ;;
    -h | --help) usage ;;
    *) printf 'cxn-registry-entry: unknown argument: %s\n' "$1" >&2; usage ;;
  esac
done

if [ -n "$dist" ] && [ -n "$release" ]; then
  die "pass --dist or --release, not both"
fi

work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT
source_json="$work_dir/source.json"

sha256_hex() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

if [ -n "$dist" ]; then
  [ -f "$dist/latest.txt" ] || die "$dist/latest.txt is missing; run scripts/cxn-release.sh first"
  tag="$(cat "$dist/latest.txt")"
  {
    printf '{"tagName": "%s", "isDraft": false, "isPrerelease": false, "assets": [' "$tag"
    sep=""
    for archive in "$dist"/cxn-*.tar.gz; do
      [ -f "$archive" ] || continue
      name="$(basename "$archive")"
      hex="$(sha256_hex "$archive")"
      if [ -f "$archive.sha256" ] && [ "$(cut -d' ' -f1 <"$archive.sha256")" != "$hex" ]; then
        die "$name.sha256 does not match $name"
      fi
      printf '%s{"name": "%s", "digest": "sha256:%s"}' "$sep" "$name" "$hex"
      sep=", "
    done
    printf ']}\n'
  } >"$source_json"
elif [ -n "$release" ]; then
  command -v gh >/dev/null 2>&1 || die "--release needs the gh CLI"
  gh release view "$release" --repo "$repo" \
    --json tagName,isDraft,isPrerelease,assets >"$source_json"
else
  usage
fi

entry="$(python3 -I - "$template" "$source_json" "$repo" <<'PY'
import json
import posixpath
import re
import sys

template_path, source_path, repo = sys.argv[1:4]
with open(template_path) as f:
    entry = json.load(f)
with open(source_path) as f:
    source = json.load(f)

def fail(message):
    sys.exit(f"cxn-registry-entry: {message}")

tag = source["tagName"]
match = re.fullmatch(r"v(\d+\.\d+\.\d+)", tag)
if not match:
    fail(f"release tag {tag!r} is not vX.Y.Z")
if source.get("isDraft") or source.get("isPrerelease"):
    fail(f"release {tag} is a draft or prerelease; the registry reads only published releases")
version = match.group(1)

digests = {}
for asset in source.get("assets", []):
    digest = asset.get("digest") or ""
    if digest.startswith("sha256:"):
        digests[asset["name"]] = digest.removeprefix("sha256:").lower()

entry["version"] = version
for platform, target in entry["distribution"]["binary"].items():
    name = posixpath.basename(target["archive"])
    hex_digest = digests.get(name)
    if hex_digest is None:
        fail(f"{platform}: release {tag} has no digest for {name}")
    if not re.fullmatch(r"[0-9a-f]{64}", hex_digest) or set(hex_digest) == {"0"}:
        fail(f"{platform}: {name} has an invalid digest {hex_digest!r}")
    target["archive"] = f"https://github.com/{repo}/releases/download/{tag}/{name}"
    target["sha256"] = hex_digest

print(json.dumps(entry, indent=2))
PY
)"

if [ -n "$out" ]; then
  printf '%s\n' "$entry" >"$out"
else
  printf '%s\n' "$entry"
fi
