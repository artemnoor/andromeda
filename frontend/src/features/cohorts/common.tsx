import { getActiveRelease } from "@/shared/api/client";
import { EntranceExams } from "./entrance-exams";
import { useLiveView } from "./use-live";
import { Link } from "react-router";
import { useState, type ReactNode } from "react";
import { AndromedaHeader } from "@/widgets/andromeda-navigation/andromeda-header";
import { comparisonSelection, useIsCompared } from "@/shared/browser-state/hooks";
import { getComparisonSnapshot, MAX_COMPARE_PROGRAMS } from "@/shared/browser-state/storage";
import { ComparisonMorph } from "@/shared/ui/comparison-morph";
import { publicSourceUrl } from "@/shared/links/public-source-url";
import type { Summary } from "./api";
import styles from "@/features/catalog/programs.module.css";
import ui from "./cohorts.module.css";

export const prefix = "cohort:";
export const details = (id: string) => "/programs/cohort/" + encodeURIComponent(id);

export function Frame({ children }: { children: ReactNode }) {
  return <div className={styles.page}><AndromedaHeader /><main className={styles.main}>
    <nav className={ui.nav} aria-label="Программы">
      <Link to="/programs">Все вузы</Link>
      <Link to="/programs?scope=bmstu">Кафедры МГТУ</Link>
      <Link to="/compare">Сравнение</Link>
      <Link to="/editor">Редактор</Link>
    </nav>
    {children}
  </main></div>;
}

export function State({ error }: { error: string | undefined }) {
  return error ? <div role="alert" className={ui.section}><p>{error}</p>
    <button className={ui.button} onClick={() => window.location.reload()}>Обновить</button>
  </div> : <p role="status">Загружаем данные…</p>;
}

/** Keep input state while a fresh response is pending. */
export function CheckedView({ checking, children }: { checking: boolean; children: ReactNode }) {
  return <>
    {checking && <p role="status">Проверяем актуальность данных…</p>}
    <div hidden={checking} style={{ display: checking ? "none" : "contents" }}>{children}</div>
  </>;
}

/** An open BMSTU view must recheck the separate v1 release too. */
export function AcademicGuard({ children }: { children: ReactNode }) {
  const snapshot = useLiveView(getActiveRelease, false);
  if (!snapshot?.response.value) return <Frame><State error={snapshot?.response.error}/></Frame>;
  return <CheckedView checking={!!snapshot.checking}>{children}</CheckedView>;
}

export function CompareButton({ item }: { item: Summary }) {
  const key = prefix + item.id;
  const selected = useIsCompared(key);
  const [failed, setFailed] = useState(false);
  return <div>
    <ComparisonMorph programKey={key} selected={selected} onToggle={() => {
      if (!selected && getComparisonSnapshot().length >= MAX_COMPARE_PROGRAMS) return false;
      const ok = comparisonSelection.toggle(key, !selected) === "available";
      setFailed(!ok);
      return ok;
    }}/>
    {failed && <p role="alert">Браузер не смог сохранить выбор.</p>}
  </div>;
}

export function Coverage({ item }: { item: Summary }) {
  const labels = {
    catalog: "Каталожная запись · полный план не подтверждён",
    outline: "Опубликована схема · состав плана не подтверждён",
    excerpt: "Проверенная выдержка · показана только часть учебного плана",
    parsed: "Обработан опубликованный план · отдельные сведения могут отсутствовать",
  };
  const route = item.route;
  const modes = {
    campus: "в кампусе",
    online: "онлайн",
    distance_technologies: "с применением дистанционных технологий",
    hybrid: "смешанный формат",
    other: "иной формат",
  };
  return <>
    <small>{labels[item.coverage]}</small>
    {route && <p className={styles.programFacts} data-admission-route={route.program}>
      {item.coverage === "catalog" ? "Условия приёма" : "Обучение"} {route.scope === "direction" ? "по направлению" : "по программе"} «{route.name}» ({route.code})
      {" · "}{route.study_form === "other" ? "иная" : route.study_form} форма
      {route.delivery_mode && " · " + modes[route.delivery_mode]}
      {route.duration_months != null && " · " + route.duration_months + " мес."}
    </p>}
  </>;
}

export function Identity({ item }: { item: Summary }) {
  return <>
    <p className={ui.label}>{item.university} · {item.cohort == null ? "Год не указан" : "Набор " + item.cohort}</p>
    <h2 className={styles.programTitle}><Link to={details(item.id)}>{item.name}</Link></h2>
    <Coverage item={item}/>
    <p className={styles.programFacts}>{[item.code, item.direction, item.campus ?? "Кампус не подтверждён"].filter(Boolean).join(" · ")}</p>
  </>;
}

export function Citation({ url, sha256, locator, id }: Pick<Summary["source"], "url" | "sha256" | "locator" | "id">) {
  const href = publicSourceUrl(url);
  return <span className={ui.citation}>{href ? <a href={href} target="_blank" rel="noopener noreferrer">{id}</a> : id}
    {" · "}{locator} <code title="SHA-256">{sha256}</code></span>;
}

export function Evidence({ item }: { item: Summary }) {
  return <div className={ui.evidence}>
    {item.editorial && <aside aria-label="Редакционное уточнение"><strong>Уточнение редактора</strong>
      <p>{item.editorial.note}</p>
      <small>Решение {item.editorial.decision_id}</small>
    </aside>}
    <Citation {...item.source} locator={item.editorial?.locator ?? item.source.locator}/>
    <small>Снимок источника <time dateTime={item.source.observed_at}>{new Date(item.source.observed_at).toLocaleDateString("ru-RU", { timeZone: "UTC" })} UTC</time></small>
    <small>Выпуск <code data-release={item.release_id}>{item.release_id}</code></small>
    {item.review_decision_id && <details>
      <summary>Версии и решение о проверке</summary>
      <p>Направление · <code>{item.direction_version_id}</code></p>
      <p>Программа · <code>{item.program_version_id}</code></p>
      {item.implementation_version_id && <p>Реализация программы · <code>{item.implementation_version_id}</code></p>}
      {item.curriculum_release && <p>Выпуск плана · <code>{item.curriculum_release}</code></p>}
      <p>Решение о проверке · <code>{item.review_decision_id}</code></p>
    </details>}
  </div>;
}

export function Admission({ item }: { item: Summary }) {
  return <section className={ui.section}>
    <h2>Условия поступления</h2>
    {!item.admission.length && <p>В этом выпуске нет подтверждённых условий поступления.</p>}
    {item.admission.map((entry, index) => <div data-admission={index} key={item.release_id + ":" + entry.source.sha256 + ":" + index}>
      <p><strong>{entry.year}</strong> · {entry.statement}</p>
      <Citation {...entry.source}/>
      <EntranceExams entry={entry}/>
    </div>)}
  </section>;
}
