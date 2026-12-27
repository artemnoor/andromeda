import { useCallback, useState } from "react";
import { evaluate, evaluateHistory, type Card, type Choices, type Evaluation } from "./api";
import { Citation } from "./common";
import { useLive } from "./use-live";
import ui from "./cohorts.module.css";

type Plan = NonNullable<Card["plan"]>;
const roles: Record<string, string> = {
  system_analyst: "Системный аналитик", programmer: "Программист", chemical_lab: "Лаборант химического анализа в металлургии",
};
const reviews: Record<string, string> = {
  independent_document_sample: "Документ сверен независимо по выборке",
  independent_document_sample_with_scope_correction: "Область применения уточнена при независимой сверке",
};
const labels: Record<string, string> = {
  unknown: "нет сведений", missing: "не указано", not_applicable: "не применяется",
  hours: "Часы", credits: "Зачётные единицы", ZET: "з.е.", academic_hour: "ак. ч.",
  academic: "ак. ч.", academic_hours: "ак. ч.", clock_hour: "астр. ч.", unverified: "не подтверждено",
  source: "ед. по документу", unavailable: "сведения недоступны",
  lecture_source_units: "Лекции", lab_source_units: "Лабораторные", practice_source_units: "Практические",
};

const scopeLabels = new Map([
  ["mandatory", "обязательная часть"],
  ["plan_required", "обязательно по плану"],
  ["choice", "по выбору"],
  ["optional", "факультатив"],
  ["unknown", "обязательность не указана"],
]);

export function subjectLabel(element: Plan["elements"][number]) {
  const scope = scopeLabels.get(element.scope) ?? "обязательность не указана";
  return element.title + " · " + scope + (element.group_key ? " · группа выбора " + element.group_key : "");
}

export function Subjects({ plan }: { plan: Plan }) {
  const [query, setQuery] = useState("");
  const [semester, setSemester] = useState("");
  const semesters = [...new Set(plan.elements.flatMap(e => e.terms.map(t => t.semester)))].sort((a,b) => a - b);
  const elements = plan.elements.filter(e =>
    e.title.toLowerCase().includes(query.trim().toLowerCase()) && (!semester || e.terms.some(t => String(t.semester) === semester)));
  return <section className={ui.section}>
    <h2>Учебный план</h2>
    <div className={ui.filters}>
      <label>Найти предмет<input type="search" value={query} onChange={event => setQuery(event.target.value)} /></label>
      <label>Семестр<select value={semester} onChange={event => setSemester(event.target.value)}>
        <option value="">Все семестры</option>
        {semester && !semesters.includes(Number(semester)) &&
          <option value={semester} disabled>{semester} · семестр недоступен</option>}
        {semesters.map(number => <option key={number}>{number}</option>)}
      </select></label>
    </div>
    <p role="status">Позиций в плане · {elements.length}</p>
    {elements.map(e => <details key={e.locator}>
      <summary>{subjectLabel(e)} <small>{e.locator}</small></summary>
      {!e.terms.length && <p>Распределение по семестрам не указано.</p>}
      {e.terms.filter(t => !semester || String(t.semester) === semester).map((term, i) =>
        <div key={i} className={ui.term}>
          <strong>{term.semester} семестр</strong>
          <span>Контроль · {term.controls.join(", ") || labels[term.control_state] || "нет сведений"}</span>
          {term.quantities.map((q, index) => <span key={index}>{labels[q.measure] ?? q.measure} · {q.value == null
            ? labels[q.state] ?? q.state : q.value + " " + (labels[q.unit] ?? q.unit)}</span>)}
        </div>)}
    </details>)}
  </section>;
}

const states: Record<string, string> = {
  program_opportunities: "Возможности программы без индивидуального выбора",
  locally_compatible: "Внутри групп требования выполнены",
  unknown: "Для оценки совместимости не хватает данных",
  incompatible: "Выбор несовместим",
  invalid: "Некорректный выбор",
  invalid_scope: "Выбор относится к другой редакции",
};

function groundLabel({ extent, state, applicability }: Evaluation["career"][number]["grounds"][number]) {
  const applies = applicability === "independent" || applicability === "selected_local";
  // A conditional state describes applicability. It does not change the
  // direction of the evidence recorded for the discipline.
  if (extent === "contradiction" || state === "contradiction") {
    return applies && state === "contradiction" ? "Противоречие" : "Противоречие · применимость не подтверждена";
  }
  if (extent === "partial") {
    if (state === "reasoned" && applies) return "Частичное соответствие";
    if (state === "conditional" && (applicability === "undetermined" || applicability === "selected_unverified")) {
      return "Условная связь";
    }
  }
  return "Связь не подтверждена";
}

export function Careers({ career }: { career: Evaluation["career"] }) {
  const shown = career.filter(item => item.grounds.length > 0);
  const missing = career.filter(item => !item.grounds.length);
  return <section className={ui.section}>
    <h2>Карьерные связи</h2>
    <p>Здесь сопоставлены учебные материалы и отдельные задачи профессии. По ним нельзя судить об освоении навыка или гарантировать трудоустройство.</p>
    {!shown.length && <p>Для этого варианта нет подтверждённых оснований.</p>}
    {shown.map(({ requirement: r, grounds }, index) => <article key={index}>
      <h3>{roles[r.role_key] ?? r.role_key} · {r.function_code}</h3>
      <p>{r.statement}</p>
      <small>Редакция {r.document_edition} · решение №{r.sequence}</small>
      <Citation id={r.source_key} url={r.origin} locator={r.locator} sha256={r.sha256}/>
      {grounds.map((g, i) => <div key={i} className={ui.evidence} data-ground={g.plan_locator}>
        <strong>{groundLabel(g)} · {g.plan_locator}</strong>
        <p>{g.outcome}</p>
        <p>{reviews[g.review] ?? g.review}</p>
        <small>Редакция {g.document_edition} · решение №{g.sequence}</small>
        <Citation id={g.source_key} url={g.origin} locator={g.evidence_locator} sha256={g.sha256}/>
        {g.corroboration_origin && g.corroboration_locator && g.corroboration_sha256 &&
          <Citation id="Дополнительное подтверждение" url={g.corroboration_origin}
            locator={g.corroboration_locator} sha256={g.corroboration_sha256}/>}
      </div>)}
    </article>)}
    {missing.length > 0 && <details>
      <summary>Задачи без подтверждённых оснований · {missing.length}</summary>
      {missing.map(({ requirement: r }, index) => <div key={index}>
        <p>{roles[r.role_key] ?? r.role_key} · {r.function_code} · {r.statement}</p>
        <Citation id={r.source_key} url={r.origin} locator={r.locator} sha256={r.sha256}/>
      </div>)}
    </details>}
  </section>;
}

type ChoiceSource = { item: Card; historical?: string | undefined; invalidate: () => void };

function Applied({ item, choices, historical, invalidate }: ChoiceSource & { choices: Choices }) {
  const request = useCallback((signal: AbortSignal) =>
    historical === undefined ? evaluate(item, choices, signal)
      : evaluateHistory(item, historical, choices, signal), [item, choices, historical]);
  const result = useLive(request, historical === undefined, invalidate);
  if (!result?.value) return result?.error ? <p role="alert">{result.error}</p> : <p role="status">Проверяем выбор…</p>;
  const evaluation = result.value;
  return <>
    <p role="status">{states[evaluation.status] ?? "Статус выбора неизвестен"}. {evaluation.global_compatibility === "known_conflict"
      ? "Между группами действует запрет." : "Совместимость между группами не подтверждена."}</p>
    <Careers career={evaluation.career}/>
  </>;
}

export function Choice({ item, plan, historical, invalidate }: ChoiceSource & { plan: Plan }) {
  const [selection, setSelection] = useState<Choices>({});
  const options = new Map(plan.elements.map(e => [e.locator, e]));
  if (!plan.choice_groups.length) return <Careers career={plan.career}/>;
  return <section className={ui.section}>
    <h2>Дисциплины по выбору</h2>
    <p>Отметь варианты, чтобы проверить совместимость и связь с профессиональными задачами.</p>
    {plan.choice_groups.map(group => <fieldset key={group.key}>
      <legend>{group.name || group.key} · {group.maximum == null || group.minimum == null
        ? "число вариантов неизвестно" : group.maximum === group.minimum ? "выбери " + group.maximum
        : "от " + group.minimum + " до " + group.maximum}</legend>
      {group.source_locator && <small>Источник · {group.source_locator}</small>}
      {group.options.map(locator => <label className={ui.check} key={locator}>
        <input type="checkbox" checked={selection[group.key]?.includes(locator) ?? false}
          onChange={event => {
            const previous = selection[group.key] ?? [];
            const next = event.target.checked ? [...previous, locator] : previous.filter(id => id !== locator);
            const updated = { ...selection, [group.key]: next };
            if (!next.length) delete updated[group.key];
            if (Object.keys(updated).length) setSelection(updated);
            else invalidate();
          }}/>
        <span>{options.get(locator)?.title} <small>{locator}</small></span>
      </label>)}
    </fieldset>)}
    <button className={ui.button} onClick={invalidate}>Сбросить выбор</button>
    {Object.keys(selection).length ? <Applied item={item} choices={selection} historical={historical} invalidate={invalidate}/> :
      <><p>{states.program_opportunities}</p><Careers career={plan.career}/></>}
  </section>;
}
