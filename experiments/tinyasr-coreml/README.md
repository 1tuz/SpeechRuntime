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
