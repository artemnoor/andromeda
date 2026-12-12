# Документация Андромеды

[Обзор](../README.md) · [Сценарии](TOUR.md) · [Запуск](START.md) · [Версии](RELEASES.md) · [Сервер](../backend/README.md)

Запускайте команды Python, uv, Make и Docker Compose из `backend/`, команды npm для сайта из `frontend/`.

Ниже приведены инженерные материалы по компонентам. Документы с датами и архивные отчёты описывают состояние проекта на момент их подготовки.

## Architecture and decisions

- [Architecture](architecture/ARCHITECTURE.md)
- [Baseline inventory](architecture/CURRENT_STATE.md)
- [Migration report](architecture/MIGRATION_REPORT.md)
- [Proposal and publication workflow](architecture/PROPOSAL_WORKFLOW.md)
- [ADR register](adr/)

## API and data model

- [API v1 contract](api/API.md)
- [API readiness and limits](api/API_READINESS.md)
- [Curriculum identity](data-model/CURRICULUM_IDENTITY.md) · [Subject classification](data-model/SUBJECT_CLASSIFICATION.md)
- Historical academic-data [model](data-model/ACADEMIC_DATA_MODEL_pre_v1_1.md) · [schema history](data-model/ACADEMIC_DATA_HISTORY_pre_v1_1.md)

## Operations

- [Local development and PostgreSQL setup](operations/LOCAL_DEVELOPMENT.md)
- [Ingestion operator guide](operations/INGESTION_OPERATIONS.md)
- [Ingestion audit](operations/INGESTION_AUDIT.md)
- [Live source validation](operations/LIVE_VALIDATION.md)
- [Known issues](operations/KNOWN_ISSUES.md)
- [Directus viewer setup](operations/directus/DIRECTUS.md)
- [Directus navigation and relations](operations/directus/DIRECTUS_UX.md)
- [Directus metadata implementation notes](operations/directus/DIRECTUS_METADATA.md)

## Historical documentation

[Pre-v1.1 architecture](archive/ARCHITECTURE_pre_v1_1.md) and [pre-v1.1 migration report](archive/MIGRATION_REPORT_pre_v1_1.md) are retained as historical snapshots. Their old ownership claims do not describe the current migration tree.

## Future work

- [Graph Explorer](architecture/GRAPH_EXPLORER.md)
