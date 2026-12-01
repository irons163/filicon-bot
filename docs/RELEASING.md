# macOS release procedure

Filicon has two explicit release tiers. `local` defaults to an ad-hoc-signed
bundle for development; it can also use an explicitly supplied Developer ID
identity and notarization profile to prepare a signed test candidate.
`production` is fail-closed: it requires a Developer ID Application identity,
notarization profile, signed update feed, and clean ZIP and DMG verification.

## Local artifact

```sh
VERSION=1.0.0 BUILD_NUMBER=100 RELEASE_TIER=local \
  ./scripts/release-macos.sh
```

With the default signing arguments, this result is ad-hoc signed and is not
notarized. Supplying both `SIGN_IDENTITY` and `NOTARY_PROFILE` instead signs and
notarizes the local-tier app and DMG. Even then it remains a test candidate:
unless an update feed is configured, it does not contain the production update
URL and signing key, and notarization alone does not complete the publication
gate below.

## Historical release context

The release pipeline is implemented. A previous release recorded an Ed25519
update-feed signing key in the Keychain under service
`com.filicon.app.update-feed-signing-key` and account `production`, and a
validated `filicon-notary` profile. These are historical observations, not
proof that a key or profile is presently available or suitable for a new
release. Release `v0.18.0` is published at
https://github.com/irons163/filicon-bot/releases/tag/v0.18.0 with the immutable
ZIP/DMG, signed `stable.json`, and `SHA256SUMS`; the feed base URL is the
release's download endpoint. External release values and private key material
are never committed.

## Production prerequisites

- A `Developer ID Application: …` identity installed in the signing keychain.
- A `notarytool` Keychain profile created with `xcrun notarytool store-credentials`.
- A 32-byte Ed25519 update-feed private key. On this Mac,
  `release-macos.sh` loads the default Keychain item automatically; CI may
  supply `FILICON_UPDATE_PRIVATE_KEY_BASE64` as a secret. The Keychain loader
  refuses to print unless invoked by the release process with its explicit
  flag. Never commit the private key.
- A stable HTTPS directory for the update channel manifests. Set it with
  `FEED_BASE_URL`. The app looks up this directory after each upgrade.
- An HTTPS directory for the immutable ZIP. Set `ARTIFACT_BASE_URL` when
  these downloads use a different directory. It defaults to `FEED_BASE_URL`.

The replacement update key for Build 267 uses the `production-v2` account
in the signing Mac's Keychain. Set the account before packaging or signing
manifests for releases that use that key.

```sh
export FILICON_UPDATE_KEYCHAIN_ACCOUNT=production-v2
```

For a first release or a deliberate key transition, use an empty Keychain
entry for the new signing key.

```sh
./scripts/generate-update-feed-key.swift
```

Then run the production release:

```sh
VERSION=1.0.0 \
BUILD_NUMBER=100 \
RELEASE_TIER=production \
SIGN_IDENTITY='Developer ID Application: Example, Inc. (TEAMID)' \
NOTARY_PROFILE=filicon-notary \
FEED_BASE_URL='https://downloads.example.com/filicon/updates' \
ARTIFACT_BASE_URL='https://downloads.example.com/filicon/releases/1.0.0' \
FILICON_UPDATE_PRIVATE_KEY_BASE64='…' \
./scripts/release-macos.sh
```

Add `--preflight` to check the release configuration, local signing identity,
key encoding, and output path before a build. The Apple service checks the
notarization profile when the release is submitted. The script defaults the
manifest's minimum macOS version to the app's `LSMinimumSystemVersion`. Use
`MINIMUM_SYSTEM_VERSION` to require a newer version.

The script refuses a non-empty release directory and checks the required
settings before creating artifacts. Each run assembles its files in a
temporary directory under `dist`. It builds and signs the app and nested
helpers, submits and staples the app, creates the ZIP, then signs, notarizes
and staples the DMG. It writes the ZIP's Ed25519 signature, size and SHA-256
to the selected channel manifest, verifies both clean-install containers,
and writes `SHA256SUMS`. The verified app, installers and manifests then
appear together in `dist/release-<version>-<build>`. After a failure, rerun
with the same build number once the cause is fixed.

If you have an already signed production `Filicon.app` from that build, pass
`--resume-from /absolute/path/to/Filicon.app` with the same release settings to
finish packaging it without compiling or re-signing the app. Combine this
option with `--preflight` to validate the bundle before uploading it. The
release script checks the app and its helpers against the configured Developer
ID team, the version and build, and the packaged feed and update key. It works
on a copy and reuses a valid app notarization ticket when present. The DMG
still goes through notarization, and the final ZIP and feed are verified as
in a regular production run.

When hosting the stable channel on GitHub Releases, set `FEED_BASE_URL`
to the repository's `/releases/latest/download` directory and
`ARTIFACT_BASE_URL` to `/releases/download/<tag>`. Include
`stable.json` in each release that becomes Latest. See
[GitHub's release link documentation](https://docs.github.com/en/repositories/releasing-projects-on-github/linking-to-releases).

The public Filicon 0.18.0 bundle uses the old tag's `stable.json`
URL and its bundled verification key. An in-app upgrade from that version
requires a compatible manifest at that original URL and a ZIP signed by
the key it trusts. Set `PREVIOUS_RELEASE_APP` to the verified, extracted public
app when preparing that upgrade. Preflight checks the signed bundle, reads
its packaged feed, and rejects a key mismatch before creating release
artifacts. When the packaged feed URL changes, the release script prints the
previous URL as well. The same signed channel manifest can be served at both
locations because it points to the new release's immutable ZIP by absolute URL.
Verify the old URL before marking the new release as Latest.

For the transition from public build 184, use the signed DMG for the first
upgrade. In an isolated rehearsal, its shipped updater verified and staged the
new ZIP, then rolled back the in-place replacement after reading the previous
version at the install path. Keep that version's pinned manifest on 0.18.0
during the manual transition. New installations can use the stable channel URL
and the updated installer for later releases.

Quit Filicon before replacing it from the DMG. Back up the active data folder
shown in **Settings → Storage and Recovery** before opening the replacement.
The manual rehearsal from public Build 184 to notarized Build 267 migrated a
database from schema 9 to 21 and preserved conversation and message IDs,
ordering, content, and quoted replies. The upgraded app could continue the
same conversation using the built-in offline provider and send a live OpenAI
message and synthetic PDF. To return to Build 184, quit the upgraded app and
restore both the older app and its data backup.

In a separate rehearsal, Build 262's shipped updater rejected the exact Build
263 ZIP with a mismatched rehearsal key. With the matching rehearsal key and a
simulated HTTPS release, it installed the notarized ZIP and relaunched in the
same workspace. The existing conversation survived and accepted new messages.
The publication gate also requires the production manifest and its public URLs.

If the existing update signing key is missing from the release Mac, use the
recovery procedure below. A replacement key requires a new Developer ID-signed
and notarized build with the new public key
embedded in it. Distribute that build through the signed DMG and verify an
update between two builds that trust the new key before enabling the new feed.
Keep the previous build's pinned manifest available during this transition.
For Build 267, a Developer ID-signed rehearsal copy of Build 266 with the
replacement public key verified the exact production manifest and ZIP through
a local HTTPS loader fixture. Its shipped helper installed and relaunched
Build 267 in the same test workspace. The original Build 184 public key
rejected the new ZIP signature. Verify the public downloads after publication.

The signed updater verifies the extracted and installed app against the Apple
signing team of the running updater. Renew Developer ID certificates within the
same team for continued in-app updates. Treat a change of signing team as a
manual migration.

Keep the update ZIP at or below 512 MiB. The manifest tool checks this limit,
and Filicon stops a download as soon as the response exceeds the manifest's
declared size. Filicon checks the ZIP's SHA-256 and Ed25519 signature before
making it available to install. A later update check clears interrupted
downloads and complete staged archives at or below the installed version and
build, even when the feed is offline. An active download holds its directory
lock until verification and staging finish.

The release DMG includes an Applications shortcut. Open the DMG, drag
`Filicon.app` onto Applications, and launch it from `/Applications`. Use that
location when testing the bundled local-tool service so its sandbox can access
the files needed for the client signature check.

The preflight tests use disposable fixtures and test keys. The release scripts
disable shell tracing and pass the private key to the derivation and signing
programs through standard input.

```sh
python3 -B scripts/test-release-preflight.py
```

## Restore an existing update signing key

Use the verified Developer ID-signed candidate and the Base64 key backup from
release custody. Keep the backup in a protected file outside the checkout.
The script derives its public key, compares it with the candidate's public
key, and writes the matching private key to an empty Keychain entry.

```sh
candidate_app=/absolute/path/to/Filicon.app
backup=/absolute/path/to/protected/release-key-backup
codesign --verify --deep --strict "$candidate_app" &&
  expected_key=$(/usr/libexec/PlistBuddy -c 'Print :FiliconUpdatePublicKeyBase64' \
    "$candidate_app/Contents/Info.plist") &&
  ./scripts/generate-update-feed-key.swift --restore-from-stdin "$expected_key" < "$backup"
```

Set `FILICON_UPDATE_KEYCHAIN_ACCOUNT` to the candidate's signing account
before restoring a backup. After recovery, sign the manifest for the existing
candidate using the next procedure.

## Sign the update manifest for an existing candidate

Use this path when the ZIP and DMG already have Developer ID signatures,
stapled notarization tickets, and the intended production update settings.
On the release Mac, use `--sign-feed-from-keychain` with the matching key
in the signing Keychain. In CI, use `--sign-feed` with
`FILICON_UPDATE_PRIVATE_KEY_BASE64` supplied as a release secret.
The verifier compares both copies of the app, signs the exact ZIP, and
validates the manifest against the packaged URL and public key. It creates
the manifest after verification and requires an unused output path.

```sh
candidate_dir=/absolute/path/to/release-0.18.1-240
version=0.18.1
build=240
release_url=https://github.com/irons163/filicon-bot/releases

./scripts/verify-release-artifacts.sh --sign-feed-from-keychain --require-applications-link \
  --zip "$candidate_dir/Filicon-$version-$build.zip" \
  --dmg "$candidate_dir/Filicon-$version-$build.dmg" \
  --version "$version" --build "$build" \
  --feed "$candidate_dir/stable.json" \
  --feed-url "$release_url/latest/download/stable.json" \
  --artifact-base-url "$release_url/download/v$version" \
  --channel stable --minimum-system 14.0 && (
    cd "$candidate_dir" &&
    shasum -a 256 "Filicon-$version-$build.zip" "Filicon-$version-$build.dmg" stable.json > SHA256SUMS
  )
```

## Publication gate

After uploading the artifacts, repeat the `verify-release-artifacts.sh`
command above with `--verify-published` in place of
`--sign-feed-from-keychain`. It checks the signed local manifest and both
installers, then compares them with their public HTTPS downloads. It also
checks the public `SHA256SUMS` for those three files. The stable URL must
already resolve to this release. The check uses no signing key.

Record the following checks for the same release. Run checks that depend on
the public URLs as soon as those URLs serve the intended release.

- `codesign --verify --deep --strict` passes.
- Gatekeeper accepts the signed DMG, the app extracted from the ZIP, and the
  app mounted from the read-only DMG. Newly assembled DMGs must include the
  Applications shortcut pointing to `/Applications`.
- `stapler validate` passes for the app and DMG.
- The update manifest describes the exact ZIP and its Ed25519 signature
  verifies with the public key embedded in both the ZIP and DMG app copies.
- `SHA256SUMS` matches the exact immutable artifacts uploaded to the feed URLs.
- A clean Mac can install, launch, check for an update, stage it, and relaunch
  on the updated version.

Developer ID and Apple notarization are external attestations. A local or CI
run without those credentials can validate packaging mechanics, but cannot be
reported as a notarized production release.

The final verifier recorded 553 passing tests (420 Swift Testing and 133
XCTest), WAE and release-build pass, plus release `0.18.0-184` notarization,
stapling, Gatekeeper, clean-install, launch-smoke, remote-checksum, and public
feed-signature verification.

## Provider Keychain access

When upgrading from a build with a saved API key, start Filicon with a
protected test item in the macOS login keychain. The model catalog should
show the provider's built-in options and a Keychain access message. In
**Settings → AI providers**, select that provider and choose **Allow
Keychain Access**. Complete the macOS prompt, verify the catalog refreshes,
then send a chat message and a synthetic PDF. Repeat with access denied
and verify the app can still switch conversations and open Settings.

## Codex provider acceptance

The source uses structured output from `codex exec` for chat and tool proposals.
Verify it through an installed CLI with a signed-in test account, then repeat in
the signed package. Test the exact model choice, ordinary chat, denied and
approved writes, Stop while approval is pending, and workspace changes between
tool rounds. The tool result must return to Codex with the matched call identity
and authorization outcome. [Codex non-interactive mode](https://learn.chatgpt.com/docs/non-interactive-mode)

Build 269 stages the CLI inference migration. The source also has a separate
ChatGPT plan connection that lists models and streams inference through the
public Responses API using the same app-owned OAuth session. Validate the plan
and app's eligibility, a real authorization and return sign-in, account
switching, a streamed reply, an approved tool round and sign-out in the signed
app. The existing Codex CLI picker retains its experimental app-server
discovery until its compatibility path is ready.
[App-server support status](https://learn.chatgpt.com/docs/mcp-server#use-the-codex-app-server)
· [ChatGPT plan usage model discovery](https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference)

## Routine history storage

After the first new routine run, Filicon records its account, agent and
definition identity in automation store schema 9. Earlier stores remain
readable. Their active routines show the recorded status, trigger and
timestamps when the original account is unknown. New run details and
pending results are visible in the account that ran the routine, including
under **Routine run history** after deletion. Keep a pre-upgrade backup of
the application data if you need to run an older Filicon build.

## Slack routine channel lookup

In the routine editor, type a name such as `#release-testing`, select an
active Slack connection, and choose **Find Slack channel**. Filicon checks
which workspace issued the token and fills in the exact conversation ID.
The selected connection needs Slack's `channels:read` and `groups:read`
permissions for public and private channel lookup. Set up both permissions
in your Slack app and select **Allow Slack channel lookup** when connecting
with OAuth. Bot tokens also support lookup when granted both permissions.
You can enter the conversation ID directly with either authentication method.
Test with a synthetic Slack message on a configured, signed webhook route
after resolving the channel. [Slack channel listing](https://docs.slack.dev/reference/methods/conversations.list/)

### Slack Events API acceptance

In **Automations → Webhook ingress**, add a Slack route with the Slack app's
signing secret and start the listener. In the Slack app's **Event Subscriptions**,
set the Request URL to a reachable HTTPS URL for that route's `/hooks/<route-id>`
path. The HTTPS front end must preserve the original JSON body and the
`X-Slack-Signature` and `X-Slack-Request-Timestamp` headers. Slack should verify the
URL after Filicon echoes the authenticated challenge. Subscribe to the events
used by the routine, send a synthetic message or reaction from the test workspace,
and confirm one run appears in Filicon. Once a callback is retained, a retry
with a valid signature and the same signed event ID receives HTTP 200 on the
same route, including after a restart. Filicon keeps Slack acknowledgements
for at least ten minutes and checks the freshness of each request signature.
A callback still being handed off receives HTTP 503 so Slack can retry. A
rate-limit notice appears in the webhook audit. After restarting Filicon,
measure the first signed callback and confirm the HTTPS endpoint acknowledges
it within Slack's three-second window.
[Slack URL verification](https://docs.slack.dev/reference/events/url_verification/)
· [Slack Events API](https://docs.slack.dev/apis/events-api/)

## Microsoft Teams acceptance

Use a test tenant and public channel with only synthetic messages. In the
Entra app registration, grant delegated Microsoft Graph `User.Read` and
register the native redirect URI shown in Filicon under **Automations → Webhook
ingress → Microsoft Teams**. The default is
`http://127.0.0.1:39871/oauth/callback`. Entra requires the application manifest
for an HTTP redirect on the IP loopback address. The test user must be able to
read their own Graph user ID and the organization's ID under the tenant's
directory policy. [Entra redirect URI setup](https://learn.microsoft.com/en-us/entra/identity-platform/reply-url)
· [Graph organization permissions](https://learn.microsoft.com/en-us/graph/api/organization-list?view=graph-rest-1.0#permissions)

Connect the Microsoft account in Filicon. Configure a Teams outgoing webhook
to reach the route's `/hooks/<route-id>` path through HTTPS. The HTTPS front
end must preserve the original request body and `Authorization` header for
Filicon's HMAC verification. The webhook signing secret belongs in the
route's **Signing secret** field. [Teams outgoing webhook setup](https://learn.microsoft.com/en-us/microsoftteams/platform/concepts/outgoingwebhook)

Create a restricted routine with an agreed phrase and the exact tenant, team,
and channel IDs. From the linked user, mention the webhook and include the
phrase. Verify a single run in Filicon and the acknowledgement in Teams.
After restarting Filicon, measure the first signed callback through the HTTPS
endpoint against the five-second window in Microsoft's webhook setup guide.
Repeat with the mention alone and with a different user. Both should leave
the routine history unchanged. Disconnect the linked account and verify the
same phrase no longer starts that routine.
