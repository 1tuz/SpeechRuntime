# Shared dictionary foundation

Patch base: `222833a984c13093d73ba15186a8113e7244e379` (`main`, v0.4.14).
This is an implementation scaffold, not a measured ASR quality improvement.

## Ownership

- `runtime/text-tools`: Foundation-only Swift package `SpeechTextTools`. Owns the
  versioned document, file persistence, exact normalization and review proposals.
- macOS app: one retained native Dictionary window. Owns editing, preview and
  approval of a proposed spelling. It can edit the dictionary with the daemon off.
- daemon: explicitly requested `POST /v1/text/normalize`. Reloads bounded file
  contents at request boundaries; it does not watch files or load an extra model.
- client: selects profiles and decides where to display the processed text. It
  retains `raw_text` and owns microphone/system separation and meeting records.

The legacy `/v1/text/postprocess` request/response remains unchanged. Existing
SpeechCast, LokalBot and Screenpipe calls do not opt into this new API by themselves.
No transcript is silently rewritten on an ASR or streaming route.

## Dictionary window

Open **Dictionary / Словарь** from the main panel or the status icon's context menu.
Search the term list; edit its canonical spelling, recognition variants and profile.
The whole document is a draft until **Save**. Selection changes retain edits.
The preview uses this draft, so a rule can be checked before saving.

**Open file** opens the same UTF-8 JSON file in the user's editor:

`~/Library/Application Support/SpeechRuntime/dictionary.json`

The directory watcher runs only while the window is open. An external edit reloads
a clean draft, but never replaces unsaved changes. Malformed files keep the last
valid in-memory dictionary and show an error. A save compares the exact original
bytes, including external changes that did not bump the revision. On conflict,
reload and reapply the intended changes. Cooperating app instances use a file lock;
an unrelated editor that ignores it can still race the final filesystem rename.
Close the external editor or finish its save before saving from the window.

The file is bounded to 1 MiB, written atomically with owner-only permissions and
validated before use. File saving does not write recordings, models, or caches.
Deletion of the dictionary disables its rules until a file is created again.
The last-valid copy is in memory only; it is not a hidden permanent backup.

### File example

```json
{
  "version": 1,
  "revision": 0,
  "entries": [
    {
      "id": "helm",
      "canonical": "Helm",
      "aliases": ["хельм", "хелм"],
      "profile": "devops",
      "enabled": true,
      "suggestSimilar": false
    },
    {
      "id": "kubernetes",
      "canonical": "Kubernetes",
      "aliases": ["кубернетис", "кубернетес", "губернетис"],
      "profile": "devops",
      "enabled": true,
      "suggestSimilar": true
    }
  ]
}
```

Keep IDs stable. `version` is the schema version; `revision` is advanced by the
window. Manual edits are detected by file content even if the revision is unchanged.
JSON uses Foundation's existing encoder/decoder; no YAML library or database is added.

## Normalization API

The route uses the existing bearer authentication and accepts at most 1 MiB:

```json
{
  "text": "Не удаляй Хельм из Губернетис",
  "profiles": ["devops"],
  "cleanup": true,
  "suggest_similar": false,
  "suggest_repairs": false
}
```

`text` and `profiles` are required. An empty profile list applies no dictionary
rules. `cleanup` defaults to true and only normalizes horizontal whitespace;
both proposal options default to false. Unknown profiles produce a warning.

The response contains `raw_text`, `text`, `dictionary_revision`, `dictionary_etag`,
`edits`, `suggestions` and `warnings`. In the example, `text` becomes
`Не удаляй Helm из Kubernetes`; negation is retained. The SHA-256 etag identifies
the actual last-valid file bytes, including manually edited versions.

Edit/proposal `start` and `length` are UTF-16 offsets into **raw_text**, never
into `text`. Dictionary edits and whitespace cleanup are listed in source order.
The array describes text changes, not a word-timestamp mapping. Do not apply these offsets to
already normalized text. A client accepting proposals must start from the matching
raw text and re-normalize, or calculate a new mapping itself.

Only whole aliases/canonical spellings are replaced, without cascading. Longest
matching phrases win; punctuation and line breaks cannot join two phrase parts.
URLs, email addresses and recognized code spans are protected. These are bounded
text heuristics, not a parser for every programming language or shell command.
Conflicting active rules are rejected instead of choosing one arbitrarily.

Similarity proposals require both the entry flag and the request flag. Only long
single-word spellings with a unique target are considered; no proposal rewrites
the transcript. A user-approved spelling may be added to that entry from preview
and saved as an exact alias. The next occurrence can then be corrected normally.
Similarity analysis has stricter size limits than exact normalization and returns
a warning when skipped. No probability/confidence value is invented.

Speech-repair support is a deliberately small **proposal-only** starting point:
numeric values separated by explicit repair markers. It retains the original
transcript. `не` is never a marker. General replacements such as
`Jenkins, ой, GitLab`, acoustic pauses, cross-utterance repairs, repeated-word
removal, phonetic matching and LLM rewriting are not implemented here.
Repair proposals must never become dictionary aliases automatically.

## Client integration boundary

The dictation clients are outside this repository. The menu app controls the
service and edits the dictionary; it does not capture speech or insert dictation.
Its existing Finder queue transcribes media files in batches, independently of
live dictation, and does not opt into normalization in this change.
`RuntimeClient.normalizeText(_:profiles:cleanup:suggestSimilar:suggestRepairs:)`
is the explicit Swift call for clients adopting this endpoint.

Call it **after receiving a final ASR transcript and before inserting or storing
the display text**. For batch transcription, take the response's `text`; for
streams, take each final event's `text`, preserving its session/source identity.
First retain that original text as `raw_text`. Send it once with the user's
selected profiles; use the response's `text` as the processed display/insert value
and retain its `raw_text`, revision and etag alongside it. Do not send partials or
feed normalized output back through the endpoint. On failure, retain the original
text and expose the failure rather than losing the transcript.

If the client already uses `/v1/text/postprocess`, adopt the new route explicitly
at that final-text boundary. Do not chain the legacy rewrite onto the input whose
offsets are meant to refer to the original ASR text. Suggestions remain review
data and are never applied automatically. External clients have not been changed
or exercised by this PR.

## Validation and continuation

`.github/workflows/text-tools.yml` runs on a GitHub-hosted macOS runner. It executes
the small text-tools suite, the filtered `TextNormalizationAPITests`, and one app
build. It does not build Rust/FFmpeg/DMGs, fetch model weights, sign or release an
app, or run the unrelated daemon/ASR suites. Build products use `$RUNNER_TEMP` and
are removed. The existing release workflow is unchanged and will still run when
its own triggers match.

The focused workflow uses `macos-26-intel` after the arm64 hosted pool failed to
acquire a runner due to capacity constraints. The seven core and two API tests
execute on Intel; the single application build uses `--arch arm64`. This checks
Apple Silicon compilation, not execution on Apple Silicon hardware. It does not
validate Metal, ANE or any model engine.

Local checks are limited to patch applicability, whitespace and source review;
all compilation and test execution happens in `text-tools.yml`. The draft PR
records the tested head SHA, Actions run URL and actual outcomes. The intended
budget is seven core tests, two API tests and one application build. Read the
workflow for the exact commands and temporary-directory cleanup.

The focused checks establish deterministic text and API behavior and compiler
acceptance. They do not measure ASR accuracy or prove native UI behavior.
The window still needs visual checks on macOS in both themes: keyboard
navigation, add/edit/delete/save, close with a draft, external valid/invalid
saves and proposal approval. External dictation adoption remains separate work
at the boundary described above. Do not silently enable repair or fuzzy
replacement as part of that integration.

UI guidance used: the existing app's `PanelView.swift` / `FinderQueueWindow.swift`
and [UI UX Pro Max](https://github.com/nextlevelbuilder/ui-ux-pro-max-skill/tree/8dcc92c1970fa40d204dcdcce42bda9862371501),
including its SwiftUI and form-state rules. Native macOS controls and the existing
semantic colors take precedence over the skill's mobile/web sizing examples.
