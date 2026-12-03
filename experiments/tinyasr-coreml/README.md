# tinyASR: эксперимент Core ML для одного блока encoder

Это исследовательский прототип **одного feed-forward блока**, а не всей модели и не интеграция в Speech Runtime. Он извлекает веса первого feed-forward блока первого слоя encoder из установленного `model.tzf`, расквантует их и строит Core ML NeuralNetwork с двумя проекциями, Swoosh-L и residual. Формат и формулы взяты из [model.rs tinyASR закреплённой ревизии](https://github.com/dkaraush/tinyasr/blob/bcf0eb100590d737f07952736d9391fa18d88c49/src/model.rs). Производный эксперимент и веса tinyASR распространяются на условиях GPL-3.0-or-later; исходный checkpoint обучения не найден в проверенных публичных источниках.

## Воспроизведение

Требуется установленная модель Speech Runtime `~/Library/Application Support/SpeechRuntime/Models/tinyasr-en-ru-uk/model.tzf`, Python 3.12 и macOS с Core ML. Эксперимент не скачивает веса и создаёт временные файлы в `/tmp/sr-tiny-coreml`. Пути заданы в скриптах; не запускать одновременно несколько копий.

```sh
mkdir -p /tmp/sr-tiny-coreml
uv venv --python 3.12 /tmp/sr-tiny-coreml/venv
uv pip install --python /tmp/sr-tiny-coreml/venv/bin/python 'coremltools==9.0' 'numpy==2.5.5'
/tmp/sr-tiny-coreml/venv/bin/python experiments/tinyasr-coreml/extract.py
OPENBLAS_NUM_THREADS=1 /tmp/sr-tiny-coreml/venv/bin/python experiments/tinyasr-coreml/block.py
/tmp/sr-tiny-coreml/venv/bin/python experiments/tinyasr-coreml/plan.py
```

Скрипт использует один синтетический вектор; NumPy-проверка сравнивает уравнение блока с Core ML, а не с исходным Rust-инференсом. Данные весов и сгенерированный `.mlmodel` в репозиторий не добавляются.

## Результат 2026-12-03

Apple M5 Pro, macOS 27.0, Core ML Tools 9.0, Python 3.12.13. Локальный `model.tzf` SHA-256 `78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69`. Веса in/out: 384×192 и 192×384. На одном фиксированном векторе максимальная абсолютная разница с NumPy: `9.54e-7`. После 10 прогревов, 100 вызовов из Python: медиана CPU_ONLY 0.0200 мс, CPU_AND_GPU 0.0468 мс, CPU_AND_NE 0.0185 мс, ALL 0.0208 мс. Это время одного небольшого блока, включая вызов Python, при не контролируемой фоновой нагрузке; числа не являются скоростью encoder или ASR.

`MLComputePlan` указал CPU как предпочитаемое устройство всех семи операций во всех четырёх конфигурациях; для `softplus` указаны CPU и GPU, но не ANE. Это оценочный план, а не запись фактического аппаратного исполнения. Ни GPU, ни ANE в этом опыте не подтверждены как исполняющие блок. Доступность устройств на Mac не означает их использование моделью.

Следующий этап: получить у автора checkpoint и обучающий код либо воспроизвести остальные операции encoder по Rust и весам TZF; проверить parity полных выходов на нескольких настоящих fbank, затем проверить ML Program, формы для пакета кадров и варианты Swoosh, план размещения и профилирование устройств. Сравнить производительность полного encoder и ASR на одинаковом аудио, в том числе холодный запуск и качество. Одного блока недостаточно, чтобы оценить ускорение полной модели.

## Продолжение: реальное аудио и три последовательных модуля

На 2-секундном фрагменте аудиозаписи Kubernetes (20–22 с, 16 kHz, mono) инструментированный закреплённый Rust tinyASR сохранил настоящий вход первого слоя `(96, 192)`, уже вычисленные веса attention `(4, 96, 96)` и выход после последовательности **FF1 → nonlin attention → self attention 1**. Вычисление самих весов attention в эту последовательность не входит. ML Program воспроизводит эти три модуля, использует весовые матрицы из TZF в FP32, выполняет граф в FP16 и получает те же вход и attention; модель, данные и промежуточные значения остаются локально. Это не полный слой, encoder или транскрипция.

На M5 Pro, macOS 27.0, Core ML Tools 9.0, по одному прогону из 100 вызовов после 10 прогревов, медиана/p95 (мс):

| Конфигурация | Предпочтительное устройство в плане | Медиана | p95 |
|---|---|---:|---:|
| CPU_ONLY | CPU, 37 операций | 0,107 | 0,123 |
| CPU_AND_GPU | CPU, 37 операций | 0,110 | 0,120 |
| CPU_AND_NE | CPU, 37 операций | 0,109 | 0,116 |
| ALL | CPU, 37 операций | 0,110 | 0,118 |

Максимальное отклонение от выхода Rust составило 0,00649, RMSE 0,00114. Один поток исходного Rust измерил тот же участок за 0,337 мс медиана / 0,374 мс p95 (50 повторов после 5 прогревов). Это ориентир, а не строгий итоговый бенчмарк: Core ML и Rust используют разные представления весов, численную точность и механизмы выполнения; нагрузка системы не изолирована. В обеих сериях расчёт attention и подготовка входных буферов исключены, но Core ML включает вызов Python. Качество ASR и полный encoder не измерены.

Отдельно первый FF1 блок с реальными 96 кадрами дополнен нулями до 256, преобразован в 1×1 convolution с разложением Swoosh-L на элементарные операции и пересобран как ML Program в FP16. План CPU_ONLY: все 16 операций на CPU; план CPU_AND_NE: все 16 на ANE. Медиана/p95 из 100 вызовов: CPU 0,157/0,180 мс, CPU_AND_NE 0,156/0,197 мс. Max/RMSE отклонение от Rust: CPU 0,00476/0,000836, CPU_AND_NE 0,00436/0,000804. Это практически одинаковые времена в данном коротком опыте, включая вызов Python и без стоимости дополнения входа нулями; доказанного выигрыша нет. При исходных 96 кадрах план выбирает CPU даже с CPU_AND_NE. FP32 выбрал CPU во всех режимах. Для GPU план тоже выбрал CPU. План является оценкой Core ML, а не аппаратным трассированием: фактическое исполнение на ANE/GPU отдельно не подтверждено.

### Воспроизведение продолжения

Нужны зависимости предыдущего раздела, Rust и `ffmpeg`. Сборка исходников обязательна только для снятия эталона; модель повторно не скачивается. Пример использует указанную локальную запись; при другой записи значения и форма могут измениться. Патч модифицирует только временный checkout и создаёт файлы `/tmp/tiny-ref-*.f32` с чувствительными промежуточными данными речи — не добавлять их в репозиторий. В этой версии скрипты рассчитаны на 96 кадров и нельзя запускать две копии одновременно.

```sh
# Выполнить из корня Speech Runtime; TINY_AUDIO указывает на локальный WAV.
TINY_AUDIO="$HOME/Downloads/SpeechRuntime-Kubernetes-benchmark-2026-12-03/kubernetes-16k-mono.wav"
TINY_MODEL="$HOME/Library/Application Support/SpeechRuntime/Models/tinyasr-en-ru-uk/model.tzf"
TINY_EXPERIMENT="$PWD/experiments/tinyasr-coreml"
git clone --filter=blob:none --no-checkout https://github.com/dkaraush/tinyasr.git /tmp/tiny-ref-upstream
git -C /tmp/tiny-ref-upstream sparse-checkout init --no-cone
printf '/Cargo.toml\n/src/\n' > /tmp/tiny-ref-upstream/.git/info/sparse-checkout
git -C /tmp/tiny-ref-upstream checkout bcf0eb100590d737f07952736d9391fa18d88c49
git -C /tmp/tiny-ref-upstream apply --unidiff-zero "$TINY_EXPERIMENT/capture-upstream.patch"
mkdir -p /tmp/tiny-ref-upstream/src/bin
cp "$TINY_EXPERIMENT/capture.rs" /tmp/tiny-ref-upstream/src/bin/capture.rs
cargo build --release --manifest-path /tmp/tiny-ref-upstream/Cargo.toml --bin capture
ffmpeg -v error -ss 20 -t 2 -i "$TINY_AUDIO" -f f32le -acodec pcm_f32le -ac 1 -ar 16000 - | TINY_CAPTURE=1 /tmp/tiny-ref-upstream/target/release/capture "$TINY_MODEL"
/tmp/sr-tiny-coreml/venv/bin/python "$TINY_EXPERIMENT/extract.py"
/tmp/sr-tiny-coreml/venv/bin/python "$TINY_EXPERIMENT/extract-layer.py"
OPENBLAS_NUM_THREADS=1 /tmp/sr-tiny-coreml/venv/bin/python "$TINY_EXPERIMENT/layer-real.py" 96
OPENBLAS_NUM_THREADS=1 /tmp/sr-tiny-coreml/venv/bin/python "$TINY_EXPERIMENT/ff-ane-real.py"
```

Следующий полезный шаг — проверить аппаратное размещение трассировкой, разобрать, какие операции расширенного графа мешают планированию ANE, и сравнить целый encoder на нескольких длительностях. До проверки точности и скорости всей ASR включать новый backend в продукт преждевременно.
