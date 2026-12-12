import { comparisonSelection, useComparisonSelection } from "@/shared/browser-state/hooks";
import { loadCatalog } from "@/shared/api/client";
import { useEffect, useRef, useState } from "react";
import { Link, useLocation } from "react-router";
import { getComparisonSnapshot, MAX_COMPARE_PROGRAMS, subscribe } from "@/shared/browser-state/storage";
import styles from "./comparison-limit-notice.module.css";
import { trackEvent } from "@/shared/analytics/analytics";

const limitEvent = "andromeda:comparison-limit";

type Request = { key?: string | undefined; apply?: ((keys: readonly string[]) => string) | undefined };
export function showComparisonLimitNotice(key?: string, apply?: Request["apply"]) {
  trackEvent("comparison_limit_reached");
  window.dispatchEvent(new CustomEvent<Request>(limitEvent,{detail:{key,apply}}));
}

export function ComparisonLimitNotice() {
  const keys = useComparisonSelection();
  const firstOption = useRef<HTMLButtonElement>(null);
  const { pathname } = useLocation();
  const [request,setRequest] = useState<Request>({});
  const [labels,setLabels] = useState<Record<string,string>>({});
  const [failed,setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);

  useEffect(() => {
    let timer: ReturnType<typeof setTimeout> | undefined;
    let sequence = 0;
    const dismiss = () => {
      clearTimeout(timer);
      setAttempt(0);
    };
    const show = (event: Event) => {
      const next = (event as CustomEvent<Request>).detail;
      setRequest(next ?? {});
      setFailed(false);
      clearTimeout(timer);
      setAttempt(++sequence);
      if (!next?.key) timer = setTimeout(dismiss, 7000);
    };
    const unsubscribe = subscribe(() => {
      if (getComparisonSnapshot().length < MAX_COMPARE_PROGRAMS) dismiss();
    });
    window.addEventListener(limitEvent, show);
    return () => {
      clearTimeout(timer);
      unsubscribe();
      window.removeEventListener(limitEvent, show);
    };
  }, []);

  useEffect(()=>{
    if (!attempt || !request.key) return;
    const controller = new AbortController();
    void loadCatalog(controller.signal).then(({programs})=>{
      if (!controller.signal.aborted) setLabels(Object.fromEntries(programs.items.flatMap(item=>[item.external_key,item.code].map(id=>[id,item.code+" · "+item.name]))));
    }).catch(()=>{ /* The program keys are usable offline. */ });
    const close = (e: KeyboardEvent)=>{if(e.key==="Escape") setAttempt(0);};
    const trigger = document.activeElement;
    firstOption.current?.focus({preventScroll:true});
    window.addEventListener("keydown",close);
    return ()=>{
      controller.abort();
      window.removeEventListener("keydown",close);
      if (trigger instanceof HTMLElement && document.activeElement===document.body) trigger.focus({preventScroll:true});
    };
  },[request,attempt]);

  const [activePath,setActivePath] = useState(pathname);
  if (activePath!==pathname) {
    setActivePath(pathname);
    setAttempt(0);
  }

  function replace(id: string) {
    const next = request.key;
    if (!next || keys.includes(next)) return setAttempt(0);
    const status = (request.apply ?? comparisonSelection.set)(keys.map(key=>key===id ? next : key));
    if (status==="unavailable") setFailed(true);
    else setAttempt(0);
  }

  return <div className={styles.region} role="status" aria-live="polite" aria-atomic="true">
    {attempt > 0 ? <div key={attempt} className={styles.notice} data-replacing={Boolean(request.key)}>
      <div className={styles.copy}>
        <strong>Уже добавлено максимум программ — {MAX_COMPARE_PROGRAMS}</strong>
        {request.key ? <>
          <span>Какую программу заменить?</span>
          {keys.map((key,index) => <button ref={index===0 ? firstOption : null} className="ux-replace" type="button" key={key} onClick={()=>replace(key)} title={labels[key]}>{labels[key] || key}</button>)}
          {failed && <span>Браузер не сохранил выбор.</span>}
        </> : <><span>Уберите одну из выбранных, чтобы добавить другую.</span><i className="ux-time" aria-hidden /></>}
        <Link viewTransition to="/compare" onClick={() => setAttempt(0)}>Открыть сравнение</Link>
      </div>
      <button type="button" className={styles.close} aria-label="Закрыть уведомление" onClick={() => setAttempt(0)}>×</button>
    </div> : null}
  </div>;
}
