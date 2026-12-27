<div align="center">

<img src="frontend/public/assets/andromeda-symbol.png" width="72" alt="">

# Андромеда

**Как выбрать направление в МГТУ имени Н. Э. Баумана**

[Сайт](https://andromedabmstu.ru/) · [Каталог](https://andromedabmstu.ru/programs) · [Профтест](https://andromedabmstu.ru/discover) · [Сравнение](https://andromedabmstu.ru/compare)

[![Версия](https://img.shields.io/github/v/release/artemnoor/andromeda?label=release&color=3756d4)](https://github.com/artemnoor/andromeda/releases/latest)
[![Проверки](https://github.com/artemnoor/andromeda/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/artemnoor/andromeda/actions/workflows/ci.yml)
[![Права](https://img.shields.io/badge/rights-reserved-283044)](LICENSE)

</div>

**Испытательная ветка DB 2.0.** [Установка и запуск на локальных данных](backend/db_v2/INTEGRATION.ru.md) · [SDK и расширения](backend/db_v2/README.md). Публичные ссылки на этой странице относятся к действующему сайту.

[![Главная страница Андромеды](docs/images/home1440.png)](https://andromedabmstu.ru/)

Например, вам интересны и математика, и программирование. В каталоге можно найти подходящие направления, открыть учебные планы и сравнить, где больше времени уделяют вычислительным методам, а где разработке программ. Если пока непонятно, с чего начать, пройдите короткий профтест.

| Программ | Направлений подготовки | Кафедр | Кампания |
|:---:|:---:|:---:|:---:|
| **152** | **53** | **77** | **2026** |

На момент выпуска v1.0.0. Выгрузка охватывает часть программ университета. Условия приёма сверяйте с [официальным сайтом МГТУ](https://bmstu.ru/).

## От интереса к выбору

1. **[Пройдите профтест](https://andromedabmstu.ru/discover)**, чтобы получить подборку программ по интересам и предпочтениям.
2. **[Откройте каталог](https://andromedabmstu.ru/programs)**. Сначала показаны направления. В меню доступны кафедры, все программы, избранное и история просмотров.
3. **[Сравните до трёх программ](https://andromedabmstu.ru/compare)** по предметам, учебной нагрузке и условиям поступления. Сохраните результат в PDF.

| Каталог | Сравнение |
|:---:|:---:|
| [![Каталог по направлениям](docs/images/programs1440.png)](docs/images/programs1440.png) | [![Сравнение программ](docs/images/compare1440.png)](docs/images/compare1440.png) |

[Мобильная версия и примеры сценариев →](docs/TOUR.md)

## Как устроен проект

**[frontend/](frontend/)** содержит сайт и браузерные тесты. **[backend/](backend/)** содержит сервер, инструменты загрузки данных и окружение PostgreSQL. У каждой части свои зависимости и инструкция запуска.

```mermaid
flowchart LR
  A[Источники МГТУ] --> B[Парсеры]
  B --> C[Проверка данных]
  C --> D[(PostgreSQL)]
  D --> E[FastAPI]
  E --> F[Каталог]
  E --> G[Сравнение]
  H[Профили программ] --> I[Профтест]
  I --> F
```

| Раздел | Что внутри |
|---|---|
| [Интерфейс](frontend/) | React, TypeScript, React Router, Vite, пререндеринг страниц |
| [Сервер](backend/services/api/) | FastAPI, публичный API чтения, сценарии публикации данных |
| [Загрузка](backend/services/ingestion/) · [CLI](backend/services/ingestion-cli/) | Разбор источников и подготовка изменений |
| [Модель](backend/domain/) · [Пакеты](backend/packages/) | Предметная область, контракты, миграции и проверка выпусков |
| [Данные](backend/data/bmstu-2026/) | Нормализованный набор и отчёт об источниках |
| [Редактор](backend/services/site-editor/) · [SQLAdmin](backend/services/sqladmin/) | Отдельные служебные приложения |
| [Первый интерфейс](frontend/legacy/) | Предыдущая реализация без React |

## Документация

[Локальный запуск](docs/START.md) · [Справочник сервера](backend/README.md) · [API](docs/api/API.md) · [Архитектура](docs/architecture/ARCHITECTURE.md) · [Все документы](docs/README.md)

[История изменений](CHANGELOG.md) · [Версии](docs/RELEASES.md) · [Сообщить об ошибке](https://github.com/artemnoor/andromeda/issues/new/choose) · [Безопасность](SECURITY.md)

## Права

Исходники опубликованы для ознакомления. Все права на новые авторские материалы защищены. Для ранее опубликованной основы MIT и сторонних компонентов действуют их собственные условия. [Подробности и исключения](LICENSE).
