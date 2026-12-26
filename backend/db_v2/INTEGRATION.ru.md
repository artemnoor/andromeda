# Андромеда с DB 2.0 на локальном стенде

SDK `andromeda-db2 0.4.0rc1` · PostgreSQL 16.12 · Alembic `0026_compat`. Инструкция для Windows и PowerShell 7. Все процессы слушают только loopback. Установщик не принимает адрес рабочей базы. Тестовые роли, журнал, архив и секреты должны оставаться в закрытом каталоге оператора за пределами Git.

## 1. Получить и установить

Потребуются Git, Python 3.11, uv (проверялась версия 0.11.28), Node.js 22.13 с npm 10 и дистрибутив PostgreSQL 16.12 с ICU и утилитами клиента и сервера в PATH. Службу PostgreSQL устанавливать не требуется. Нужен доступ к обоим репозиториям, пакетам и браузеру Chromium. Запускайте под обычной учётной записью из нового короткого пути без настроек чужих серверов в переменных PG*. Для сопоставления с протоколом берите испытанные SHA из [отчёта Research](https://github.com/artemnoor/andromeda-db-research/blob/codex/db2-integration-rc/docs/db-v2/stage-05/integration-rc/REPORT.md). Полная история нужна для миграционной репетиции.

~~~powershell
$branch = 'codex/db2-integration-rc'
git clone --branch $branch https://github.com/artemnoor/andromeda.git product
git clone --branch $branch https://github.com/artemnoor/andromeda-db-research.git research
$p = (Resolve-Path product).Path
$r = (Resolve-Path research).Path
$rc = "$r/docs/db-v2/stage-05/integration-rc"
$work = Join-Path $env:LOCALAPPDATA ('AndromedaRC-' + [guid]::NewGuid().ToString('N').Substring(0,8))
$env:ANDROMEDA_DB2_PG_BIN = Split-Path (Get-Command postgres.exe).Source
$env:PYTHONUTF8 = '1'
$env:PYTHONDONTWRITEBYTECODE = '1'
python "$p/backend/db_v2/install_lab.py" --research $r --out "$work/setup"
$py = "$p/backend/.venv/Scripts/python.exe"
$db = 'andromeda_db2.sandbox'
$lab = "$work/demo"
~~~

В `$work/setup/installation.json` сохраняются версии, SHA клонов, контрольные суммы lock-файлов и двух совпавших сборок. Wheel лежит в `setup/distribution`. Установка использует отдельные среды приложения и исторических проверок. Вторая нужна из-за закреплённого PDF-парсера. Команда `uv run` с автоматической синхронизацией может заменить установленный wheel исходниками. Для проверок вызывайте указанный Python напрямую. После прерывания установки добавьте `--resume` к прежней команде. Нужны те же два чистых checkout. Обе сборки выполнятся заново, даже если на диске остался неполный wheel.

## 2. Открыть приложение

~~~powershell
& $py -B -m $db --home $lab init --product $p --research $r
& $py -B -m $db --home $lab verify
& $py -B -m $db --home $lab serve --product $p --build
~~~

Откройте [каталог](http://127.0.0.1:4181/programs). В демонстрации есть восемь проверенных карточек четырёх вузов, выдержка из плана и отдельный срез 152 программ МГТУ. Сборка использует `VITE_ANDROMEDA_DB2=1`, штатный FastAPI запускается с `ANDROMEDA_DATA_MODE=db2`. Параметры старой БД не передаются. [Кафедры МГТУ](http://127.0.0.1:4181/programs?scope=bmstu) и [профтест](http://127.0.0.1:4181/discover) читают совместимую проекцию того же стенда. Её профили отражают только часы, для которых есть правило классификации.

1. Введите 09.03.04 и сравните карточки ННГУ за 2024 и 2025 годы. В [наборе 2025](http://127.0.0.1:4181/programs/cohort/nn-rpis-2025) меняйте дисциплины и проверяйте пояснение к карьерному соответствию.
2. Перед изменением сохраните идентификатор выпуска из [ответа API](http://127.0.0.1:8181/api/v2/programs/nn-rpis-2025). У [редактора](http://127.0.0.1:4181/editor) укажите `nn-rpis-2025`. В защищённом поле используйте значение `tokens.curator` из локального `$lab/private.json`. Для чтения истории есть отдельный `tokens.auditor`. Переносите только нужное значение в локальной сессии, не выводите содержимое файла в терминал или журнал. Для автоматической приёмки доступ вводить не нужно.
3. Уточните координату на `План!A63:CY71` и добавьте пояснение о выборе дисциплин. Опубликуйте, откройте текущую карточку и запросите в редакторе исходный выпуск. Правка координаты не изменяет файл или учебные факты. После отзыва обычное чтение карточки возвращает 404. При ошибке оператора получайте новое подтверждение источника.

Завершайте `serve` клавишами Ctrl+C. Повторный запуск с теми же портами возможен без `--build`. Для смены портов используйте `--api-port` и `--web-port`. Чтобы подключить локальную Studio для текстов сайта, см. [сценарий Studio](https://github.com/artemnoor/andromeda-db-research/blob/codex/db2-integration-rc/docs/db-v2/stage-05/integration-rc/api/STUDIO.md).

## 3. Автоматическая приёмка и оригиналы

Остановите серверы с этими портами. Команда ниже разворачивает собственные временные кластеры, собирает приложение, проверяет браузер, HTTP, сбой, резервную копию, историю и откат. Она оставляет отчёты и не меняет `$lab`.

~~~powershell
& $py -B "$rc/operations.py" --product $p --out "$work/demo-check"
~~~

Для полного каталога возьмите отдельно разрешённый набор, расположив проверенные файлы в подкаталогах `raw` и `holdout` каталога `corpus`. [Реестр и инструкции](https://github.com/artemnoor/andromeda-db-research/blob/codex/db2-integration-rc/docs/db-v2/stage-05/integration-rc/data/README.md) объясняют проверку SHA-256 и неповторяемые загрузки по живым адресам. При изменении оригинала проверка завершается с ошибкой. В полном каталоге 40 карточек семи вузов. Для одних программ доступен план, для других только схема или условия приёма.

~~~powershell
$corpus = (Resolve-Path corpus).Path
& $py -B "$rc/operations.py" --product $p --raw "$corpus/raw" --holdout "$corpus/holdout" --out "$work/full-check"
& $py -B -m $db --home "$work/full" init --product $p --research $r --raw "$corpus/raw" --holdout "$corpus/holdout"
& $py -B -m $db --home "$work/full" serve --product $p --build
~~~

## 4. Сохранить, восстановить, откатить

~~~powershell
& $py -B -m $db --home $lab backup --archive "$work/demo.dump"
& $py -B -m $db --home "$work/recovered" restore --archive "$work/demo.dump"
$restored = (& $py -B -m $db --home "$work/recovered" verify | ConvertFrom-Json)
if ($restored.status.profile_links_sealed) {
    & $py -B -m $db --home $lab start
    & $py -B -m $db --home "$work/recovered" reconcile-results --source-home $lab
}
& $py -B -m $db --home "$work/recovered" verify
& $py -B -m $db --home "$work/recovered" stop
~~~

Для восстановления нужен собственный доверенный архив и файл `.sha256` рядом с ним. Восстановление создаёт отдельный кластер, проверяет данные и меняет ключи сессий. Изменения после создания архива требуют повторной поставки. Копии содержат служебные данные и не предназначены для публикации.

Если копия содержит действующие [ссылки профтеста](COMPAT_RESULTS.md), PostgreSQL при восстановлении блокирует их чтение и запись. Для сверки остановите приём команд на исходном стенде, оставьте сам PostgreSQL запущенным. Команда `reconcile-results` принимает только исходный изолированный стенд этого архива. Она сверяет служебные UUID, версии, срок и контрольную сумму, переносит отзывы и удаления, затем возвращает доступ. Если источник недоступен, оставьте ссылки закрытыми. Сверка не заменяет повтор всех подтверждённых после резервирования изменений каталога, публикаций и прав. До проверки этих изменений закрывайте весь восстановленный стенд для пользователей.

Для отката **пояснения** после шага 2 введите UUID выпуска до публикации. Команда создаёт новый выпуск. Снятые программы так не возвращаются. При конкурентной правке сервер отклоняет устаревшее ожидание. Для повтора одной команды сохраните прежние значения всех параметров, включая `$command`.

~~~powershell
$before = [guid](Read-Host 'UUID выпуска до правки')
$expected = (& $py -B -m $db --home $lab status | ConvertFrom-Json).release_id
$command = [guid]::NewGuid()
& $py -B -m $db --home $lab rollback --program nn-rpis-2025 --expected $expected --from-release $before --command-id $command
& $py -B -m $db --home $lab verify
& $py -B -m $db --home $lab stop
~~~

Команды `status` и `verify` запускают остановленный кластер. `rotate` меняет только локальные тестовые сессии. `load` с теми же аргументами, что у `init`, повторяет поставку. После работы остановите каждый использованный кластер. Для исходного режима приложения оставьте переменные DB2 незаданными в отдельном окружении и пересоберите клиент. При репетиции переключения применяется только отдельная тестовая копия данных. Этот стенд не переключает пользователей, не выполняет развёртывание и не заменяет приёмку владельца.
