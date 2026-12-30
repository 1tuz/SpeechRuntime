# Экспериментальные раннеры

Скрипты, которыми получены числа в [`experiments/pilot/`](../pilot). Это
испытательный стенд, а не основа будущего runtime: ничего не импортируется
основной реализацией и не обещает стабильного API.

Скорер один — [`experiments/asr_eval/cli.py`](../asr_eval/cli.py). Раннеры только
производят гипотезы и метрики, которых у скорера нет (задержки, DER, обучение).

## ASR

| Файл | Что делает |
|---|---|
| `fluid-asr/` | Swift-пакет поверх FluidAudio v0.18.8: `asr` (Parakeet v3/ultra), `nemotron` (батч + hotwords), `stream-nemotron` (подача 20-мс порциями по часам), `diarize` (offline VBx + RTTM) |
| `gigaam_batch.py` | GigaAM v3 / Multilingual через пакет `gigaam` 0.2.0, torch CPU |
| `qwen3_asr_batch.py` | Qwen3-ASR-0.6B через `mlx-qwen3-asr`, с `--context` |

Сборка Swift-раннера:

```bash
mkdir -p experiments/corpus/local/tools
cd experiments/corpus/local/tools
git clone --depth 1 --branch v0.18.8 https://github.com/FluidInference/FluidAudio.git
cd "../../../runners/fluid-asr" && swift build -c release
```

FluidAudio подключается как локальная зависимость по пути
`../../corpus/local/tools/FluidAudio`; в Git попадает только обёртка. Для существующей копии проверьте
`git -C experiments/corpus/local/tools/FluidAudio rev-parse HEAD` из корня проекта.
Тег v0.18.8 соответствует `7e73ea3099706a21cf06e478c4440d1e9cdd0830`.

## Метрики

| Файл | Что считает |
|---|---|
| `analyze_streaming.py` | первый partial, задержка слова, `finish()`, p50/p95 из JSON потокового прогона |
| `der.py` | DER по RTTM с collar и учётом перекрытий |
| `make_error_pairs.py` | пары «наблюдавшаяся ошибка → термин» из dev-гипотез |
| `embedding_eval.py` | Recall@k/MRR для точного, символьного и семантического поиска |
| `embedding_lora.py` | LoRA Qwen3-Embedding на dev-парах, проверка до/после и после перезагрузки |
| `correction_eval.py` | правила замены по символьному расстоянию: исправления и ложные замены |
| `correction_eval_embed.py` | то же, но кандидат выбирается эмбеддингом, а токен — строковым сходством |
| `score_all.py` | приводит JSONL Whisper и TSV остальных к одному виду и зовёт скорер |
| `asr_lora_smoke.py` | LoRA Qwen3-ASR на dev-парах; сейчас падает в `mlx-audio`, см. [ASR_LORA_BLOCKED](../pilot/ASR_LORA_BLOCKED.md) |

## Сводка нескольких систем

`python3 experiments/runners/score_all.py --dataset DATASET --run-dir DIR --split test`
печатает JSON в stdout при успешной оценке всех систем. По умолчанию при ошибке
хотя бы одной системы сводка не печатается, код возврата равен 1. С флагом
`--allow-partial` в сводку попадут успешные системы, а сведения о сбоях попадут
в stderr. Пустая выборка систем и отсутствие успешных результатов всегда дают
ошибку. Индивидуальные отчёты успешных систем сохраняются в `DIR/scores`.

## Данные

`experiments/corpus/prepare_veche.py` и `prepare_fleurs.py` готовят манифест,
метаданные и RTTM. Референсы — сценарный текст Veche и официальные транскрипты
FLEURS; ни один набор не получает `transcript_status=verified`, поэтому
`preflight --benchmark` на них сознательно не проходит.

## Патч библиотеки

`patches/last_token_pool.py.txt` — изменённая функция из `mlx_embeddings`, без
которой `mlx-tune` не обучает Qwen3-Embedding (ветвление по `mx.array` внутри
grad запрещено). Патч меняет форму вычисления, не результат инференса; он
применяется к установленной библиотеке вручную, а не через fork.

## Проверка диаризации

Из корня репозитория запустите `python3 -B -m unittest discover -s experiments/tests`.
С версии 5.9 `der.py` считает время всех активных говорящих по центрам кадров,
исключает границы и пропускаемые перекрытия до сопоставления и оптимизирует
соответствие говорящих отдельно для DER и JER. При отсутствии эталонной речи
после фильтрации обе метрики равны `null`. Исторические результаты получены
прежним алгоритмом. Для сопоставления нужны исходные RTTM и повторный расчёт
обоих вариантов с одинаковыми параметрами. Шаг дискретизации остаётся источником
погрешности.
