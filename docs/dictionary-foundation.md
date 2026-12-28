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
- client: explicitly decides whether and where to display the processed text. It
  retains `raw_text` and owns microphone/system separation and meeting records.

The legacy `/v1/text/postprocess` request/response remains unchanged. Existing
SpeechCast, LokalBot and Screenpipe calls do not opt into this new API by themselves.
No transcript is silently rewritten on an ASR or streaming route.

## Dictionary window

In the live transcription window, select text and choose “Correct and add to dictionary…” from the context menu. The confirmed replacement is saved as a canonical spelling with the selection as an exact alias. The selected occurrence is updated after saving; dictionary conflicts are reported without overwriting existing rules.

In the live window, select text and request repair suggestions from the context menu. Applying a suggestion changes only the matched fragment and does not add a dictionary rule.

Live dictation reads the shared normalization setting when recording starts and normalizes each final utterance. Dictionary warnings are shown in the transcription window. The setting also applies to Finder transcription.

Open **Dictionary / Словарь** from the main panel or the status icon's context menu.
Search the global term list; edit each term's canonical spelling and recognition variants.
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

The file is bounded to 4 MiB, written atomically with owner-only permissions and
validated before use. File saving does not write recordings, models, or caches.
Deletion of the dictionary disables its rules until a file is created again.
The last-valid copy is in memory only; it is not a hidden permanent backup.

On first launch the macOS app copies `BundledDictionary.json` from the app bundle
into Application Support when `dictionary.json` is missing. Existing files are never
overwritten. The bundled list is the maintainer IT-term seed (hundreds of entries for
Russian speech with Latin product names); users can edit or replace it like any other
dictionary file.

## Offline command-line access

The `sr dictionary` commands use the same `DictionaryStore` and default JSON file
as the macOS window. They work directly with the file and do not require a running
daemon or an API token. Unlike the window, each successful add, update, alias
change or removal is saved immediately; there is no separate CLI draft.

`--file <path>` goes before the subcommand and selects an isolated dictionary file.
It does not redirect to the default file if the selected file is missing or invalid.
`--json` is available for `list` and `normalize` output. `path` prints the selected
file path (the shared default unless `--file` is given); `list` shows every entry;
`validate` checks the selected file without modifying it. There are no profile flags.
The older `--profile` option is rejected.

```text
sr dictionary [--file <path>] path
sr dictionary [--file <path>] list [--json]
sr dictionary [--file <path>] add <canonical> [--id <id>] [--alias <value>]...
sr dictionary [--file <path>] update <id> [--canonical <value>] [--enabled true|false] [--suggest-similar true|false]
sr dictionary [--file <path>] alias add <id> <value>...
sr dictionary [--file <path>] alias remove <id> <value>...
sr dictionary [--file <path>] remove <id>
sr dictionary [--file <path>] normalize --text <text> [--suggest-similar] [--suggest-repairs] [--no-cleanup] [--json]
sr dictionary [--file <path>] validate
sr dictionary [--file <path>] lint [--json]
```

```sh
# Add terms with stable IDs and recognition variants.
sr dictionary add Helm --id helm --alias хельм --alias хелм
sr dictionary add Kubernetes --id kubernetes \
  --alias губернетис --alias Gubernetis --alias кубернетис

# Inspect terms as a person or as JSON.
sr dictionary list
sr dictionary list --json

# Preview the same deterministic normalization without changing the dictionary.
sr dictionary normalize --text "Не удаляй хельм из губернетис"
sr dictionary normalize --text "Не удаляй хельм из губернетис" --json

# Perform controlled edits and validate the resulting file.
sr dictionary update kubernetes --canonical Kubernetes
sr dictionary alias add kubernetes кубернетис
sr dictionary alias remove kubernetes кубернетис
sr dictionary remove helm
sr dictionary validate
```

`normalize` always uses the global dictionary. Similar-spelling and repair suggestions
are off unless explicitly requested; `--no-cleanup` disables horizontal-whitespace
cleanup. This command only previews text and never writes dictionary aliases from
suggestions.

The first successful mutation creates a missing selected file; listing, path lookup
and validation do not create it. Mutations validate the full document and use the
store's exact-byte compare before saving. Invalid JSON and a file changed since it
was read cause an error; they are never replaced silently. Use `--file` to explore
or script changes against a throwaway path without touching the shared dictionary.

If the window has unsaved edits, a CLI mutation does not replace that draft. The
window detects the external write and keeps the draft for review. Saving that stale
draft then fails the same exact-byte comparison, so reload and reapply the intended
edits instead of overwriting the CLI result. The `sr` executable is bundled with the
macOS app, but dictionary subcommands are only in the source of PR 1 and are not in
the currently released build. CI status applies only to the SHA shown in PR 1.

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
      "enabled": true,
      "suggestSimilar": false
    },
    {
      "id": "kubernetes",
      "canonical": "Kubernetes",
      "aliases": ["кубернетис", "кубернетес", "губернетис"],
      "enabled": true,
      "suggestSimilar": true
    }
  ]
}
```

Keep IDs stable. `version` is the schema version; `revision` is advanced by the
window. Manual edits are detected by file content even if the revision is unchanged.
JSON uses Foundation's existing encoder/decoder; no YAML library or database is added.

Older dictionary files may contain an entry `profile` field. The current model ignores
that legacy field while reading and omits it on the next save. Enabled terms are checked
for conflicts across the whole dictionary. Terms that used to coexist only because they
had different profiles now conflict; validation and mutation report an explicit error
instead of choosing one silently. Resolve duplicate terms before continuing.

## Normalization API

The route uses the existing bearer authentication and accepts at most 1 MiB:

```json
{
  "text": "Не удаляй Хельм из Губернетис",
  "cleanup": true,
  "suggest_similar": false,
  "suggest_repairs": false
}
```

Only `text` is required. All enabled entries are considered globally. `cleanup`
defaults to true and only normalizes horizontal whitespace; both proposal options
default to false. Requests that still send the removed `profiles` field are rejected
with an explicit 400 error. The legacy `/v1/text/postprocess` request is unchanged.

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
Since v1.4 spaces and hyphens inside a term are interchangeable; see
[Matching tolerance](#matching-tolerance-dictionary-lint-and-dictation-window-v14).
URLs, email addresses and recognized code spans are protected. These are bounded
text heuristics, not a parser for every programming language or shell command.
Conflicting enabled rules anywhere in the global dictionary are rejected instead
of choosing one arbitrarily.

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

## Matching tolerance, dictionary lint and dictation window (v1.4)

Matching is still exact and deterministic, but a candidate phrase is looked up in
three steps (`TranscriptNormalizer.swift`): by the exact key as before; then as the
same words with different separators, so spaces and hyphens are interchangeable
(«демон-сет», «демон сет» and «демонсет» are one variant) and `ё` equals `е`; then,
for a single word that already mixes Latin and Cyrillic letters only, as the same
word with the Cyrillic letters transliterated («Aйдл» equals «Айдл»). An ordinary
Russian word next to an English one is never transliterated, and a relaxed form that
two enabled entries claim replaces nothing.

`DictionaryLint.issues(in:)` is advisory: it never changes normalization and never
blocks saving. It reports near-duplicate canonical spellings within two edits; a
canonical within two edits of a verified spelling from `KnownSpellings.swift`
(generated from the evaluation glossary and the Kubernetes API kinds, so an unknown
but correct term is not reported); a capitalization that differs from the verified
one; a term the tokenizer can never match, such as a pasted comma-separated list;
terms of two entries that coincide once separators are ignored; a phrase of one
entry that contains a variant of another entry, with the missing variant as a
suggestion; and a repeated term inside one entry. The conflict error from
`validate()` now names both terms and their entry IDs.

In the window the alias editor accepts commas and semicolons as separators,
warnings are listed above the entries, and the selected entry shows its findings
with buttons to apply a known spelling or to add the suggested variant. In the
live transcription window “Correct and add to dictionary…” joins an existing entry
when the typed replacement already is its canonical spelling or one of its
variants, and its error messages are localized.

`sr dictionary lint [--json]` prints the findings; `validate` prints them after its
verdict and still fails only on an invalid file. `alias add|remove <id> <value>...`
takes several variants at once.

The live transcription window shows whether the shared dictionary is on and how many
replacements it made in the session; the switch itself stays in the main panel
settings. Its header has a segmented control for the audio source: microphone,
microphone + system audio, or system audio. System audio is captured with
ScreenCaptureKit (macOS asks for permission on first use) and converted to the same
canonical stream. With both sources selected they are averaged per microphone
chunk, and system audio never lags behind by more than a second. Switching during a
session starts the new input before stopping the old one; if the new input cannot
start, the previous source stays and the error is shown.

Not verified in development: live system audio capture and dictation quality of the
mixed signal. Routing and mixing are covered by unit tests only.

## Stem tier for case forms and the community dictionary (v3.0)

Matching gained a fourth, last-resort step (`TranscriptNormalizer.stemKey`): the
candidate phrase with one conservative Russian case ending stripped from every
purely Cyrillic word of four letters or more, leaving at least three letters, and
a trailing soft sign dropped afterwards («хельмом» matches «хельм», «кубернетисе»
matches «кубернетис», «кубом контролем» matches «куб контрол»). Latin words are
never transliterated into this tier, so a Cyrillic inflection can never match a
Latin canonical, and a stem that two enabled entries claim still replaces
nothing. Prefixal forms («подкубернетисом») stay out on purpose; they belong in
aliases. Covered by `TranscriptStemMatchingTests`; the effect on WER of real
speech is not measured yet.

The community dictionary is a separate read-only layer on top of the personal
file. The app syncs a public snapshot hourly (and on demand) from a dedicated
repository — template in `community-dictionary-template/`, published only by its
GitHub Actions after an explicit maintainer approval comment bound to the
SHA-256 of the issue body. The client downloads `manifest.json`, then the
immutable `dictionary/<sha256>.json`, and validates size, schema, revision and
digest before activation; an older revision is refused. Sharing corrections is
opt-in per pair: the correction dialog offers publishing when a GitHub account
is connected (Device Flow, token in the Keychain, public Client ID injected by
the build — never a secret). The daemon never touches the network for this
feature: at request time it reads the same cache file the app wrote, so both
sides normalize identically, and on any cache error the personal dictionary
applies unchanged with a warning.

`CommunityDictionaryCache.merged(local:community:)` keeps the personal document
authoritative: personal rules (including disabled ones, which reserve their
terms) always win, community aliases never enable fuzzy suggestions, the
5000-term ceiling and deterministic IDs hold, and a community entry may only add
aliases to an existing personal canonical or arrive as a whole new entry. Unit
tests: `CommunityDictionaryTests`.

## Client integration boundary

Live dictation clients remain outside this repository and have not been changed.
They must opt in explicitly at the final-transcript boundary; the service and ASR
routes do not normalize text automatically. Keep each client's raw transcript,
session and source identity. Do not send partial transcripts or normalize already
normalized output. Do not chain `/v1/text/postprocess` before this route, because
proposal offsets refer to the original input.

The macOS app's Finder transcription queue is the first in-repository opt-in path.
It can send each completed per-file batch transcript to `POST /v1/text/normalize`
using the one shared dictionary. The normalization toggle is on by default for a
new installation. A previously saved user choice, including turning it off, is
preserved. When enabled, Finder uses cleanup and does not request similar-spelling
or speech-repair proposals. There is no profile selector.

When Finder normalization is enabled, it verifies that the response's `raw_text`
exactly matches the ASR result, then saves only response `text` beside the source
as `<stem> Transcribed.txt`. This is a no-overwrite output; the media source is
unchanged. If normalization fails, the output already exists, or writing fails,
the job reports failure and does not save a raw-text fallback. Non-empty API
warnings are shown with a warning completion state rather than hidden behind a
plain success label. With normalization disabled, Finder keeps its existing single
`<stem> Transcribed.txt` output containing the ASR result.

These are Finder's current implementation rules in the draft PR. They do not imply
that the PR has been merged, that the latest revision has passed CI, or that Finder's
installed-app workflow has been manually verified. The API response's `text` is the
display/output candidate; suggestion offsets remain review data and are never
applied automatically. External live-dictation clients remain unchanged and
unverified.

## Validation and continuation

`.github/workflows/text-tools.yml` runs on a GitHub-hosted macOS runner. It executes
the text-tools suite, filtered `TextNormalizationAPITests`, `FinderNormalizationTests`
and `DictionaryCLITests`, then builds the app once. It does not build Rust/FFmpeg/DMGs,
fetch model weights, sign or release an app, or run unrelated daemon/ASR suites.
Build products use `$RUNNER_TEMP` and are removed. The existing release workflow is
unchanged and will still run when its own triggers match.

The focused workflow uses `macos-26-intel` after the arm64 hosted pool failed to
acquire a runner due to capacity constraints. The seven core, two API, three Finder
and three CLI tests execute on Intel; the single application build uses `--arch
arm64`. This checks Apple Silicon compilation, not execution on Apple Silicon
hardware. It does not validate Metal, ANE or any model engine.

Local checks are limited to patch applicability, whitespace and source review;
all compilation and test execution happens in `text-tools.yml`. The draft PR
records the tested head SHA, Actions run URL and actual outcomes. The current
workflow covers seven core tests, two API tests, three Finder tests, three CLI tests
and one application build. Read the workflow for the exact commands and
temporary-directory cleanup.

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

## Confirmation and test phrases in 5.9

The optional per-entry boolean `reviewOnly` leaves matched text untouched.
The normalize endpoint returns proposals with reason `dictionary confirmation`
and original UTF-16 ranges, subject to the 64-proposal limit. Format clients
receive a warning with the number of pending replacements. New installations
enable this setting for Rust, Node.js and DAST. Existing dictionaries are
preserved. To opt in on an existing installation, open each term, enable
confirmation and save. Live dictation can apply a proposal to the selection.

In the dictionary editor, Test phrases reads an explicitly chosen UTF-8 TSV
without a header (up to 100 rows, 500 characters per field, 512 KiB). Each
line pairs input and expected output, separated by a tab. Compare the saved
personal dictionary with the current draft. A check marks a match, a warning
marks a regression, and a cross marks other mismatches. Example:

```tsv
Он даст ответ завтра.	Он даст ответ завтра.
Проверь кубернетис.	Проверь Kubernetes.
Нода кластера недоступна.	Нода кластера недоступна.
```
