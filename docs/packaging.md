# Packaging Crypt

## Crypt desktop releases

The repository, the downloads and the application are **Crypt** (`Crypt.app`, bundle ID
`ly.anoma.inbox`, executables `inbox` and `inboxctl`). See `.github/workflows/release.yml` and `scripts/` for the current build and signing steps.

Only `anomalyco/crypt`’s **dev** branch releases the app. Each push publishes the
dev channel. Dispatch **Release** from dev with `channel=check` (the default),
`dev` or `stable`. Check signs and verifies the dev build without uploading to the
release service or changing a feed. Stable is the production cut. Every job uses
the run’s commit; no ref input selects another one. All three modes use the same
workflow run number as their build number (including CFBundleVersion); dev and
check use `0.0.0-dev-<run number>`. Dispatch a fresh run rather than rerunning a job.

### Headless Linux server

On Linux with systemd, replace the hostname with your HTTPS proxy’s name:

```sh
curl -fsSL https://anoma.ly/crypt/install | sh -s -- --server --host mail.example.com
```

Open the printed one-use link within five minutes and press **Connect**. Continue to mail, or set a password for **inbox**. Bookmark the password setup page to return to it from the same browser. The installer never prints the password. It installs only `inboxctl` (also the service process), the browser assets and a restarting user unit. It asks logind to enable lingering without a prompt; if system policy refuses, the one-line error gives the administrator command. Crypt never needs to run as root.

Without `--host`, Enter accepts this machine’s tailnet DNS name, or loopback if none is detected. A named host needs an existing HTTPS reverse proxy (including a Tailscale Serve proxy for a tailnet name), forwarding WebSockets and preserving Host and overwriting X-Forwarded-Proto. The backend stays on loopback; its actual port is in `inboxctl service status`. For loopback, use an SSH local forward on that port. The installer does not issue certificates, publish DNS, open public ports or replace existing proxy routes.

In a terminal questions use `/dev/tty`; on a headless machine without a keyring, Enter accepts owner-only files. With `--yes`, accept the same defaults without a terminal. Without a terminal or `--yes`, choose `--file-credentials` or `--keyring-only` when there is no keyring. Rerun to upgrade: previous answers, allowed hosts, mail, password and browser sessions are kept. If no browser has connected, the installer prints a fresh link. Run with `--uninstall` to remove the service and executable but keep mail and settings. Lingering belongs to the user and is left alone.

**Credential storage:** only the server installer offers files. A locked keyring or a denied write does not select files. Crypt stores each account
credential under a generated handle in `profile/credential-files` (0700), in an atomic 0600
file. These are plaintext: processes running as this user, root and anyone reading an unencrypted
backup can read them. Use a dedicated Unix account and encrypted storage/backups, or use an
unlocked Secret Service. Systemd credentials are provisioned before a service starts; they do
not provide writable per-account slots for a browser add or token rotation. A session kernel
keyring does not retain the credentials across a reboot. Protect or exclude this directory in backups; do not share the profile.
If a Secret Service becomes available later, it takes precedence: sign the account in again to
put its credential there; removal clears the local item. Files and tokens are never mesh data.

The local MCP client can run `~/.local/bin/inboxctl mcp` on this Linux server (or use
`--profile PATH mcp` for a chosen profile); use stdio over SSH from another computer.
There is no public MCP endpoint.

### Cutting a production release

1. Raise `VERSION` to a new X.Y.Z, write `changelog/X.Y.Z.md`, and merge the reviewed
   commit to dev.
2. Test that commit’s **signed dev build**. On Apple silicon, install
   [the dev DMG](https://anoma.ly/release/crypt/desktop/dev/macos-arm64-dmg)
   (Intel: [dev DMG](https://anoma.ly/release/crypt/desktop/dev/macos-x64-dmg)).
   The binary is built for dev; there is no Settings channel switch.
3. On the tested `dev` commit, dispatch the **Release** workflow with `channel=check`
   (`gh workflow run release.yml --ref dev -f channel=check`). Follow the run link, check that SHA,
   and check the platform summary. Check exercises the tag permission by creating
   and deleting `v0.0.0-test-<run number>`; it creates no GitHub release.
4. With the same tested commit still at the tip of dev, dispatch **Release** with
   `channel=stable` (`gh workflow run release.yml --ref dev -f channel=stable`).
   The command dispatches only. After CI, all platform checks and the atomic stable
   publish succeed, the final job tags that run’s commit `vX.Y.Z` and creates the
   GitHub release with the changelog summary first, followed by its Markdown without
   frontmatter or Icon/Media/Links directives. Signed downloads are
   served by the release service. If dev moved, test the new candidate first.

**Homepage links** (302 redirects, available after the first stable publish):

| Platform | Latest stable |
| --- | --- |
| macOS, Apple silicon | https://anoma.ly/release/crypt/desktop/stable/macos-arm64-dmg |
| macOS, Intel | https://anoma.ly/release/crypt/desktop/stable/macos-x64-dmg |
| Windows x64 | https://anoma.ly/release/crypt/desktop/stable/windows-x64-setup |
| Linux x64 | https://anoma.ly/release/crypt/desktop/stable/linux-x64-appimage |
| Linux arm64 | https://anoma.ly/release/crypt/desktop/stable/linux-arm64-appimage |

On Linux the corresponding `linux-{x64,arm64}-deb` targets install with the system
package manager. For a user-owned, self-updating installation, download
https://anoma.ly/release/crypt/desktop/stable/linux-install and run it with Bash.
It needs curl, jq, xxd, flock, OpenSSL with Ed25519 support and squashfs-tools. It writes
`~/.local/bin/inbox` and an install receipt. Windows also has a portable ZIP at
`windows-x64`. Append `/info` to a download link for its size, version and SHA-256.

**Update contract.** Every
platform reads `https://anoma.ly/release/crypt/desktop/{dev,stable}.json`, not a
Sparkle appcast. Both channels use the **production** release service. Its JSON
controls rollout over HTTPS. Its immutable `update-json` and `update-sig` targets
authenticate the app, artifact, channel, version, build and platform digests with
Crypt's Ed25519 key; the client checks the selected download's length and SHA-256
as it writes. Only a signed build number strictly greater than the number compiled into
the running binary can be offered or staged, regardless of channel or version label.
To ship a revert, rebuild the reverted source with a new number. The service's outer
rollout manifest is not itself Ed25519-signed.

An officially stamped GUI starts checking after its profile guard, then hourly; debug,
lab, unstamped, headless and service processes do not check. Settings offers a manual
check. A directly installed update waits for a normal quit or restart, with the draft
save and service shutdown first. On Mac, the bundle must be replaceable; the new app
is checked against Anomaly's Developer ID and Gatekeeper before an atomic bundle swap.
On Windows the default per-user installation uses the signed, timestamped setup. The installed Windows GUI and the downloaded setup must both pass Authenticode verification. On
Linux the installer-owned AppImage is replaced atomically. A managed, portable or
read-only install opens its verified release's download on a manual check when an
update exists, instead of overwriting the package manager's files.

**Workflow boundaries.** Build jobs run repository code without secrets or an OIDC
token. The macOS signing job accepts only the expected Crypt tar entries, preserves the
transitional GUI/CLI designated requirement, checks the actual Anomaly signer (`5NZ4Q7NXJ4`), and signs the
network helper with its separate identity. It notarizes and staples the app before
creating the update ZIP, then signs, notarizes and staples the DMG. A separate job
runs the existing release guard checks on the stapled app. Windows signs the two
binaries via Azure Artifact Signing, packages them on a fresh unprivileged runner
using `bundle-win.ps1 -SkipBuild`, then signs the installer. A fresh runner installs it under a temporary directory and
registry key, compares the installed files with the signed ZIP, then uninstalls it.
Downstream jobs request the immutable artifact IDs reported by their producers. There is no unsigned
release fallback. Linux uses `scripts/bundle-linux`. One publishing job waits for CI and
every included platform, signs and verifies the digest map, uploads the targets, reads
each immutable file back and checks its hash, then changes the feed in one operation.
On check the same job stops after local signature verification. Missing signing values
omit the affected platforms from dev/check and are listed in the run summary; a
configured signer or verification that fails blocks the run. Stable requires all
platforms. Every platform needs Crypt’s feed signature: without the shared feed key
or its role there are no eligible downloads. The final tag job alone has
`contents: write`, no environment and no OIDC. Its built-in token does not trigger
tag-push workflows; do not substitute a PAT.

**One-time setup** (no Apple or Azure credential goes into this app repository):

1. Release-service owner: deploy the `crypt` registration on `anomalyco/release`
   to the production service. Scope the registry publisher (desktop channels dev/stable)
   and the secrets role entry in `anomalyco/secrets` to `refs/heads/dev` and
   `release.yml` in the `release` environment. Its deployment policy admits **dev
   only**. Protect dev, require code-owner review for `.github/`, deploy the scoped
   `crypt-release` IAM role, and allow the final job’s built-in token to create
   release tags and delete its test tag. Publishing uses GitHub OIDC; it needs no
   service API key.
2. Apple owner: authorize the shared AWS secrets `shared/APPLE_SIGNING_CERTIFICATE`
   and `shared/APPLE_NOTARY_KEY` (the same names as Hex). Set GitHub release-environment
   variables `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER_ID`, and `CRYPT_RELEASE_ROLE_ARN`.
   The personal Developer ID and its local notary profile are not distribution credentials.
3. Update-key owner: provision Crypt's Ed25519 private PEM in AWS Secrets Manager
   at `crypt/release/RELEASE_SIGNING_KEY`. Set the repository Actions variable
   `CRYPT_UPDATE_PUBLIC_KEY` to the corresponding 32 raw public bytes as 64 lowercase
   hex digits. Build jobs must be able to read this **public** variable. Preserve the
   keypair across releases; do not substitute another app's signing key.
4. Windows owner: authorize the `crypt` release environment in Azure's GitHub OIDC
   federation for the Anomaly certificate profile. Set release variables
   `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`,
   `AZURE_TRUSTED_SIGNING_ENDPOINT`, `AZURE_TRUSTED_SIGNING_ACCOUNT_NAME`, and
   `AZURE_TRUSTED_SIGNING_CERTIFICATE_PROFILE` as in Hex. Windows signs before any
   Windows target is published.

The separate `anomalyco/release-signing` service is a **manual** signer for already
successful runs; it does not publish a feed. This workflow uses Hex's protected
signing-role pattern, so it requires no entry in that manual signer's policy.
