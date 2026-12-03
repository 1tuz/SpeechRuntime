# Эксперимент tinyASR: FF1 первого слоя на Metal

Частичный исследовательский прототип: только feed-forward 1 первого слоя encoder выполняется двумя Metal compute kernels; всё остальное, включая attention, другие слои, VAD и декодирование, остаётся в штатном CPU-движке tinyASR. Веса этого блока извлекаются из установленной модели и расквантуются в FP32. Это **не GPU-бэкенд для полной модели** и не интеграция в приложение. Прототип годится только для одного загруженного экземпляра модели и не поддерживает безопасную многосессионность; он фиксирует первый слой по адресу, содержит жёсткие пути `/tmp` и не предназначен для выпуска. При ошибке GPU хелпер переходит на CPU с исходными данными; диагностика счётчиков позволяет обнаружить такой переход.

Код и патчи производны от tinyASR bcf0eb100590d737f07952736d9391fa18d88c49 и распространяются на условиях GPL-3.0-or-later. Файлы весов и запись не включены.

## Результаты 2026-12-03

Apple M5 Pro, macOS 27.0; локальный `model.tzf` SHA-256 `78ab8bfdf294829dcc804ec9403283bb9ce4e69483ea59812c49ea5934b7ee69`. На промежуточных входных данных encoder из реального аудио Metal исполнил работу на устройстве `Apple M5 Pro` и вернул `MTLCommandBuffer.status == completed`; `gpuStartTime/gpuEndTime` подтвердили ненулевой интервал. Для 96 кадров максимальное абсолютное отклонение от оригинального CPU блока 0,004351, RMSE 0,000785. Сравнение не доказывает одинаковую итоговую транскрипцию.

A/B полного штатного хелпера: один и тот же бинарник, `TINY_GPU` выключен/включён, до четырёх CPU-потоков, одинаковый модельный файл, `ru+en` или явно `ru`; WAV локальной записи Kubernetes, 16 kHz mono. Каждый процесс: один прогрев и три измерения после загрузки модели; wall time запроса включает пересылку PCM и получение результата. Работа фоновых приложений не контролировалась, порядок CPU затем GPU. GPU имеет дополнительную начальную компиляцию шейдеров, исключённую из тёплых замеров. Все GPU вызовы завершились успешно.

| Фрагмент | Язык | CPU медиана | Частичный GPU медиана | Отличия текста относительно CPU |
|---|---|---:|---:|---|
| 20–50 с | ru+en | 0,562 с | 0,584 с | 5 словных правок / 25 слов CPU |
| 600–720 с | ru+en | 2,258 с | 2,235 с | 15 / 221 |
| 600–720 с | ru | 1,252 с | 1,292 с | 4 / 242 |

На длинном фрагменте ru+en за три измеряемых запроса сделано по 37 успешных вызовов GPU (всего 148 включая прогрев); для ru — по 19 (всего 76). Для дополнительного контроля 30-секундного фрагмента экспериментальный бинарник в режиме CPU выдал точно такой же текст, как установленный хелпер. Изменения текста в GPU-ветке не являются оценкой WER: человеческого эталона нет и неизвестно, какая ветка точнее. Замеры слишком короткие для надёжной оценки ускорения; для одного фрагмента наблюдаем около −1%, для других замедление около 3–4%. Вывода о полезном ускорении всей модели нет. Следующий шаг при продолжении — портировать и проверять более крупный граф, сравнить на нескольких фрагментах с вручную выверенным референсом и провести парные повторения CPU/GPU в чередующемся порядке.

## Воспроизведение

Нужны macOS с Metal, Swift, Rust, Python 3 и локально установленная модель Speech Runtime. Не запускать одновременно несколько копий: эксперимент использует фиксированные каталоги `/tmp/tiny-gpu*` и пишет в них чувствительные транскрипты (без публикации). Созданный ниже временный каталог исходников должен отсутствовать. Переменную `TINY_EXPERIMENT` задавать из корня Speech Runtime.

```sh
TINY_EXPERIMENT="$PWD/experiments/tinyasr-metal"
TINY_PROJECT="$PWD"
mkdir -p /tmp/tiny-gpu
# Требуется виртуальное окружение и предыдущий extractor из эксперимента Core ML.
/tmp/sr-tiny-coreml/venv/bin/python "$TINY_PROJECT/experiments/tinyasr-coreml/extract.py"
/tmp/sr-tiny-coreml/venv/bin/python - <<'PY'
import numpy as np
w = np.load('/tmp/sr-tiny-coreml/weights.npz')
prefix = 'encoder.encoders.0.layers.0.feed_forward1.'
for src, name in [('in_proj.weight', 'w1'), ('in_proj.bias', 'b1'), ('out_proj.weight', 'w2'), ('out_proj.bias', 'b2')]:
    w[prefix + src].astype('<f4').tofile('/tmp/tiny-gpu/' + name + '.f32')
PY
swiftc -O -emit-library -framework Metal "$TINY_EXPERIMENT/metal.swift" -o /tmp/tiny-gpu/libtinygpu.dylib
git clone --filter=blob:none --no-checkout https://github.com/dkaraush/tinyasr.git /tmp/tiny-gpu-agent
git -C /tmp/tiny-gpu-agent sparse-checkout init --no-cone
printf '/Cargo.toml\n/src/\n' > /tmp/tiny-gpu-agent/.git/info/sparse-checkout
git -C /tmp/tiny-gpu-agent checkout bcf0eb100590d737f07952736d9391fa18d88c49
git -C /tmp/tiny-gpu-agent apply --unidiff-zero "$TINY_EXPERIMENT/upstream.patch"
cp -R "$TINY_PROJECT/runtime/tinyasr-helper" /tmp/tiny-gpu-agent/tinyasr-helper
git -C /tmp/tiny-gpu-agent/tinyasr-helper apply --unidiff-zero "$TINY_EXPERIMENT/helper.patch"
RUSTFLAGS='-L native=/tmp/tiny-gpu -l dylib=tinygpu -C link-arg=-Wl,-rpath,/tmp/tiny-gpu' cargo build --release --manifest-path /tmp/tiny-gpu-agent/tinyasr-helper/Cargo.toml
cat > /tmp/tiny-gpu/cpu-helper <<'SH'
#!/bin/sh
unset TINY_GPU
exec /tmp/tiny-gpu-agent/tinyasr-helper/target/release/sr-tinyasr "$@"
SH
cat > /tmp/tiny-gpu/gpu-helper <<'SH'
#!/bin/sh
export TINY_GPU=1
exec /tmp/tiny-gpu-agent/tinyasr-helper/target/release/sr-tinyasr "$@"
SH
chmod +x /tmp/tiny-gpu/cpu-helper /tmp/tiny-gpu/gpu-helper
TINY_DIR="$HOME/Library/Application Support/SpeechRuntime/Models/tinyasr-en-ru-uk"
TINY_AUDIO="$HOME/Downloads/SpeechRuntime-Kubernetes-benchmark-2026-12-03/kubernetes-16k-mono.wav"
python3 "$TINY_EXPERIMENT/compare.py" --cpu /tmp/tiny-gpu/cpu-helper --gpu /tmp/tiny-gpu/gpu-helper --model "$TINY_DIR/model.tzf" --vad "$TINY_DIR/silero_vad.onnx" --audio "$TINY_AUDIO" --offset 600 --seconds 120 --repeats 3 --output-dir /tmp/tiny-gpu-results-long
```

При повторении проверить, что `attempts == successes > 0`, `tiny-gpu executed` указывает устройство и длительность GPU; для фиксированного русского добавить `--language ru`. Тексты и метрики сохраняются с правами 0600. Окружение Core ML и extractor создаются по [инструкции предыдущего эксперимента](../tinyasr-coreml/README.md#воспроизведение).
