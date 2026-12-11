# Releasing cxn

A cxn release is a GitHub release on `OpenSecurity-Infosec/cxn` with tag `v<version>`. `cxn upgrade` installs from it, and the ACP Registry entry points at its archives. `.github/workflows/cxn-release.yml` publishes it when the tag is pushed. `scripts/cxn-release.sh` does the packaging in both the workflow and a local release, so they produce the same files.

## One-time setup

**Disable upstream's publishing workflows on the fork.** `release.yml`, `dev-release.yml`, `publish-libfx.yml`, and `cdn-backfill.yml` come from upstream `fx` and have no repository guard, so they run on `OpenSecurity-Infosec/cxn`. `release.yml` already runs on every push to `main` and fails only at macOS signing. If it ever got further, it would push an `fx` tag such as `v0.0.18` and publish an `fx` release here, which `cxn upgrade` and the ACP Registry updater would both read. Disable them once; the setting survives upstream merges:

```bash
gh workflow disable release.yml -R OpenSecurity-Infosec/cxn
gh workflow disable dev-release.yml -R OpenSecurity-Infosec/cxn
gh workflow disable publish-libfx.yml -R OpenSecurity-Infosec/cxn
gh workflow disable cdn-backfill.yml -R OpenSecurity-Infosec/cxn
```

**Keep upstream tags out of your clone.** A clone that fetched `upstream` holds `fx` tags such as `v0.4.3`, which would collide with a future cxn `v0.4.x`:

```bash
git config remote.upstream.tagOpt --no-tags
```

Never run `git push --tags`. Push one tag at a time by its full ref.

## Release steps

1. **Bump the version.** Change `pub const version` in `src/constellation/runtime.zig`. It is the only cxn version: `cxn --version`, ACP `agentInfo.version`, `cxn status`, and the release tag all read it. Leave `src/main.zig`'s version alone; it is the upstream `fx` version. `tests/e2e/constellation-harness.test.ts` reads the version from `runtime.zig`, so it needs no change. Update anything else that names the old number. This search, shown for an old version of `0.2.0`, also finds it written as a regular expression, such as `0\.2\.0`:

   ```bash
   git grep -nE '(^|[^0-9.])0\\?\.2\\?\.0($|[^0-9])' -- src tests docs/cxn ':!docs/cxn/CHANGELOG.md'
   ```

   Change the matches that describe the current version, such as `docs/cxn/README.md`. Leave test fixtures that use a fixed example version and notes that say since which version something holds.

2. **Write the notes.** Add a `## X.Y.Z` section to `docs/cxn/CHANGELOG.md`. That section becomes the release notes. Without it, GitHub generates notes from the merged pull requests.

3. **Merge to `main`** and wait for CI to pass on the merge commit.

4. **Dry run (optional).** Run the workflow without publishing, or build locally:

   ```bash
   gh workflow run cxn-release.yml --ref main          # dry_run defaults to true
   scripts/cxn-release.sh                               # assets in zig-out/dist
   ```

5. **Tag and push the tag:**

   ```bash
   git tag vX.Y.Z <merge-commit>
   git push origin refs/tags/vX.Y.Z
   ```

6. **Watch `cxn Release`.** It checks that the tag equals `v` plus `runtime.zig`'s version, cross-compiles the four targets on Linux, smoke-tests each archive on a native runner (`scripts/smoke-binary.sh` and `cxn --version`), and then publishes. It creates the release as a draft, uploads every asset, and only then makes it public, so nothing reads a release with missing assets. A rerun after a failed upload resumes the draft. A release that is already public is never changed. Each ref has its own run queue, so a dry run or a newer tag cannot cancel this tag's pending run. If the run still shows as cancelled, the tag is not released: re-run it with `gh run rerun <run-id> -R OpenSecurity-Infosec/cxn`.

7. **Check the result:**

   ```bash
   gh release view vX.Y.Z -R OpenSecurity-Infosec/cxn
   curl -fsSL https://github.com/OpenSecurity-Infosec/cxn/releases/latest/download/latest.txt
   ```

### Local fallback

When the workflow cannot run, publish from a clean checkout of the tagged commit:

```bash
git checkout vX.Y.Z
scripts/cxn-release.sh --publish
```

The script refuses when the tree is dirty, when `HEAD` is not tagged `v<version>`, when an archive was not built from this commit, or when the release is already public. It uses the same draft, upload, publish order as the workflow. Pushing the tag also starts the workflow, so cancel that run first if you publish locally. Without `--publish`, the script builds, packages, and verifies, then prints the commands it would run. macOS can smoke-test only its own architecture; the Linux and Intel macOS archives are tested only by the workflow.

## Asset contract

Every release has exactly these assets. Their names never contain the version, because the ACP Registry updater rewrites only the `/v<version>/` part of each URL.

| Asset | Contents |
|---|---|
| `latest.txt` | `v<version>`, no trailing newline |
| `cxn-<platform>.tar.gz` | `cxn`, `LICENSE`, and `THIRD_PARTY_NOTICES.md` at the archive root; `cxn` is a regular file, not a link |
| `cxn-<platform>.tar.gz.sha256` | `<hex>  cxn-<platform>.tar.gz`, as `sha256sum` writes it |
| `SHA256SUMS` | the four `.sha256` lines |

`<platform>` is `linux-x86_64`, `linux-aarch64`, `macos-x86_64`, or `macos-aarch64`.

### Build stamps

Next to each archive, the script also writes `cxn-<platform>.tar.gz.stamp`. It is never uploaded to the release. It records the tag, the commit (`git rev-parse HEAD`), whether the tree was clean, and the archive's SHA-256. The workflow uploads it with the archive between jobs, so the smoke and publish jobs can check it.

The script refuses any archive whose stamp names a different tag or commit or a different SHA-256, or that has no stamp. `--publish` also refuses an archive built from a dirty tree. So `--no-build --publish` cannot publish archives left over from an earlier version.

A build run first deletes `SHA256SUMS`, `latest.txt`, and each other platform's archive whose stamp is not the current tag at a clean `HEAD`. A run that builds only some platforms therefore keeps archives built at this commit and never picks up older ones.

How each target is built:

- `zig build -Doptimize=ReleaseSafe -Dcpu=baseline` with Zig 0.17.1.
- Linux targets are `x86_64-linux-musl` and `aarch64-linux-musl`. Zig's default Linux target already links statically; naming musl keeps the binaries static and distribution-independent if that default ever changes.
- macOS binaries carry only the linker's ad-hoc signature and are not notarized. A download through `cxn upgrade` or an ACP client carries no quarantine flag, so macOS runs it. An archive downloaded with a browser needs `xattr -d com.apple.quarantine cxn` first.

The binary must be named `cxn`: the executable name is what turns on cxn mode.

## How `cxn upgrade` uses a release

Since 0.2.1, `cxn upgrade` reads only stable cxn releases:

1. It fetches `https://github.com/OpenSecurity-Infosec/cxn/releases/latest/download/latest.txt`. GitHub's `latest` is the newest release that is neither a draft nor a prerelease.
2. If that version is newer than the running one, it downloads `releases/download/v<version>/cxn-<platform>.tar.gz` and its `.sha256`, checks the archive's SHA-256, extracts `cxn` from the archive root, and replaces the running binary.

So a release is not installable until it is public with all its assets, and a release named anything other than `v<X.Y.Z>` is never offered.

## ACP Registry entry

The registry at `agentclientprotocol/registry` lists agents as `<id>/agent.json` plus `<id>/icon.svg`. The cxn sources are `docs/cxn/registry/agent.json`, a template with version `0.0.0` and zero digests, and `docs/cxn/registry/icon.svg`, a 16 by 16 `currentColor` icon.

**First submission**, after the first release is public:

```bash
scripts/cxn-registry-entry.sh --release vX.Y.Z --out <registry-checkout>/cxn/agent.json
cp docs/cxn/registry/icon.svg <registry-checkout>/cxn/icon.svg
cd <registry-checkout>
uv run --with jsonschema python3 .github/workflows/build_registry.py --agents cxn
python3 .github/workflows/verify_agents.py --auth-check --agent cxn
```

`--release` reads the SHA-256 digests GitHub computed for the uploaded assets. `--dist zig-out/dist` reads them from a local build instead, which is useful before the release is public; set `SKIP_URL_VALIDATION=1` for `build_registry.py` then, because the archive URLs do not exist yet. The auth check starts `cxn acp` with an empty `HOME` and no credentials and needs `initialize` to return an `agent` or `terminal` auth method, which cxn does since 0.2.1. Open the pull request against `agentclientprotocol/registry`; maintainers review entries by hand.

**Later releases** need no pull request. The registry's hourly updater finds the newest public `vX.Y.Z` release here, rewrites the version in each archive URL, takes each archive's digest from GitHub, reruns the auth check, and commits the update. It keeps working as long as:

- tags stay `vX.Y.Z`, with no prefix or prerelease suffix,
- asset names stay the same and free of the version,
- each release is public only after all its assets are uploaded,
- no other kind of release, such as an upstream `fx` one, is ever published as stable here; the updater would take it for a cxn version.

Use `scripts/cxn-registry-entry.sh` again only to repair the entry or change a field other than the version and digests.
