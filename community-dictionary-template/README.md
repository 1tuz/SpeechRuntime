# Community dictionary repository template

Copy **the contents of this directory** to a new public repository
`1tuz/speech-runtime-dictionary` (default branch `main`, Issues enabled).
Do not put the workflow in the main SpeechRuntime repository.

1. Create a GitHub App restricted to the dictionary repository. Enable Device
   Flow, request Issues read/write (metadata read is mandatory), no Contents
   write, no private key or client secret in the client. Install it on this repo.
   Set the public Client ID in `COMMUNITY_GITHUB_CLIENT_ID` in the app build.
   Keep expiring user tokens enabled. The native Device Flow refresh endpoint
   does not need a client secret. Test POST /issues with a separate non-member
   account; if the app token cannot create a public issue, don't broaden scopes
   or add contributors as collaborators. Keep pull working and implement an
   explicit browser-mediated issue submission as a fallback.
2. Enable Actions, allow the workflow token to write contents, and ensure the
   branch rules permit only the maintainer/publisher to publish. Create label
   `dictionary-review`. Set repository variable `DICTIONARY_APPROVER_LOGINS` to a
   comma-separated list of trusted maintainers (owner by default). For review,
   inspect the issue body for sensitive content, semantic errors and conflicts;
   apply the label and post the exact digest approval comment produced by:

   ```sh
   gh api repos/1tuz/speech-runtime-dictionary/issues/123 | python3 scripts/publish.py digest
   ```

   Any subsequent edit to an issue invalidates that approval. A reviewed issue
   is closed only after the resulting commit is pushed. Conflicting batches
   stay open, with no automatic selection or voting. Repeat submissions by the
   same GitHub account and batch UUID are idempotent. A duplicate issue may
   exist if the HTTP response was lost; duplicate pairs never duplicate rules.
3. Run the workflow manually to publish the first (empty) snapshot. The client
   pulls `manifest.json` via raw.githubusercontent.com and downloads the
   immutable `dictionary/<sha256>.json` file. Validate the size, schema, revision
   and digest before activation. Old snapshots remain in Git history. Do not
   roll back by decrementing the revision; add a source/target pair to
   `revoked.json`, then publish a new revision. For privacy removal, GitHub
   history and any public Issues also require separate handling.
4. Scheduled publication is best-effort; GitHub can delay schedule jobs and
   disable them after inactivity. Manual runs remain available. No Python runs
   inside the macOS app; the stdlib publisher lives in CI only.

This first implementation keeps the existing SpeechTextTools 1000-term limit.
No automatic publication or fuzzy community matching. Before deployment verify
Swift/Python normalization parity, repository permissions and branch protection.

## Verification before the GitHub App exists

Structural verification only. Without a registered App and repository:

- Publisher logic, digest binding and the snapshot JSON schema:
  `python3 -m unittest discover -s scripts -p 'test_*.py'` (stdlib only, no
  GitHub access). The published `{"version", "revision", "entries"}` shape with
  `id/canonical/aliases/enabled/suggestSimilar` entries must stay byte-for-byte
  compatible with `DictionaryDocument` in SpeechTextTools.
- The client's offline path: cache read/write, local-priority merge, the
  1000-term ceiling, and validation of a hand-placed `manifest.json` plus
  `dictionary/<sha256>.json` pair from a manual workflow-style run.
- Workflow wiring (`APPROVER_LOGINS`, `READY_FILE`, `GITHUB_REPOSITORY`,
  issue-close after push) is reviewable as code, but only executes for real on
  GitHub infrastructure.

Not verifiable until the App is registered and installed on this repository:
device flow authorization and token refresh, `POST /issues` authorization, and
live submission-by-non-member verification (a separate non-member account must
be able to create an issue through the App's restricted token). Rate-limit and
raw-serving behavior also require the live repository. A personal access token
can smoke-test issue creation, but it is not equivalent: the App's restricted
permission set is exactly what is being verified.
