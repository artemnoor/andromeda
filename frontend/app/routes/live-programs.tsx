import { useCallback, useEffect, useState } from "react";
import { Link, useLocation, useSearchParams, type ClientLoaderFunctionArgs, type ShouldRevalidateFunctionArgs } from "react-router";
import ProgramsRoute, { clientLoader as academicLoader } from "./programs";
import { useComparisonSelection } from "@/shared/browser-state/hooks";
import { useLive } from "@/features/cohorts/use-live";
import { catalog, firstPage, pageParams } from "@/features/cohorts/api";
import { AcademicGuard, CompareButton, details, Frame, Identity, State } from "@/features/cohorts/common";
import styles from "@/features/catalog/programs.module.css";
import ui from "@/features/cohorts/cohorts.module.css";

export { ErrorBoundary } from "./programs";

export function meta() {
  return [{ title: "Каталог программ · Андромеда" }];
}

function academic(params: URLSearchParams) {
  return params.get("scope") === "bmstu" || ["department", "direction", "shelf", "groupBy", "code"].some(k => params.has(k));
}

export function shouldRevalidate({ currentUrl, nextUrl, defaultShouldRevalidate }: ShouldRevalidateFunctionArgs) {
  // University searches are already read through useLive for each URL.
  if (!academic(currentUrl.searchParams) && !academic(nextUrl.searchParams)) return false;
  return defaultShouldRevalidate;
}

export async function clientLoader(args: ClientLoaderFunctionArgs) {
  if (academic(new URL(args.request.url).searchParams)) {
    return academicLoader(args);
  }
  return null;
}

export default function LivePrograms({ loaderData }: { loaderData: Awaited<ReturnType<typeof clientLoader>> }) {
  return loaderData ? <AcademicGuard><ProgramsRoute loaderData={loaderData}/></AcademicGuard> : <Cohorts/>;
}

function Cohorts() {
  const [params, setParams] = useSearchParams();
  const keys = useComparisonSelection();
  const load = useCallback((signal: AbortSignal) => catalog(params, signal), [params]);
  const data = useLive(load);
  // Router transitions may lag behind a keystroke. Keep the draft locally until
  // a pause in typing and discard it on reset, back or a new navigation.
  const { key, state } = useLocation();
  // A prior replacement can finish after the next keypress. Keep all of our
  // replacements on one editing session until navigation leaves this search.
  const location: string = state?.searchOrigin ?? key;
  const [draft, setDraft] = useState<{ location: string; value: string }>();
  const query = params.get("q") ?? "";
  const search = draft?.location === location ? draft.value : query;
  const pending = query !== search;
  useEffect(() => {
    if (!pending) return;
    const timeout = window.setTimeout(() => {
      const next = firstPage(params);
      if (search) next.set("q", search);
      else next.delete("q");
      setParams(next, { replace: true, preventScrollReset: true, state: { searchOrigin: location } });
    }, 180);
    return () => window.clearTimeout(timeout);
  }, [location, params, pending, search, setParams]);
  const page = pending ? undefined : data?.value;
  const after = params.get("after");
  const continuation = params.has("after") || params.has("expected_release_id");
  const history: string[] = state?.previousPages ?? [];
  const start = "?" + firstPage(params).toString();
  const set = (key: string, value: string) => {
    const next = firstPage(params);
    if (value) next.set(key, value);
    else next.delete(key);
    if (search) next.set("q", search);
    else next.delete("q");
    setParams(next, { replace: true, preventScrollReset: true, state: { searchOrigin: location } });
  };
  return <Frame>
    <h1 className={styles.heroTitle}>Каталог <em>программ</em></h1>
    <p className={styles.heroDescription}>В каждом наборе свой учебный план. Сравни программы и условия поступления по опубликованным источникам.</p>
    <div className={ui.filters}>
      <label>Поиск<input type="search" maxLength={100} placeholder="Название или код" value={search}
        onChange={event => setDraft({ location, value: event.target.value })}/></label>
      <label>Вуз<select value={params.get("organization") ?? ""} onChange={event => set("organization", event.target.value)}>
        <option value="">Все вузы</option>
        {!data?.value && params.has("organization") && <option value={params.get("organization")!}>{params.get("organization")}</option>}
        {data?.value?.facets.organizations.map(org => <option value={org.organization} key={org.organization}>{org.university}</option>)}
      </select></label>
      <label>Год набора<select value={params.get("year") ?? ""} onChange={event => set("year", event.target.value)}>
        <option value="">Все годы</option>
        {!data?.value && params.has("year") && <option>{params.get("year")}</option>}
        {data?.value?.facets.years.map(year => <option key={year}>{year}</option>)}
      </select></label>
      <Link className={ui.button} to="/programs">Сбросить</Link>
    </div>
    {page ? <>
      <div className={ui.row}><p role="status">На этой странице · {page.items.length}</p>
        <small>Выпуск <code>{page.release_id}</code></small></div>
      {!page.items.length && <p>Совпадений нет. Измени запрос или выбери другой год.</p>}
      <div className={styles.grid}>
        {page.items.map(item => <article key={item.id} className={styles.programCard} data-cohort={item.id}>
          <div className={styles.cardTop}>
            <span className={styles.programCode}>{item.code}</span>
            <CompareButton item={item}/>
          </div>
          <div className={styles.programSummary}>
            <Identity item={item}/>
            <Link className={styles.detailsButton} to={details(item.id)} state={{ from: params.toString() }}>Подробнее</Link>
          </div>
        </article>)}
      </div>
      {(continuation || page.next_after) && <nav aria-label="Страницы каталога" className={ui.row}>
        {continuation && <Link className={ui.button} to={start}>К началу списка</Link>}
        {history.length > 0 && <Link className={ui.button}
          to={"?" + pageParams(params, history[history.length - 1]!, page.release_id)}
          state={{ previousPages: history.slice(0, -1) }}>Предыдущая страница</Link>}
        {page.next_after && <Link className={ui.button}
          to={"?" + pageParams(params, page.next_after, page.release_id)}
          state={{ previousPages: after ? [...history, after] : [] }}>Следующая страница</Link>}
      </nav>}
    </> : !pending && data?.error && continuation ? <div role="alert" className={ui.section}>
      <p>Не удалось продолжить список в том же выпуске. Начни с первой страницы, чтобы проверить актуальные данные.</p>
      <Link className={ui.button} to={start}>К началу списка</Link>
    </div> : <State error={pending ? undefined : data?.error}/>}
    {keys.length > 0 && <aside className="ux-dock"><Link to="/compare">К сравнению · {keys.length}/3 →</Link></aside>}
  </Frame>;
}
