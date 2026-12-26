# Просмотр академических данных

Отдельный интерфейс для операторов. [Приложение](app.py) работает с представлениями, доступными роли чтения. [Описание доступа](read_access.sql) и [зависимости](requirements.txt) находятся рядом.

Сервис предназначен для закрытого окружения. В публичный API и обычный запуск сайта он не входит. Рабочие учётные данные и настройки развёртывания исключены.

## Локальная консоль DB 2.0

В режиме `ANDROMEDA_DATA_MODE=db2` сервис использует [маршруты списков](db2_console.py) и [локальный шаблон](console.html) на тех же адресах `/console/` и `/console/{identity}/list`. Сохраняются `AdminLogin`, проверка Host, проверка Origin при входе и подписанная сессия SQLAdmin. Сервис открывает через `andromeda_db2.compat.snapshot` только действующий выпуск МГТУ v1 по `ANDROMEDA_DB2_DSN` локального читателя. Без DSN запуск прерывается до подключения. Движок DB 1.0, `academic_read` и [старый SQL доступа](read_access.sql) в этом режиме не используются.

На странице выпуска есть код, дата активации, SHA-256 пакета и версия проекции. В таблицах доступны поиск по видимым полям, сортировка по заголовкам и страницы по 50 строк. Для этого фиксированного пакета сервис читает все строки выбранного раздела в одной транзакции. Она удерживается до передачи тела ответа ASGI. Отзыв блокирует последующие чтения с HTTP 503. Уже открытая страница обновляется по запросу пользователя. Данные не кэшируются. Форм изменения записей и экспорта нет.

В пакете `bmstu-2026` представлены 152 программы, 53 направления, 77 кафедр, одна кампания, 127 предложений, 318 строк статистики и 152 плана. В разделе мест и квот нет записей. Это не означает нулевой набор. В разделе источников явно указано, что закрытый реестр исходных артефактов недоступен. Другие вузы и история выпусков находятся за пределами этой проекции.

### Установка и проверка

Запускайте PowerShell из каталога сервиса. В переменных `$product` и `$research` укажите корни согласованных копий. `$wheel` указывает на проверенный wheel SDK этой поставки, `$env:ANDROMEDA_DB2_PG_BIN` на каталог PostgreSQL 16.12. Предполагается установленное окружение backend с тем же SDK. В `$studioHome` укажите новый приватный каталог вне Git.

```powershell
$env:PYTHONUTF8 = '1'
$rc = Join-Path $research 'docs/db-v2/stage-05/integration-rc'
$py = Join-Path $product 'backend/.venv/Scripts/python.exe'
$studio = Join-Path $studioHome 'Scripts/python.exe'
uv venv --python 3.11 $studioHome
uv pip install --python $studio --require-hashes -r requirements.txt
uv pip install --python $studio --require-hashes --no-deps -r "$rc/api/studio-httpx.txt" -r "$rc/api/studio-db2.txt"
uv pip install --python $studio --no-deps $wheel
uv pip check --python $studio
& $py -B "$rc/api/sqladmin_live.py" --product $product --studio-python $studio
```

Проверка создаёт отдельный временный кластер с тестовыми ролями, публикует пакет, проверяет интерфейс через Starlette TestClient и отзывает выпуск в этом кластере. Она не принимает DSN существующей БД.

### Ручной запуск

Используйте работающий локальный стенд после `andromeda_db2.sandbox init` с импортом из Research. Укажите его каталог в `$sandboxHome`. Для первого входа задайте в `$env:CREDENTIALS_DIRECTORY` путь к новому каталогу в приватной папке вне Git. Один раз выполните команду ниже и введите отдельный пароль по запросу. Содержимое каталога нельзя публиковать.

```powershell
& $studio -B -c '
import getpass, os, secrets
from pathlib import Path
from app import password_digest
from andromeda_db2.sandbox import write_private
root = Path(os.environ["CREDENTIALS_DIRECTORY"])
password = getpass.getpass()
if not 12 <= len(password) <= 256:
    raise SystemExit("Use 12 to 256 characters")
root.mkdir(mode=0o700)
salt = secrets.token_bytes(16)
write_private(root / "session-key", secrets.token_urlsafe(32))
write_private(root / "password-verifier", salt.hex() + ":" + password_digest(password, salt).hex())
'
```

Запускайте из чистой оболочки без унаследованных DSN и настроек libpq. Команда проверяет адрес, версию, каталог и тестовую метку стенда и передаёт дочернему процессу DSN читателя через окружение.

```powershell
& $py -B -c '
import os, subprocess, sys
from pathlib import Path
from andromeda_db2.sandbox import Sandbox
box = Sandbox(Path(sys.argv[1]))
box.verify()
env = dict(os.environ, ANDROMEDA_DATA_MODE="db2", ANDROMEDA_DB2_DSN=box.dsn("reader"))
subprocess.run([sys.argv[2], "-B", "-m", "uvicorn", "app:create_app", "--factory", "--host", "127.0.0.1", "--port", "8186", "--no-access-log"], env=env, check=True)
' $sandboxHome $studio
```

Откройте [консоль](http://127.0.0.1:8186/console/) и войдите под именем `admin`. После проверки нажмите «Выйти» и остановите процесс через Ctrl+C. Переменные режима и DSN заданы только дочернему процессу. Обычная конфигурация сервиса с режимом `db1` остаётся прежней.
