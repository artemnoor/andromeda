# Как изменить часть опубликованного набора

Начиная с 0030 после установки схемы и до первой записи данных [оформите решение рецензента для каждого владельца](EVIDENCE_REVIEW.md#registry). Правило действует и для новой версии схемы. Локальная подготовка файлов и предварительная проверка доступны до регистрации.

Для целых файлов с одним решением на каждый файл используйте
[Delivery](DELIVERY.ru.md). SDK хранит карты в [журнале](JOURNAL.ru.md).
Для [совместного владения](JOINT.ru.md) укажите согласованные `partner_ids`.

При ручном управлении храните вместе ID выпуска и закрытую карту `save_bindings`. В ней есть соответствие
внешних ключей и внутренних версий, без копии значений предыдущих строк.
Проверяйте источник карты самостоятельно. База не восстанавливает утраченные
ключи внешнего файла. Передавайте все версии деклараций из обоих выпусков.

Для предварительного расчёта прочитайте `pub.read_release(reader, token, rid, exact=True)`.
Вызов `restore_state(bundle, release, prior, organization_id=oid, channel=channel)`
восстановит строки. Чтобы сразу проверить и изменения, используйте
`preview_patch(bundle, release, prior, items, organization_id=oid, channel=channel,
additions=new_keys, rules=rules, extra_check=extra_check)`. Предпросмотр доверяет
переданному снимку и не захватывает блокировок.

## Сохранение

Используйте выделенные подключения к одной БД PostgreSQL с `autocommit=True`
и закреплёнными серверными сессиями. Пул с переключением сессии между
транзакциями здесь не подходит. У редактора, читателя, рецензента и импортёра
свои подключения и маркеры. Для первой публикации задайте `base=None`,
`prior={}` и явно подтвердите все новые ключи.

```python
from andromeda_db2.extensions import Role, Writer, edit_channel, save_bindings
from andromeda_db2.sources import claim_files

with edit_channel(
    bundle, organization_id=oid, channel=channel,
    editor=Role(editor, et), reader=Role(reader, rd),
    expected_release_id=base, bindings=prior,
    rules=rules, extra_check=extra_check,
) as change:
    with claim_files(importer, it, oid, edition, adapter, files) as (run, evidence):
        if not evidence:
            # Верните сохранённый результат. Для восстановления см. ниже.
            raise RuntimeError("Inspect run.result and the saved checkpoint")
        items = bundle.read_delivery(
            files, evidence=evidence, decisions=decisions, layout=layout,
            partial=bool(prior), prior=prior or None,
        )
        writer = Writer(oid, run.writer(editor, et, "edit"), et,
                        run.writer(importer, it, "ingest"), it)
        written = change.write(writer, items, edition=edition, additions=new_keys)
        save_bindings(new_path, written, prior=prior)
        done = run.finish(editor, et, "succeeded", {"canonical_total": len(files)})
    result = change.publish(Role(reviewer, rt), release_key, valid_on=day,
                            policy_key=policy, policy_version=policy_version)
```

`files` содержит уже захваченные файлы, `decisions` задаёт основания по файлам.
Пример предполагает одно принятое наблюдение на файл. `day` имеет тип `date`.
См. [загрузку и права ролей](EXTENSIONS.md), [проект](PROJECT.ru.md)
и [правила](RULES.ru.md). Свой обработчик `extra_check(items)` можно передать
прямо из `validate.py`. Он получает копию всех строк, возвращает `None` и
вызывает `ContractError` при нарушении. Он должен работать без побочных эффектов,
учитывать как локальные `Ref`, так и сохранённые UUID. Проверки выполняются
до записи и по прочитанному выпуску до активации.

## Повтор и границы

* SDK удерживает блокировку активации пары «организация, канал» до выхода
  из контекста. При `busy` или `stale` перечитайте активный выпуск, возьмите
  соответствующую карту и заново оцените изменения.
* Запись, закрытие импорта, проверка и активация имеют отдельные фиксации.
  При сбое сначала проверьте результат импорта и ID активного выпуска.
  Не запускайте завершённый импорт повторно с изменёнными файлами.
  Если успешный импорт уже закрыт и базовый выпуск ещё активен, откройте
  новый контекст с исходными `base` и `prior`. Вызовите только `publish`
  с `checkpoint=load_bindings(new_path)` и свободным ключом выпуска.
  Сверьте результат с картой до переключения локального указателя.
  Незавершённые операции требуют отдельной сверки. Ошибка проверки может
  оставить записанные версии и неактивный выпуск.
* Этот путь предназначен для полного типизированного снимка корневой организации и согласованных совладельцев,
  одной строки на сущность на выбранную дату. Пропущенные строки остаются.
  Для изменения состава во времени, отзыва и совместных программ применяйте
  соответствующие операции публикации. SDK не обходит их ограничения.
* Во всех приложениях используйте один и тот же протокол и набор правил.
  Локальные правила не становятся ограничениями SQL для сторонних писателей.
  Полный снимок обрабатывается в памяти.
