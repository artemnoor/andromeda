import { useCallback } from "react";
import { Link, useSearchParams } from "react-router";
import Compare from "./compare";
import { useComparisonSelection, comparisonSelection } from "@/shared/browser-state/hooks";
import { compare } from "@/features/cohorts/api";
import { AcademicGuard, Admission, Evidence, Frame, Identity, prefix, State } from "@/features/cohorts/common";
import { subjectLabel } from "@/features/cohorts/plan";
import { useLive } from "@/features/cohorts/use-live";
import styles from "@/features/catalog/programs.module.css";
import ui from "@/features/cohorts/cohorts.module.css";

export default function LiveCompare() {
  const keys = useComparisonSelection();
  const [params] = useSearchParams();
  if (params.has("shared") || params.has("program") || (keys.length && !keys.some(k => k.startsWith(prefix)))) return <AcademicGuard><Compare/></AcademicGuard>;
  return <Frame>
    <h1 className={styles.sectionTitle}>Сравнение программ</h1>
    <p>Год набора относится к учебному плану. Годы приёмных кампаний указаны отдельно.</p>
    <Link className={ui.button} to="/programs">Выбрать программы →</Link>
    {keys.length > 0 && <>
      {keys.every(k => k.startsWith(prefix)) ? <Columns keys={keys}/> :
        <p role="alert">Выбраны карточки из разных каталогов. Для прямого сравнения выбери программы в одном каталоге.</p>}
      <button className={ui.button} onClick={() => comparisonSelection.set([])}>Очистить сравнение</button>
    </>}
  </Frame>;
}

function Columns({ keys }: { keys: readonly string[] }) {
  const load = useCallback((signal: AbortSignal) => compare(keys.map(k => k.slice(prefix.length)), signal), [keys]);
  const data = useLive(load);
  if (!data?.value) return <State error={data?.error}/>;
  return <div className={ui.columns}>
    {data.value.map(item => <article key={item.id} className={ui.section}>
      <Identity item={item}/>
      <button className={ui.button} onClick={() => comparisonSelection.toggle(prefix + item.id, false)}>Убрать из сравнения</button>
      <Admission item={item}/>
      <h2>Учебный план</h2>
      {item.plan ? <>
        <p>Позиций · {item.plan.elements.length} · Групп выбора · {item.plan.choice_groups.length}</p>
        <details><summary>Посмотреть состав</summary>
          <ul>{item.plan.elements.map(e => <li key={e.locator}>{subjectLabel(e)}</li>)}</ul>
        </details>
      </> : <p>{item.coverage === "outline" ? "Только схема" : "План не подтверждён"}</p>}
      <Evidence item={item}/>
    </article>)}
  </div>;
}
