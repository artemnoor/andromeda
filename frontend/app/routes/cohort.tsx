import { useCallback } from "react";
import { Link, useLocation, useParams } from "react-router";
import { card } from "@/features/cohorts/api";
import { Admission, CheckedView, CompareButton, Coverage, Evidence, Frame, State } from "@/features/cohorts/common";
import { Choice, Subjects } from "@/features/cohorts/plan";
import { useLiveView } from "@/features/cohorts/use-live";
import styles from "@/features/catalog/programs.module.css";
import ui from "@/features/cohorts/cohorts.module.css";

export default function Cohort() {
  const { id } = useParams();
  const location = useLocation();
  const load = useCallback((signal: AbortSignal) => card(id ?? "", signal), [id]);
  const result = useLiveView(load);
  const item = result?.response.value;
  if (!item) return <Frame><State error={result?.response.error}/></Frame>;
  return <Frame><CheckedView checking={!!result?.checking}>
    <Link className={ui.button} to={"/programs?" + (location.state?.from ?? "")}>← К результатам</Link>
    <div className={ui.row}>
      <p className={ui.label}>{item.university} · {item.cohort == null ? "Год не указан" : "Набор " + item.cohort}</p>
      <CompareButton item={item}/>
    </div>
    <h1 className={styles.sectionTitle}>{item.name}</h1>
    <p className={ui.label}>{[item.code, item.direction, item.campus ?? "Кампус не подтверждён"].filter(Boolean).join(" · ")}</p>
    <Coverage item={item}/>
    <Evidence item={item}/>
    <Admission item={item}/>
    {item.plan ? <div key={item.id + item.release_id}>
      <Choice item={item} plan={item.plan} invalidate={result.invalidate}/>
      <Subjects plan={item.plan}/>
    </div> : <p>{item.coverage === "outline" ? "Опубликована только схема." : "Полный учебный план не подтверждён."}</p>}
    <Link className={ui.button} to={"/editor?id=" + encodeURIComponent(item.id)}>Редактирование и история</Link>
  </CheckedView></Frame>;
}
