import { useCallback, useEffect, useState } from "react";
import { Link, useLocation, useNavigation, useSearchParams, type ClientLoaderFunctionArgs, type ShouldRevalidateFunctionArgs } from "react-router";
import ProgramsRoute, { clientLoader as academicLoader } from "./programs";
import { academicCatalog } from "@/features/catalog/academic-catalog";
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
  // A router replacement can commit after another change. Merge edits in the
  // same local draft until the URL catches up. Reset, pagination, and new
  // navigations receive their own location key.
  const { key, state } = useLocation();
  const location: string = state?.searchOrigin ?? key;
  const query = params.get("q") ?? "";
  const currentOrg = params.get("organization") ?? "";
  const currentYear = params.get("year") ?? "";
  type Filter = "q" | "organization" | "year";
  type Draft = Record<Filter, string> & { location: string; typing: boolean };
  const [draft, setDraft] = useState<Draft>();
  const edit = (field: Filter, value: string) => {
    setDraft(previous => ({
      ...(previous?.location === location
        ? previous
        : { location, q: query, organization: currentOrg, year: currentYear }),
      [field]: value,
      typing: field === "q",
    }));
  };

  const active = draft?.location === location ? draft : undefined;
  const search = active?.q ?? query;
  const organization = active?.organization ?? currentOrg;
  const requestedYear = active?.year ?? currentYear;
  const pending = query !== search || currentOrg !== organization || currentYear !== requestedYear;
  const typing = active?.typing;
  const { state: navigation } = useNavigation();
  useEffect(() => {
    // A loader can keep the old catalogue mounted. Its delayed URL update
    // must not cancel an in-progress navigation to another release or page.
    if (!pending || navigation !== "idle") return;
    const commit = () => {
      const next = firstPage(params);
      for (const [name, value] of Object.entries({ q: search, organization, year: requestedYear })) {
        if (value) next.set(name, value);
        else next.delete(name);
      }
      setParams(next, { replace: true, preventScrollReset: true, state: { searchOrigin: location } });
    };
    if (!typing) {
      commit();
      return;
    }
    const timeout = window.setTimeout(commit, 180);
    return () => window.clearTimeout(timeout);
  }, [location, navigation, organization, params, pending, requestedYear, search, setParams, typing]);
  const page = pending ? undefined : data?.value;
  // Match the numeric filter sent by catalog() even for a padded bookmark.
  const numericYear = Number(requestedYear);
  const year = requestedYear && Number.isSafeInteger(numericYear) ? String(numericYear) : requestedYear;
  const facets = data?.value?.facets;
  // A bookmarked filter may disappear on withdrawal. Keep the requested value
  // visible until the user resets it, without exposing a withdrawn title.
  const absentOrg = organization && !facets?.organizations.some(o => o.organization === organization);
  const absentYear = year && !facets?.years.some(y => String(y) === year);
  const after = params.get("after");
  const continuation = params.has("after") || params.has("expected_release_id");
  const history: string[] = state?.previousPages ?? [];
  const start = "?" + firstPage(params).toString();
  return <Frame>
    <h1 className={styles.heroTitle}>Каталог <em>программ</em></h1>
    <p className={styles.heroDescription}>В каждом наборе свой учебный план. Сравни программы и условия поступления по опубликованным источникам.</p>
    <div className={ui.filters}>
      <label>Поиск<input type="search" maxLength={100} placeholder="Название или код" value={search}
        onChange={event => edit("q", event.target.value)}/></label>
      <label>Вуз<select value={organization} onChange={event => edit("organization", event.target.value)}>
        <option value="">Все вузы</option>
        {absentOrg && <option value={organization} disabled>{organization}{facets ? " · вуз недоступен" : ""}</option>}
        {facets?.organizations.map(org => <option value={org.organization} key={org.organization}>{org.university}</option>)}
      </select></label>
      <label>Год набора<select value={year} onChange={event => edit("year", event.target.value)}>
        <option value="">Все годы</option>
        {absentYear && <option value={year} disabled>{year}{facets ? " · набор недоступен" : ""}</option>}
        {facets?.years.map(year => <option key={year}>{year}</option>)}
      </select></label>
      <Link className={ui.button} to="/programs">Сбросить</Link>
    </div>
    {search.trim() && <Link className={ui.academicSearch} to={academicCatalog(new URLSearchParams({ q: search }).toString())}>
      Искать в каталоге МГТУ
    </Link>}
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
