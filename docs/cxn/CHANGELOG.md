# cxn changelog

Each `## <version>` section becomes the GitHub release notes for tag `v<version>`. `scripts/cxn-release.sh` copies the section from its heading up to the next `## ` heading, so keep each release under a single heading. The root `CHANGELOG.md` belongs to upstream `fx`.

## 0.2.2

**Resumed ACP sessions keep working after tool-calling turns.**

### Bug Fixes

- A resumed session whose history holds a reasoning-only assistant reply ahead of tool calls no longer fails its next prompt with `ProviderReplayProjectionUnavailable`. The reasoning items are replayed ahead of their function calls, and replay state that cannot be projected is omitted instead of failing the turn.

## 0.2.1

**`cxn upgrade` installs cxn releases from GitHub, and you can sign in to Constellation Router from the terminal or from an ACP client.**

### New Features

- `cxn upgrade` downloads the latest cxn release from `OpenSecurity-Infosec/cxn` on GitHub, checks the archive against its published SHA-256, and replaces the running `cxn` binary.
- `cxn login` saves a Constellation Router key, and `cxn logout` removes it.
- ACP clients can offer terminal sign-in: `initialize` lists a terminal auth method that runs `cxn login`.

### Bug Fixes

- The Constellation key file stays readable only by you (mode 0600) when cxn saves refusal settings.
- ACP `initialize` no longer fails when no Constellation key is configured, so a client can start cxn and then sign in.
