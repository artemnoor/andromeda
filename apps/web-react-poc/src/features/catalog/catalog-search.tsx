import { useRef } from "react";
import type { CatalogGrouping } from "./catalog-grouping";
import styles from "./catalog-search.module.css";

type Filters = { q: string; direction: string; department: string };
type Option = { value: string; label: string };
export type CatalogView = CatalogGrouping | "" | "recent" | "favorites";

function CloseIcon() {
  return <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" aria-hidden="true" focusable="false"><path d="M6 6l12 12M18 6 6 18" /></svg>;
}

export function CatalogSearch({ options, filters, views, view, onChange, onViewChange, onReset }: {
  options: { directions: readonly Option[]; departments: readonly Option[] };
  filters: Filters;
  views: readonly (Option & { value: CatalogView })[];
  view: CatalogView;
  onChange: (updates: Partial<Filters>) => void;
  onViewChange: (view: CatalogView) => void;
  onReset: () => void;
}) {
  const input = useRef<HTMLInputElement>(null);
  const fields = [
    { key: "direction", label: "Направление", empty: "Все направления", options: options.directions },
    { key: "department", label: "Кафедра", empty: "Все кафедры", options: options.departments },
  ] as const;
  const applied = fields.filter(({ key }) => filters[key]);

  return (
    <form className={styles.panel} role="search" aria-label="Поиск программ" onSubmit={(event) => {
      event.preventDefault();
      onChange({ q: filters.q.trim() });
    }}>
      <div className={styles.field}>
        <div className={styles.query}>
          <input ref={input} id="program-search" type="search" name="q" maxLength={160} placeholder="Поиск программы" aria-label="Поиск по каталогу" value={filters.q} onChange={(event) => onChange({ q: event.currentTarget.value })} />
          <button type="button" className={styles.clear} aria-label="Очистить запрос" onMouseDown={(event) => event.preventDefault()} onClick={() => {
            onChange({ q: "" });
            input.current?.focus();
          }}><CloseIcon /></button>
        </div>
        <button type="submit" className={styles.submit} onMouseDown={(event) => event.preventDefault()}><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" aria-hidden="true" focusable="false"><path d="M4.5 10a5.5 5.5 0 1 1 11 0 5.5 5.5 0 0 1-11 0ZM14 14l6 6" /></svg> Найти</button>
      </div>
      <div className={styles.filters} role="group" aria-label="Фильтры каталога">
        <select className={styles.filter} name="view" aria-label="Вид каталога" data-view-filter="" value={view} onChange={(event) => {
          const selected = views.find(({ value }) => value === event.currentTarget.value);
          if (selected) onViewChange(selected.value);
        }}>
          {views.map(({ value, label }) => <option key={value} value={value}>{label}</option>)}
        </select>
        {fields.map(({ key, label, empty, options: items }) => (
          <select key={key} className={styles.filter} name={key} id={`${key}-filter`} aria-label={label} value={filters[key]} onChange={(event) => onChange({ [key]: event.currentTarget.value })}>
            <option value="">{empty}</option>
            {items.map(({ value, label }) => <option key={value} value={value}>{label}</option>)}
          </select>
        ))}
      </div>
      <div className={styles.selection} hidden={applied.length === 0 && !filters.q}>
        <ul aria-label="Применённые фильтры">
          {filters.q && <li><button type="button" className={styles.chip} aria-label="Убрать поисковый запрос" onClick={()=>onChange({ q: "" })}><span>{filters.q}</span><CloseIcon /></button></li>}
          {applied.map(({ key, label, options: items }) => {
            const text = items.find(({ value }) => value === filters[key])?.label ?? filters[key];
            return (
              <li key={key}>
                <button type="button" className={styles.chip} aria-label={`Убрать фильтр «${label}: ${text}»`} onClick={(event) => {
                  const field = event.currentTarget.form?.elements.namedItem(key);
                  if (field instanceof HTMLElement) field.focus();
                  onChange({ [key]: "" });
                }}><span><small>{label}:</small> <span>{text}</span></span><CloseIcon /></button>
              </li>
            );
          })}
        </ul>
        <button type="button" className={styles.reset} onClick={onReset}>Сбросить фильтры</button>
      </div>
    </form>
  );
}
