# Как подключить собственные таблицы к Андромеде

Пример работает с искусственными данными библиотеки. В файле [полок](examples/library/shelves.csv) и файле [книг](examples/library/volumes.tsv) встречаются одинаковые коды `001` и `002`. Колонки сохраняют русские заголовки. Каждая книга ссылается на полку по её исходному коду.

Начните в `backend/db_v2` в отдельном окружении Python 3.11 или новее. Для подготовки данных достаточно файлов проекта и установленных зависимостей. Команды ниже не соединяются с базой. Имена каталогов результатов должны быть свободны.

```powershell
python -m pip install .
andromeda-types plan examples/library/volumes.tsv examples/library/contracts --include examples/library/shelves.csv --layout examples/library/layout.json --preview
```

Ожидаются четыре строки. Предварительная проверка покажет четыре недостающих наблюдения и четыре решения. При записи потребуются настоящие основания. В пакетах можно использовать CSV, TSV и JSON Lines. Для загрузки нескольких обычных таблиц заранее задайте соответствие колонок в [карте источников](examples/library/layout.json).

## Новый тип из одной таблицы

```powershell
andromeda-types scaffold examples/library/shelves.csv --kind ext_shelf --channel library --separator semicolon --key-column "Код" --key-field code -o shelf-draft
andromeda-types plan examples/library/shelves.csv shelf-draft/contracts --layout shelf-draft/layout.json --preview
```

1. Откройте `shelf-draft/contracts/ext_shelf.json`. Черновик построен по заголовкам. Поля получают тип `text`. Задайте подходящие типы, ограничения и смысл. Если изменили имя поля, обновите его в `layout.json`.
2. В этом примере `Код` одновременно определяет локальный ключ и хранится в поле `code`. Значение `001` сохраняет нули. Одинаковые коды полки и книги различаются по типу.
3. Посмотрите готовые декларации [полки](examples/library/contracts/shelf.toml) и [книги](examples/library/contracts/volume.toml). Для ссылки задаются целевой тип и поле `shelf`. Указание `local` в карте разрешает ссылку по коду из другой таблицы в том же пакете. Строки можно переставлять.
4. Для проверки автономности пакета используйте `andromeda-types check examples/library/contracts --complete`. Список встроенных целей выводит `andromeda-types targets`. Команда `andromeda-types schema examples/library/contracts/volume.toml` выдаёт JSON Schema для формы ввода.

Имя типа должно начинаться с `ext_`. Доступны текст, целое, точное десятичное, дата, момент времени со смещением, логическое значение, перечисление, список строк, UUID, ссылка и список ссылок. Сравнение полей с помощью `after` проверяет строгий порядок двух значений одного поддерживаемого типа. По умолчанию заполненное поле требует подтверждённого факта. Используйте `evidence = "row"` только для явно обоснованных структурных данных.

## Догрузить книги без повторной записи полок

Если полки уже загружены, сохраните результаты их записи. При загрузке новых книг передайте только файл книг, прежнюю карту и проверенные соответствия полок. Следующая команда использует [вымышленные квитанции](examples/library/shelves.example.json) только для проверки формата.

```powershell
andromeda-types plan examples/library/volumes.tsv examples/library/contracts --layout examples/library/layout.json --partial --known examples/library/shelves.example.json --preview
```

Получится две строки книг. Список полок останется без изменений. Без `--partial` требуется полный набор таблиц из карты. Для записи через SDK передайте в `Bundle.read` параметры `partial=True`, `known=shelves` с реальными результатами прошлой записи и `evidence` только для поступивших книг. Так же можно исправить одну книгу через `Writer.revise`. Укажите её предыдущую версию в `previous`. Один ключ не может одновременно быть входной строкой и внешней ссылкой в `known`.

## Два поставщика прислали одинаковый код

Для независимых источников выберите устойчивые короткие имена, например `east` и `west`. Если два подразделения используют одну и ту же карту, разделите их поставки при чтении.

```powershell
andromeda-types plan examples/library/volumes.tsv examples/library/contracts --include examples/library/shelves.csv --layout examples/library/layout.json --namespace east --preview --evidence-template east-bindings.json
```

Команда создаст файл с четырьмя ключами. У полки и книги с кодом `001` получатся ключи `east.ext_shelf:001` и `east.ext_volume:001`. Исходные коды останутся в поле `code`. Обе книги ссылаются только на полки `east`. Для второй поставки повторите команду с `west` и другим именем файла. Если обе таблицы описывают один и тот же объект, решение о сопоставлении должен принять владелец данных.

1. Храните карту оснований локально. В ней есть исходные ключи. Для каждой строки замените `[null, null]` на два проверенных UUID в порядке «наблюдение, решение». Их должен предоставить адаптер. Пустая карта не подтверждает ни одной строки.
2. Замените в команде `--preview --evidence-template` на `--evidence` и укажите заполненный файл. Структурная проверка не заменяет проверку основания и прав в PostgreSQL.
3. В `bundle.read` передайте `namespace="east"` и `evidence` из заполненного файла. Для ранее загруженных полок `known` должен содержать их полные ключи. Включайте имя источника уже с первой загрузки. У прежних пакетов без него сохраняется формат `ext_shelf:001`.

Можно закрепить `namespace` прямо в описании каждой таблицы. Для связей с общей таблицей укажите в записи книг `"link_namespaces": {"shelf": "campus"}` и в записи полок `"namespace": "campus"`. Если полки уже загружены без имени, используйте `{"shelf": null}`. См. [тест двух поставщиков](tests/test_0513_source_names.py) и [пример исправления через Writer.revise](tests/test_0513_evolve.py).

## В источнике появилась новая колонка

В [новой таблице](examples/library/revised/volumes.tsv) изменился порядок столбцов, добавлены переплёт и ещё одна книга. Передайте прежние контракты и карту.

```powershell
andromeda-types evolve examples/library/revised/volumes.tsv examples/library/contracts --layout examples/library/layout.json -o library-next
andromeda-types check library-next/contracts --complete
andromeda-types plan examples/library/revised/volumes.tsv library-next/contracts --include examples/library/shelves.csv --layout library-next/layout.json --preview
andromeda-types compile library-next/contracts --complete --transaction -o library-next/install.sql
```

Проверьте `library-next/contracts/ext_volume.v2.json` и `library-next/layout.json`. Ожидаются две полки первой версии и три книги второй. Новая колонка становится необязательным текстом. Для переименования или удаления столбца потребуется явное сопоставление. Пакет сохраняет прежние версии. Проверяйте новую декларацию до установки. Сгенерированный SQL предназначен для проверки и плановой установки владельцем в изолированной DB 2.0.

## Подключить совершенно новую таблицу

Проведём [две встречи с читателями](examples/library/readings.tsv). Каждой встрече нужна ссылка на книгу. Исходные коды встреч и книг совпадают. В карте у них разные типы, поэтому ключи остаются разными.

Продолжите в каталоге, где выполнили `evolve`. Если начали сразу с этого шага, замените `library-next` на `examples/library`, а `revised/volumes.tsv` на `volumes.tsv`. Так получится шесть строк вместо семи.

```powershell
andromeda-types add examples/library/readings.tsv library-next/contracts --layout library-next/layout.json --kind ext_reading --channel library --key-column "Код" --key-field code --link "Книга" volume volumes.tsv --field "Дата" day date --field "Мест" seats integer -o library-events
andromeda-types check library-events/contracts --complete
andromeda-types plan examples/library/readings.tsv library-events/contracts --include examples/library/revised/volumes.tsv --include examples/library/shelves.csv --layout library-events/layout.json --preview
andromeda-types compile library-events/contracts --complete --transaction -o library-events/install.sql
```

В `library-events` сохраняются обе схемы книги и схема полки. Добавляется только тип `ext_reading` с первой версией. Команда `add` читает заголовок новой таблицы и ранее проверенную карту. `plan` читает строки, проверяет даты, целые числа и все ссылки. Для реальной записи потребуются подтверждения происхождения.

| Что есть в таблице | Как задать при создании |
|---|---|
| Код из другой таблицы | `--link "Книга" volume volumes.tsv` берёт тип и поставщика из карты книг |
| Несколько кодов в одной ячейке | `--link-list "Книги" books volumes.tsv` ожидает массив JSON из строк |
| Готовый UUID организации | `--reference "Вуз" university organization` проверяет формат и объявляет целевой тип |
| Необязательное значение | `--field "Мест" seats integer --optional "Мест"` |
| Предметный интервал строки | `--metadata "С" valid_from --metadata "До" valid_to` задаёт включённое начало и исключённый конец |

У каждой записи должно быть хотя бы одно предметное значение. Если кроме ключа есть только необязательная ссылка, сохраните исходный код через `--key-field code`. Тогда запись без ссылки останется содержательной. Ключ без этого параметра служит только для сопоставления.

Остальные столбцы по умолчанию становятся текстом. Если нужно добавить к старой таблице ссылку или поле другого типа, укажите `--link`, `--link-list`, `--reference` или `--field` в команде `evolve`. Такие новые поля всегда необязательны. Для другого поставщика укажите `--namespace` при создании его таблицы.

Если книги уже записаны, передайте `plan` только файл встреч с `--partial --known` и квитанциями книг. [Сквозной тест](tests/test_0513_add_table.py) проверяет этот путь, сохранность старого выпуска и повторную публикацию.

## Когда номер повторяется в разных корпусах

В [первой таблице](examples/reading_rooms/rooms.csv) есть три аудитории. Номер `001` встречается в корпусах А и Б. [Во второй таблице](examples/reading_rooms/visits.tsv) указаны посещения. Для такой поставки не нужно добавлять служебный столбец. Повторите `--key-column` для каждой части ключа по порядку. В `--link-key` укажите имя ссылки, файл назначения и собственные колонки в том же порядке.

```powershell
andromeda-types scaffold examples/reading_rooms/rooms.csv --kind ext_room --channel reading --separator semicolon --key-column "Корпус" --key-column "Аудитория" --field "Корпус" building text --field "Аудитория" number text --field "Название" name text -o rooms
andromeda-types add examples/reading_rooms/visits.tsv rooms/contracts --layout rooms/layout.json --kind ext_visit --channel reading --key-column "Код" --key-field code --link-key room rooms.csv "Корпус" "Аудитория" --field "Читателей" visitors integer -o rooms-visits
andromeda-types plan examples/reading_rooms/visits.tsv rooms-visits/contracts --include examples/reading_rooms/rooms.csv --layout rooms-visits/layout.json --preview --evidence-template rooms-visits/keys.json
andromeda-types compile rooms-visits/contracts --complete --transaction -o rooms-visits/install.sql
```

В результате предварительной проверки будет три аудитории и два посещения. Колонки исходного ключа сохраняются как поля `building` и `number`. Ссылка `room` использует два значения, которые в таблице посещений нужны только для поиска аудитории. Чтобы сохранить их также отдельными полями, явно добавьте `--field` для нужных колонок.

Порядок частей закреплён в `layout.json`. Можно менять порядок строк и колонок в самом файле. Перестановка частей ключа **в карте** меняет идентичность записей. Сверьте ключи в `rooms-visits/keys.json` и сохраните исходную карту с поставкой. Формат прежних одиночных ключей сохранён. Для необязательной ссылки при добавлении таблицы используйте `--optional-link-key` вместо `--link-key`. В такой ссылке можно оставить пустыми все части. Если указана только часть ключа, исправьте строку в источнике. Для одной ячейки с составной ссылкой передайте JSON-массив строк, например `["Б","001"]`, для списка ссылок передайте массив таких массивов.

Если рецензент подтвердил каждый файл целиком, используйте `package.read_delivery(files, evidence=evidence, decisions=decisions, layout=...)` внутри `claim_files`. Ключи в `decisions` совпадают с метками файлов. Проверяются редакция, исходные байты, время наблюдения и привязка всех ответов к одному запуску. [Сквозной пример](tests/test_0513_composite_keys.py) показывает первую публикацию, повтор закрытого импорта и догрузку без повторной записи аудиторий.

## Сверить очередную поставку с предыдущей

В этой учебной карте сохранены две полки. В новом файле есть ещё две книги.

```powershell
andromeda-types plan examples/library/volumes.tsv examples/library/contracts --include examples/library/shelves.csv --layout examples/library/layout.json --prior examples/library/shelves.example.json --preview
```

Счётчик `matched` равен 2, `new` равен 2, `outside_input` равен 0. Совпадение исходного ключа ничего не говорит об изменениях полей. Пропущенные объекты остаются в истории. Для своей поставки подставьте карту, полученную из настоящего результата записи.

В адаптере сохраните привязки **до** завершения операции. На каждую поставку выделите собственное имя в закрытом каталоге. В примере `received` содержит результат `writer.write(items)`, `files` и `evidence` получены при следующей загрузке, `decisions` задаёт решения по каждому файлу.

```python
from andromeda_db2.extensions import load_bindings, previous_for, save_bindings

save_bindings("delivery-01.json", received)
prior = load_bindings("delivery-01.json")
rows = package.read_delivery(
    files, evidence=evidence, decisions=decisions,
    layout=layout, partial=True, prior=prior,
)
selected = previous_for(rows, prior, additions={"ext_volume:003"})
written = writer.revise(rows, previous=selected, edition="release-02")
save_bindings("delivery-02.json", written, prior=prior)
```

Здесь пользователь проверил и подтвердил единственный новый ключ `ext_volume:003`. Если новых строк нет, опустите `additions`. Опечатка в известном ключе потребует отдельного подтверждения. Снимок сохраняет привязки пропущенных объектов. Полные квитанции, исходные файлы и решения сохраняйте отдельно. Для каждого владельца и пространства имён поставщика используйте свою карту. Пример требует файловой системы с жёсткими ссылками. При повторном сохранении допустимо только полное совпадение байтов.

## Как записывать и исправлять

Владелец устанавливает пакет одной транзакцией через `Bundle.install` либо проверенную миграцию. Для повторяющейся загрузки нужны роли редактора и импортёра. Пакет связывает каждую строку с наблюдением и решением по её ключу. Для завершённого импорта используйте `RunWriter` в обеих ролях, сохраняйте ключи и повторяйте неизменённые команды при восстановлении.

Первый вызов `writer.write(items)` возвращает словарь с идентификаторами сущностей и их версий. Сохраните его вместе с картой исходных ключей. В результате каждой строки SDK сохраняет `source_key`. При обмене квитанций двух книг местами проверка остановится до записи. Сверяйте соответствие ключа исходному объекту по данным источника. Для результатов до 0013 проверьте исходные ключи по журналу адаптера и укажите подтверждённый `source_key` в рабочей копии квитанции. Сохраните исходные доказательства. Завершённый импорт остаётся закрытым.

Для исправления передайте `writer.revise(items, previous=bindings, edition="release-02")`. В `bindings` каждой исправляемой строке соответствует результат предыдущего вызова. Для новой строки задайте `None` явно. Одинаковая подпись столбца или похожее название не доказывают идентичность объекта.

Все переданные исправления получают собственные версии и основания. В примере четыре существующих объекта получают новые утверждения, пятый создаётся. В истории остаётся девять версий. Пропущенная строка не означает удаления. Для самостоятельного следующего периода того же объекта задайте его `entity_id`, собственный ключ операции и непересекающийся интервал через `Writer.write`. Исправление ограничено периодом исходной версии. Даты задаются полуинтервалом, в котором правая граница исключена.

Подробные примеры работы с соединениями есть в [руководстве SDK](EXTENSIONS.md) и [сквозном тесте](tests/test_0513_evolve.py). Для проверки от первого импорта до повторной верификации обоих выпусков выполните в подготовленной [изолированной среде PostgreSQL 16.12](README.md#tests) следующую команду.

```powershell
python -m pytest -q tests/test_0513_evolve.py tests/test_0513_layout.py tests/test_0513_names.py tests/test_0513_incremental.py tests/test_0513_source_names.py tests/test_0513_add_table.py tests/test_0513_bindings.py tests/test_0513_composite_keys.py
```

Универсальная декларация покрывает перечисленные типы и правила. Для нового физического типа, собственной процедуры согласования, циклического создания связанных сущностей или нового бизнес-инварианта понадобится отдельная проверяемая реализация. Историю уже опубликованных данных сохраняйте вместе с исходными свидетельствами.

## Один документ на поставку

Когда решение относится ко всему файлу, его можно один раз прочитать вместе со сведениями об источнике. Для примера используется первая таблица библиотеки. В своём адаптере указывайте фактическое время получения с часовым поясом.

```python
from datetime import datetime, timezone
from andromeda_db2.extensions import Bundle
from andromeda_db2.sources import CapturedFile

package = Bundle.load("examples/library/contracts")
file = CapturedFile.read(
    "examples/library/shelves.csv", supplier="east", dataset="library",
    edition="december", observed_at=datetime(2026, 12, 12, tzinfo=timezone.utc),
)
preview = package.plan(file, layout="examples/library/layout.json",
                       partial=True, namespace="east", preview=True)
assert preview["versions"] == {"ext_shelf@1": 2}
```

В `file` находятся исходные байты, дата и метки поставки. Передавайте этот объект и на хранение, и в `package.read`. Если на диске тем временем появилась другая версия файла, сохранённый экземпляр останется прежним. Поставщик `supplier` определяет источник внутри организации. Пространство имён `namespace` разделяет ключи строк. Задайте его до первой поставки и сохраните для повторов.

Передайте в `claim_files` словарь полученных файлов, например `{"shelves": file}`. Программа сама зарегистрирует оригиналы, поэтому передать по ошибке идентификатор прежнего файла вместо нового нельзя. Эта команда связывает ключ попытки с содержимым, именами файлов, набором данных, редакцией и временем наблюдения. При перестановке файлов результат сохраняется. Смена хотя бы одного из этих параметров при прежнем ключе вызывает конфликт. Версию парсера и карты задайте отдельным аргументом `revision`. Наблюдения создаются в одной транзакции. Согласование выполняет рецензент. Повторно используйте исходные ключи и время получения. Если данные изменились, нужны новая редакция источника, новая попытка и сохранённые квитанции предыдущих строк.

[Пример записи и границы применения](EXTENSIONS.md#capture-a-complete-local-delivery) показывают, как сохранить две полки по одному наблюдению. Если у каждой строки своё основание, используйте отдельные указатели и карту подтверждений. В больших поставках учитывайте расходы памяти и места при хранении текста целого документа.
