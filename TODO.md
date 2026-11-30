# TODO

## Клиентские требования (от Speech Assistant)

Требования от клиентского приложения Speech Assistant (локальный-first Tauri-клиент).
Каждый пункт: зачем, минимальный контракт, критерий готовности.

### 1. Тег источника канала (`source`) в событиях сессии

**Зачем.** Клиент пишет в одну сессию аудио из двух каналов — микрофона и системного
звука (петля экрана/встречи). В UI и журнале реплики нужно различать: «сказал я» или
«сказал собеседник». Без тега в событии клиент вынужден угадывать по потоку, из
которого пришёл финал, а при чередовании каналов в одной сессии это ненадёжно.

**Минимальный контракт.**
- `POST /v1/streams` принимает необязательное поле `source: "system" | "mic"`
  (также принимается внутри `config.source`).
- Значение сохраняется на сессию и возвращается демоном/воркером в событиях
  `final`, `cancelled`, `error` как поле `source`.
- Клиент без поля `source` работает как раньше; в событиях приходит `"source": null`.
- Изменение тега на живой сессии не входит в минимальный контракт (новая сессия —
  новый тег).

**Готовность.** Реализовано (2026-11-07): `SessionConfig.source` в воркере,
проброс в `final`/`cancelled`/`error`, чтение в `Router.openStream`.
Тесты: `session_config_deserializes_source`, `final_carries_source_and_null_confidence_fields`,
`cancelled_and_error_carry_source`, `final_without_source_serializes_null_source`.

### 2. `confidence` и `no_speech_prob` в финальных событиях

**Зачем.** Клиент показывает ненадёжные распознавания иначе (пометка «проверить»,
не отправлять в LLM-обработку автоматически) и фильтрует ложные срабатывания
эндпоинтера на шум, когда реальной речи не было.

**Минимальный контракт.**
- Событие `final` содержит `confidence: number | null` и `no_speech_prob: number | null`.
- `null` — честный ответ «движок не отдаёт», а не 0.0: 0.0 означал бы «точно речь /
  точно нет речи» и ломал бы пороги клиента.
- Если движок начнёт отдавать вероятности — поля заполняются без изменения протокола.

**Готовность.** Частично. Поля присутствуют в событии `final`, но всегда `null`:
**НЕЗАКРЫТО** — `wavo 0.4` не экспортирует ни среднюю вероятность токенов
(`Transcript`/`Token` не содержат logprob), ни no_speech probability (в whisper-беке
вероятность вычисляется внутренне, но наружу не отдаётся). Нужно либо расширение
`wavo` (fork/PR вверх), либо замена движка. Поле уже в протоколе, клиенты могут
писать пороги с расчётом на будущие значения.

### 3. Горячая смена модели в активной сессии

**Зачем.** Пользователь переключает модель (например, с быстрой на точную или между
языками), не разрывая запись встречи: потеря аудио в паузе между `streams/end` и
новым `streams` недопустима — реплика, сказанная в момент переключения, пропадёт.

**Минимальный контракт.**
- Операция вида `POST /v1/streams/model` (или поле в `session_audio`), атомарно
  меняющая модель сессии: аудио, поданное после смены, идёт в новую модель,
  незавершённая реплика дорабатывается старой, финалы продолжают приходить в тот же
  поток событий с тем же `session`.
- Событие `model_changed { model }` в потоке событий сессии.
- Отказ — явный (`unknown model`, `model not loaded`), сессия при отказе жива и
  продолжает работать со старой моделью.

**Готовность.** Не реализовано. Сегодня смена модели = `DELETE /v1/streams` + новый
`POST /v1/streams` (аудио в паузе теряется). В воркере `Session.model` фиксирован
при `session_open`; смена требует: валидации загрузки новой модели, буферизации
аудио на время догрузки (первая загрузка ANE 10–30 с), переключения модели
сессии под замком. Критерий: soak-тест, где смена модели происходит посреди
непрерывной подачи 1× и ни один финал/сэмпл не теряется.

### 4. SSE-канал событий как альтернатива лонг-поллу

**Зачем.** Сейчас клиент получает события `GET /v1/streams/events?stream=&since=&wait=`
лонг-поллом. Для живого UI это лишний рейс-на-событие и джиттер; SSE даёт
серверный push по одному соединению и стандартные `Last-Event-ID`/reconnect,
клиент (EventSource в Tauri webview) получает реплики без поллинга.

**Минимальный контракт.**
- `GET /v1/streams/events/stream?stream=` (SSE): `Content-Type: text/event-stream`,
  события `data: {...}` с `id:` = монотонный номер события сессии.
- Формат `data` байт-в-байт равен текущим объектам событий лонг-полла (`final`,
  `cancelled`, `error`, `ended`, `speech_start`, `utterance`).
- `Last-Event-ID` на переподключении эквивалентен `since` лонг-полла: события не
  теряются и не дублируются.
- Лонг-полл остаётся рабочим; SSE — альтернатива, не замена.

**Готовность.** Не реализовано. В демоне есть HTTP/1.1-парсер без chunked/streaming
ответов и очередь событий per-session (`WorkerClient.pollEvents`); для SSE нужно:
потоковая запись ответа в `HTTPResponse`, keep-alive соединение через текущий
цикл `serve`, переиспользование нумерации `since`. Критерий: клиент на EventSource
получает все события непрерывной 60-минутной сессии без потерь при переподключении
с `Last-Event-ID`.

## Speech Runtime consolidation and resource work

This checklist tracks the remaining scope from the cross-repository Speech Runtime task. The current implementation checkpoint adds shared audio normalization, explicit request admission bounds, pending-request caps, and partial session-lifecycle handling. Those changes do not establish full feature parity, Finder support, or long-run stability.

### Finder media transcription

- [ ] Finish the native macOS Finder Services action in `runtime/macos-app`; register it in the shipped app and verify it works without Automator, a separately installed script, paid signing, or another application.
- [ ] Add a content-based fixture matrix for WAV, MP3, M4A, AAC, FLAC, OGG, OPUS, CAF, MP4, MOV, MKV, AVI, WebM, and other common formats. Record the AVFoundation/AVAssetReader support gaps on the minimum supported macOS version.
- [ ] Evaluate the minimal LGPL FFmpeg 8.1.3 fallback for codecs AVFoundation cannot decode. Verify upstream and binary licenses, distribution/configuration, architecture slices, and the smallest required decoder set before adopting it; do not add an unverified binary dependency.
- [ ] Decode long files in bounded AVAssetReader chunks into the shared AudioNormalizer; retain converter state for each asset track and keep separate sources separate. Use batch priority so Finder does not block interactive sessions.
- [ ] Implement queued jobs with observable progress and cancellation; save UTF-8 text as “<original name> Transcribed.txt” beside the input using atomic no-overwrite behavior. Never modify the source media.
- [ ] Verify file-read/write consent, App Sandbox/TCC behavior, security-scoped URL start/stop, denied access recovery, and files in Downloads, Desktop, Documents, and external volumes without requesting Full Disk Access.

### Sessions, queue bounds, and model ownership

- [ ] Bound every daemon and worker `AsyncStream`, stdout line/queue bytes, Rust inference queue, session/job/group table, and retained event buffer by both count and bytes where payload sizes vary; expose useful current counts in `/health`. Current WorkerClient stdout handoff is unbounded and worker job/session/group/event tables still need reviewed limits; per-request HTTP/audio caps are not a total RSS bound.
- [ ] Separate connection-level admission from slow header/body uploads so stalled clients cannot occupy all 20 connections and temporarily starve health, catalog, and event requests; route-specific reserved slots currently apply only after a complete request is parsed.
- [ ] Complete active-session TTL and cleanup for abandoned sessions; verify cleanup releases converter state, waiters, event buffers, and worker resources without dropping unprocessed recorded audio.
- [ ] Test cancellation and disconnect races before and after admission, body reservation, queue acquisition, conversion, worker submission, and response completion. A rejected/retried stream chunk must not reuse shifted converter state.
- [ ] Keep child-work admission pins until the child reply or process exit, even after the request waiter times out or is cancelled. Verify TTS explicit unload, enhancement unload, and model replacement cannot unload a model still used by another client.
- [ ] Give TTS and other long routes response budgets consistent with their sidecar/worker budgets. Verify a disconnected client does not leave unbounded work or hold general request capacity indefinitely.
- [ ] Add independent concurrent microphone and system-track streams, end/cancel races, worker restart, and model-use/unload tests.
- [x] Add a stateful enhancement normalizer per stream for both microphone and reference tracks before accepting non-16-kHz enhancement streaming. Do not reset resampler phase on each push.

### Validation and publication gates

- [ ] Run the complete daemon unit suite and macOS app/package build for the exact checkpoint; record the toolchain, command, revision, failures, and logs.
- [ ] Exercise repeated meeting processing, long media batches, cancellation, runtime/client restart, and simultaneous SpeechCast + LokalBot. Verify Screenpipe compatibility and existing API defaults.
- [ ] Run 1–8-hour soak and multi-client tests. Measure CPU/GPU, physical footprint, RSS, swap, memory pressure, request latency, and queue wait on available 8/16/48-GB systems; report unavailable hardware runs without extrapolating.
- [ ] Compare ASR WER/CER, Russian-English IT term precision/recall, timestamps, VAD, enhancement/echo, diarization, and alignment on the same labeled fixtures before retiring any LokalBot engine, model, dependency, or Pyannote feature.
- [ ] Keep recordings and resumable jobs through runtime downtime; verify there is no hidden local or cloud fallback. Run regression checks for cancellation, TTS, source diarization, Finder permission denial, and atomic output collision.
- [ ] Update `runtime/README.md` and `runtime/macos-app/README.md` with the final API/codec limits, client retry contract, and measured results. Do not describe the checkpoint as complete until the remaining gates have evidence.
