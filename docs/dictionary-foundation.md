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

Speech-repair support is deliberately limited to **review-only proposals**. It
recognizes certain numeric corrections, matching-unit phrases and a small list of
environment names. For example:

| Raw transcript | Proposed `observed` → `replacement` |
|---|---|
| `в staging, хотя нет, в production` | `в staging, хотя нет, в production` → `в production` |
| `пять секунд, точнее, десять секунд` | `пять секунд, точнее, десять секунд` → `десять секунд` |
| `порт8080, хотя нет, 9090` | `порт8080, хотя нет, 9090` → `порт9090` |

The numbers are limited to zero through twenty when spoken as words, or digit
sequences; supported units are seconds, minutes, hours and utterances, with the
same unit family on both sides; ports must be in the range 1–65,535; and
environment terms come from an allow-list. A short set of explicit markers is
recognized (including `ой`, `точнее`, `вернее`, `хотя нет`, and `нет, лучше`).
`не` is not a marker, and a separate `не` immediately before a candidate suppresses
that proposal. The proposal keeps the full original fragment in `observed` and
provides a replacement; the normalizer leaves `text` unchanged and adds no edit.
UTF-16 offsets still refer to the raw transcript. Similar-spelling and repair
analysis is skipped with a warning above 20,000 characters or 1,000 tokens.

This does not infer general phrase replacement: `Jenkins, ой, GitLab`, acoustic
pauses, cross-utterance repairs, repeated-word removal, phonetic matching, general
punctuation correction and LLM rewriting remain unsupported. These boundaries
avoid making an uncertain guess. A repair proposal must never become a dictionary
alias automatically. The Finder integration does not request repair proposals.

## Client integration boundary

Live dictation clients remain outside this repository and have not been changed.
They must opt in explicitly at the final-transcript boundary; the service and ASR
routes do not normalize text automatically. Keep each client's raw transcript,
session and source identity. Do not send partial transcripts or normalize already
normalized output. Do not chain `/v1/text/postprocess` before this route, because
proposal offsets refer to the original input.

The macOS app's Finder transcription queue is the first in-repository opt-in path.
It can send each completed per-file batch transcript to `POST /v1/text/normalize`
with profile names entered by the user. Names are trimmed, de-duplicated and
validated (1–32 names, 1–64 characters each) before being sent as a profile array.
The route's cleanup default is enabled; Finder does not request similar-spelling
or speech-repair proposals.

When Finder normalization is enabled, it first atomically saves the unmodified ASR
result beside the source as `<stem> Raw.txt`. It then verifies that the response's
`raw_text` exactly matches that result and saves response `text` as
`<stem> Transcribed.txt`. Both files are no-overwrite outputs; the media source is
unchanged. If normalization fails or the normalized output already exists, the raw
file remains and the job reports failure with its filename and reason. Non-empty
API warnings are shown with a warning completion state rather than hidden behind a
plain success label. With normalization disabled, Finder keeps its existing single
`<stem> Transcribed.txt` output and does not create a duplicate raw file.

These are Finder's current implementation rules in the draft PR. They do not imply
that the PR has been merged, that the latest revision has passed CI, or that Finder's
installed-app workflow has been manually verified. The API response's `text` is the
display/output candidate; suggestion offsets remain review data and are never
applied automatically. External live-dictation clients remain unchanged and
unverified.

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
