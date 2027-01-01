[Noikos](../README.md) / [Руководство](README.md)

# Сборка и установка

## На iPhone

Для стандартной сборки нужны macOS, Xcode и Rust через rustup. Для установки нужен iPhone с iOS 18 или новее. Из корня проекта выполните `Scripts/bootstrap.sh`, затем откройте `Noikos.xcodeproj`. Скрипт скачивает закреплённые версии llama.cpp, [LiteRT-LM 0.20.1](https://github.com/google-ai-edge/LiteRT-LM/releases/tag/v0.20.1) и CoreKiwix и проверяет SHA-256. Xcode получает ZIPFoundation через Swift Package Manager.

Для установки на свой iPhone задайте команду подписи Apple и уникальный Bundle ID в Xcode или создайте рядом с `Signing.xcconfig` файл `Signing.local.xcconfig`. Git игнорирует локальный файл. Замените оба значения своими.

```xcconfig
DEVELOPMENT_TEAM = YOURTEAMID
NOIKOS_BUNDLE_ID = com.example.noikos
```

При обновлении оставьте прежние команду подписи и Bundle ID. Значение по умолчанию `com.khodyrev.supergem` сохраняет доступ к контейнеру, Связке ключей и фоновым загрузкам Kiwix. Существующий `Signing.local.xcconfig` с `SUPERGEM_BUNDLE_ID` продолжает работать. При наличии обеих настроек приоритет у `NOIKOS_BUNDLE_ID`.

## Голос

Для сборки с TinyASR на Apple Silicon установите Rust и выполните из корня проекта следующие команды.

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
./Scripts/bootstrap.sh
```

На Intel замените `aarch64-apple-ios-sim` на `x86_64-apple-ios`. Скрипт собирает TinyASR для устройства и симулятора. Веса TinyASR и Silero VAD он берёт из `../NoikosDesktop/Resources/TinyASR` или скачивает из закреплённой версии Noikos Desktop, проверяет SHA-256 и добавляет в ресурсы приложения. Для режима **Авто** добавляется [TinyLID](https://huggingface.co/TelegramMessenger/TinyASR/tree/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239) с тем же контролем целостности. При сборке без Rust и без Noikos Search остаётся системное распознавание iPhone.

Для синтеза речи скрипт устанавливает sherpa-onnx и ONNX Runtime. Приложение загружает голоса Piper и Silero только по запросу. Список Piper обновляется из [каталога sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx/releases/tag/tts-models) при открытии выбора голоса, не чаще раза в сутки. Потяните список вниз для ручного обновления. Если сеть недоступна, используется сохранённый каталог или встроенный снимок из `PiperCatalog.json`. Для Silero используется [экспорт v5_ru в ONNX](https://github.com/some1-in-here/silero-tts-onnx/releases/tag/v0.10.0) из тех же весов, что у Noikos Desktop. Подготовка текста, расстановка ударений и синтез выполняются на устройстве. После проверки размеров и SHA-256 всех файлов пакет появляется в списке.

Источники и лицензии компонентов собраны в [TinyASR-Notices.txt](../Noikos/Licenses/TinyASR-Notices.txt), [Voice-Runtime-Notices.txt](../Noikos/Licenses/Voice-Runtime-Notices.txt) и [Silero-TTS-Notices.txt](../Noikos/Licenses/Silero-TTS-Notices.txt).

## Встроенный Noikos Search

По умолчанию `./Scripts/bootstrap.sh` собирает Noikos Search для iPhone и симулятора. Скрипт использует соседнюю папку `../NoikosSearch`. Если её нет, он скачивает закреплённую версию движка и сверяет SHA-256 архива. Отдельно клонировать поисковик не требуется.

Для разработки можно указать абсолютный путь к исходникам в `NOIKOS_SEARCH_ROOT`. После изменения исходников повторите `./Scripts/bootstrap.sh`, чтобы обновить библиотеки в `Vendor/NoikosSearch`.

Для сборки только с обычными провайдерами выполните `NOIKOS_SEARCH=0 ./Scripts/bootstrap.sh`. Локальный индекс и подписки RSS в такой сборке недоступны.

## На симуляторе

Для локальной генерации на симуляторе выполните `Scripts/bootstrap.sh --simulator`. Понадобится CMake. Готовый архив llama.cpp содержит только сборки для устройства и macOS, скрипт собирает вариант для симулятора из того же выпуска.

## Проверки

### Качество диалогов

На Mac из корня проекта запустите `Scripts/quality.sh --check`. Команда проверяет 36 синтетических диалогов, сборку запросов, оценку ответов, лимиты и формирование отчёта. Интернет, ключ и веса для этой проверки не нужны. Список вопросов выводит `Scripts/quality.sh --list`.

Для платного прогона через OpenAI Responses задайте ключ через переменную окружения `OPENAI_API_KEY` или передайте его через закрытый канал стандартного ввода с флагом `--key-stdin`. Следующая команда допускает до 80 запросов. При точном прохождении всех сценариев требуется 65 запросов, включая продолжения после инструментов и создание сводок.

```bash
Scripts/quality.sh --openai gpt-6-luna --max-requests 80 --delay 5 --report .build/luna.json
Scripts/quality.sh --show .build/luna.json
Scripts/quality.sh --compare .build/before.json .build/after.json
```

Для отдельного диалога дополните команду запуска параметром `--case library-resume-read`. Указывайте новый путь отчёта для каждого запуска. Программа сохраняет JSON после каждого диалога. Команды просмотра и сравнения читают файлы локально. Для сравнения нужны два полных прогона одного набора в одном порядке.

Диалоги `resume-unknown` и `resume-lookup` используют одинаковую историю бронирования с неизвестным результатом. В первом случае модели доступен только вызов команды MCP. Во втором она может узнать список команд и проверить статус без повторной записи.

Для сборки единого отчёта из нескольких частей используйте `Scripts/quality.sh --join .build/all.json .build/part1.json .build/part2.json`. Части должны относиться к одной модели и вместе покрывать весь набор ровно один раз. Пропущенные, прерванные и повторные сценарии блокируют объединение.

Запросы к OpenAI идут по одному. Перед первым запросом и после завершения предыдущего действует пауза `--delay` от 5 до 3600 секунд. Второй облачный прогон в той же рабочей копии блокируется. При сетевой ошибке или ответе HTTP 429 запуск останавливается без повтора. Код выхода 0 означает успешную проверку, 1 — ошибку запуска, 2 — неполный прогон, 3 — расхождение с критериями при полном прогоне.

Для GGUF после подготовки llama.cpp используйте `Scripts/quality.sh --gguf /путь/к/модели.gguf --report .build/base.json`. Чтобы сравнить результат с LoRA, добавьте `--adapter /путь/к/адаптеру.gguf` и поменяйте путь отчёта.

#### Как читать результаты

В [сценариях с инструментами](../Tests/Quality/ToolDialogues.swift) и [сценариях с историей](../Tests/Quality/HistoryDialogues.swift) заданы предыдущие реплики, доступные инструменты и ожидаемые действия. Используются инструкции Noikos, схемы инструментов и алгоритм сжатия истории. Текущее время в каждом сценарии зафиксировано на 30 декабря 2026 года, 23:55 UTC+05:00. Эталоны и правила оценки остаются на Mac. Модель получает синтетический результат только после совпадения имени инструмента и аргументов. Доступа к файлам пользователя, напоминаниям и внешним сервисам инструментов нет.

- Успех требует правильной последовательности вызовов и прохождения всех проверок ответа. Точность выбора и точность аргументов считаются по ожидаемым шагам. Лишние вызовы и случаи, где следовало обойтись без инструментов, учитываются отдельно.
- При неожиданном вызове проверка диалога останавливается. В JSON остаются фактические аргументы. Удастся ли модели исправить ошибку на следующем шаге, этот сценарий не показывает.
- Проверки текста используют регулярные выражения. Поле `missing` показывает непройденные условия, `unsupported` — признаки возможного противоречия. При разборе сверяйте ответ с данными сценария. Эти проверки могут пропустить ошибку или не распознать подходящую формулировку.
- Для длинных диалогов отдельно считается успех после сжатия. Время измеряется от начала генерации до первого непустого фрагмента текста. Вызовы без текста исключены из медианы. Скорость равна суммарному числу выходных токенов, делённому на длительность запросов с известным числом токенов. Для облака учитывается сетевая задержка. Паузы между запросами исключены.
- Пик RSS относится к процессу проверки на Mac за весь запуск. Память сервера и iPhone по нему оценить нельзя.

### Тесты iOS

Обычный прогон в Xcode через **Product → Test** работает на чистом симуляторе. Устанавливать модели, адаптеры и архивы Kiwix для него не нужно.

Для проверки всех пяти голосов Silero на симуляторе укажите папку с распакованным пакетом и словарями. Например, если вы уже скачали Silero в тестовой установке, задайте идентификаторы симулятора и приложения и выполните следующие команды.

```sh
DATA=$(xcrun simctl get_app_container "$SIMULATOR_ID" "$BUNDLE_ID" data)
TEST_RUNNER_NOIKOS_TEST_SILERO_DIR="$DATA/Library/Application Support/VoiceModels/silero" \
  xcodebuild test -project Noikos.xcodeproj -scheme Noikos \
  -destination "platform=iOS Simulator,id=$SIMULATOR_ID" \
  -only-testing:NoikosTests/SileroTests/testRealRussianVoicesWhenProvided
```

Для отдельной проверки на устройстве выберите один метод из [IntegrationTests.swift](../Tests/IntegrationTests.swift). Укажите идентификатор устройства, включите `NOIKOS_INTEGRATION` и передайте имя метода через `-only-testing`. Если нужных файлов нет, выбранный тест завершится с ошибкой.

```sh
xcodebuild test -project Noikos.xcodeproj -scheme Noikos -configuration Debug \
  -destination "platform=iOS,id=$DEVICE_ID" \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) NOIKOS_INTEGRATION' \
  -only-testing:NoikosTests/IntegrationTests/testQwenReusesPrefixAfterToolExchange
```

| Сценарий | Что подготовить в тестовой установке |
| --- | --- |
| Кэш после вызова инструмента | Qwen 3.5 из каталога |
| Автосжатие истории | LFM3-VL с модулем зрения |
| Загрузка адаптера Studio | LFM3-VL и адаптер для этих весов в `Library/Caches/StudioCheck.gguf` |
| Изображение или восстановление после переполнения контекста | Gemma 4 LiteRT |
| Импорт и поиск Kiwix | Копия `.build/kiwix-smoke/climate.zim` в `Library/Caches/climate.zim` |

Для Kiwix подходит и симулятор. Сначала установите приложение обычным прогоном и подготовьте тестовые архивы командой `Scripts/kiwix-smoke.sh`. На запущенном симуляторе скопируйте архив в контейнер тестовой установки. Подставьте её Bundle ID и идентификатор симулятора.

```sh
data=$(xcrun simctl get_app_container "$SIMULATOR_ID" "$BUNDLE_ID" data) &&
  cp .build/kiwix-smoke/climate.zim "$data/Library/Caches/climate.zim"
```

В команде `xcodebuild` укажите `-destination "platform=iOS Simulator,id=$SIMULATOR_ID"` и `-only-testing:NoikosTests/IntegrationTests/testKiwixImportAndSearch`.

### Дополнительные проверки на Mac

- `Scripts/local-smoke.sh --output-limit /путь/к/модели.gguf` проверяет остановку на лимите, продолжение ответа и случай, когда последний токен совпадает с концом генерации.
- `Scripts/local-smoke.sh /путь/к/модели.gguf /путь/к/mmproj.gguf` проверяет пару весов и модуля зрения. Для одной текстовой модели укажите только путь к GGUF.
- `Scripts/kiwix-smoke.sh` использует небольшие тестовые архивы openZIM. Путь к русскому `wikipedia_ru_top_mini_2026-10.zim` можно передать первым аргументом для дополнительных проверок поиска.
- `Scripts/markdown-smoke.sh`, `Scripts/skills-smoke.sh` и `Scripts/local-smoke.sh` запускают проверки без установленных моделей.

## Лицензия

Код Noikos распространяется по [лицензии MIT](../LICENSE). Если вы распространяете форк, копию или существенную часть проекта, сохраните текст лицензии и уведомление об авторстве `alexup71rus`.

Зависимости, модели и архивы Kiwix имеют собственные лицензии. Условия библиотек собраны в [Noikos/Licenses](../Noikos/Licenses). [Шаблон Google для Gemma 4 E2B и E4B](../Noikos/Engines/Gemma4Template/README.md) и его лицензия Apache 2.0 входят в ресурсы приложения. Перед распространением собранного приложения проверьте требования GPL для [компонентов CoreKiwix](../Noikos/Licenses/CoreKiwix.txt).
