import { useDeferredValue, useEffect, useMemo, useState } from "react";
import { academicParams } from "@/features/catalog/academic-catalog";
import { trackEvent } from "@/shared/analytics/analytics";
import { Link, useRevalidator, useRouteError, useSearchParams } from "react-router";
import type { ShouldRevalidateFunctionArgs } from "react-router";
import type { ClientLoaderFunctionArgs, LoaderFunctionArgs } from "react-router";
import { AndromedaHeader } from "@/widgets/andromeda-navigation/andromeda-header";
import { AcademicReleaseMismatchError, loadCatalog } from "@/shared/api/client";
import { buildCatalogSearchIndex, filterPrograms, getCatalogOptions, normalizeCatalogProgram, russianPlural } from "@/features/catalog/model";
import { groupCatalogPrograms, type CatalogGrouping } from "@/features/catalog/catalog-grouping";
import { ProgramList } from "@/features/catalog/program-list";
import { CatalogSearch, type CatalogView } from "@/features/catalog/catalog-search";
import styles from "@/features/catalog/programs.module.css";
import feedbackStyles from "@/features/catalog/feedback.module.css";
import { pageMeta } from "@/shared/seo";
import { CompareDock, recentPrograms } from "@/features/catalog/library";
import { useLocation } from "react-router";
import { hasTestResult } from "@/features/prof-test/session";
import { useFavorites, useHydrated } from "@/shared/browser-state/hooks";

async function catalogData(request: Request) {
  const snapshot = await loadCatalog(request.signal);
  const directions = new Map(snapshot.directions.items.map((item) => [item.external_key, item]));
  const departments = new Map(snapshot.departments.items.map((item) => [item.external_key, item]));
  const programs = snapshot.programs.items
    .map((program) => normalizeCatalogProgram(program, directions, departments));
  return {
    programs,
    release: snapshot.release,
  };
}

// Build-time HTML includes real catalog content; browser loads still refresh the active release.
export async function loader({ request }: LoaderFunctionArgs) {
  return catalogData(request);
}

export async function clientLoader({ request }: ClientLoaderFunctionArgs) {
  return catalogData(request);
}
clientLoader.hydrate = true as const;

const catalogFilterParameters = new Set(["q", "code", "direction", "department", "groupBy", "group", "shelf"]);
const catalogViews: readonly { value: CatalogView; label: string }[] = [
  { value: "direction", label: "По направлениям подготовки" },
  { value: "", label: "Все программы" },
  { value: "department", label: "По кафедрам" },
];

/** Search/filter URL changes are applied to the already loaded catalog snapshot. */
export function shouldRevalidate({
  currentUrl,
  nextUrl,
  formMethod,
  defaultShouldRevalidate,
}: ShouldRevalidateFunctionArgs): boolean {
  if (
    defaultShouldRevalidate
    && currentUrl.pathname === nextUrl.pathname
    && formMethod === undefined
  ) {
    const current = currentUrl.searchParams;
    const next = nextUrl.searchParams;
    const changedKeys = [...new Set([...current.keys(), ...next.keys()])].filter((key) => (
      current.getAll(key).join("\u0000") !== next.getAll(key).join("\u0000")
    ));
    if (changedKeys.length > 0 && changedKeys.every((key) => catalogFilterParameters.has(key))) return false;
  }
  return defaultShouldRevalidate;
}

export function meta() {
  return pageMeta("/programs");
}

export default function ProgramsRoute({ loaderData }: { loaderData: Awaited<ReturnType<typeof catalogData>> }) {
  const [searchParams, setSearchParams] = useSearchParams();
  const hydrated = useHydrated();
  const [feedback, setFeedback] = useState("");
  useEffect(()=>{
    if (!feedback) return;
    const timer=setTimeout(()=>setFeedback(""),7000);
    return ()=>clearTimeout(timer);
  },[feedback]);
  const query = hydrated ? searchParams.get("q") ?? searchParams.get("code") ?? "" : "";
  const directionCode = hydrated ? searchParams.get("direction") ?? "" : "";
  const departmentCode = hydrated ? searchParams.get("department") ?? "" : "";
  const favorites = useFavorites();
  const selectedShelf = hydrated ? searchParams.get("shelf") : null;
  const shelf = selectedShelf === "recent" || selectedShelf === "favorites" ? selectedShelf : null;
  const view = hydrated ? searchParams.get("groupBy") : null;
  // Direct searches and library links should open their matching programs.
  const defaultView = query || directionCode || departmentCode ? "all" : "direction";
  const activeView = shelf ?? view ?? defaultView;
  const grouping = activeView === "department" || activeView === "direction" ? activeView : null;
  const groupKey = grouping && hydrated ? searchParams.get("group") : null;
  const recent = useMemo(() => hydrated ? recentPrograms() : [], [hydrated]);
  const [reset, setReset] = useState<string | null>(null);
  const { state } = useLocation();
  const restore = state?.restoreKey;
  useEffect(() => {
    if (!restore || !hydrated) return;
    const find = () => {
      const card = Array.from(document.querySelectorAll<HTMLElement>("[data-program-key]")).find(el=>el.dataset.programKey === restore);
      if (!card) return false;
      card.scrollIntoView({block:"center"});
      card.querySelector("a")?.focus({preventScroll:true});
      return true;
    };
    if (find()) return;
    const observer = new MutationObserver(() => { if (find()) observer.disconnect(); });
    observer.observe(document.body,{subtree:true,childList:true});
    const timer = setTimeout(()=>observer.disconnect(),3000);
    return () => { observer.disconnect(); clearTimeout(timer); };
  },[restore,hydrated]);
  const source = useMemo(() => {
    if (shelf === "favorites") return loaderData.programs.filter(p => favorites.includes(p.external_key));
    if (shelf === "recent") return recent.flatMap(id=>loaderData.programs.filter(p=>p.external_key===id));
    return loaderData.programs;
  },[shelf,favorites,recent,loaderData.programs]);
  const views: readonly { value: CatalogView; label: string }[] = [
    ...catalogViews,
    {value:"favorites",label:"Избранное · " + favorites.length},
    {value:"recent",label:"Недавно просмотренные"},
  ];
  const options = useMemo(() => getCatalogOptions(loaderData.programs), [loaderData.programs]);
  const searchIndex = useMemo(() => buildCatalogSearchIndex(loaderData.programs), [loaderData.programs]);
  const filteredPrograms = useMemo(() => filterPrograms(source, {
    query,
    directionCode,
    departmentCode,
  }, searchIndex), [source, searchIndex, query, directionCode, departmentCode]);
  const displayedPrograms = useDeferredValue(filteredPrograms);
  const groups = useMemo(() => (
    grouping ? groupCatalogPrograms(displayedPrograms, grouping) : []
  ), [displayedPrograms, grouping]);
  const selectedGroup = groupKey ? groups.find((group) => group.key === groupKey) : undefined;
  useEffect(() => {
    if (groupKey) document.getElementById("catalog-group-title")?.focus();
  }, [grouping, groupKey]);

  useEffect(() => {
    const timer = window.setTimeout(() => trackEvent("catalog_results_viewed", {
      has_search: Boolean(query.trim()), search_length: query.trim().length,
      has_direction_filter: Boolean(directionCode), has_department_filter: Boolean(departmentCode),
      result_count: filteredPrograms.length,
    }), 600);
    return () => window.clearTimeout(timer);
  }, [query, directionCode, departmentCode, filteredPrograms.length]);

  function setFilters(updates: Partial<{ q: string; direction: string; department: string; shelf: string }>) {
    setReset(null);
    const next = academicParams(searchParams);
    for (const [name, value] of Object.entries(updates)) {
      if (value) next.set(name, value);
      else next.delete(name);
    }
    if ("q" in updates) next.delete("code");
    setSearchParams(next, { replace: true, preventScrollReset: true });
    setFeedback("");
  }

  function resetFilters() {
    setFilters({ q: "", direction: "", department: "" });
    setReset(academicParams(searchParams).toString());
    document.getElementById("program-search")?.focus();
  }

  function viewParams(groupBy: CatalogGrouping | "", group = "") {
    const next = academicParams(searchParams);
    next.set("groupBy", groupBy || "all");
    if (group) next.set("group", group);
    else next.delete("group");
    return next;
  }

  return (
    <div className={styles.page}>
      <AndromedaHeader />
      <main className={styles.main}>
        {import.meta.env.VITE_ANDROMEDA_DB2 === "1" && <Link className={styles.detailsButton} to="/programs">Перейти ко всем вузам и годам →</Link>}
        <section className={styles.hero} aria-labelledby="catalog-title">
          <div className={styles.heroCopy}>
            <h1 className={styles.heroTitle} id="catalog-title" aria-label="Каталог программ">Каталог<br /><em>программ</em></h1>
            <p className={styles.heroDescription}>Программы МГТУ имени Н. Э. Баумана в {import.meta.env.VITE_ANDROMEDA_DB2 === "1" ? "активном выпуске" : "доступной выгрузке 2026 года"}. Каталог не охватывает все программы и филиалы университета.</p>
            <p className={styles.heroDescription}>Программы филиалов: <a href="https://mf.bmstu.ru/info/priem/directions/" target="_blank" rel="noopener noreferrer">Мытищи</a> · <a href="https://kf.bmstu.ru/bakalavriat-i-specialitet/kontrolnye-cifry-priyoma" target="_blank" rel="noopener noreferrer">Калуга</a>.</p>
          </div>
          <div className={styles.heroStats} aria-label="Состав каталога">
            <div className={styles.primaryStat}>
              <div><span className={styles.statLabel}>В каталоге</span><strong>{loaderData.programs.length}</strong><span className={styles.statUnit}>{russianPlural(loaderData.programs.length, ["программа", "программы", "программ"])}</span></div>
              <svg className={styles.orbit} viewBox="0 0 160 160" aria-hidden="true">
                <ellipse cx="80" cy="80" rx="65" ry="27" transform="rotate(-34 80 80)" />
                <ellipse cx="80" cy="80" rx="65" ry="27" transform="rotate(34 80 80)" />
                <circle className={styles.orbitCore} cx="80" cy="80" r="5" />
              </svg>
            </div>
            <div className={styles.secondaryStats}>
              <div><strong>{options.directions.length}</strong><span>{russianPlural(options.directions.length, ["направление", "направления", "направлений"])}</span></div>
              <div><strong>{options.departments.length}</strong><span>{russianPlural(options.departments.length, ["кафедра", "кафедры", "кафедр"])}</span></div>
            </div>
          </div>
        </section>

        <section className={styles.catalogPanel} aria-labelledby="catalog-list-title">
          <div className={styles.toolbarHeading}>
            <h2 className={styles.sectionTitle} id="catalog-list-title">{shelf === "favorites" ? "Избранное" : shelf === "recent" ? "Недавно просмотренные"
              : grouping === "direction" ? "Направления подготовки" : grouping === "department" ? "Кафедры" : "Все программы"}</h2>
          </div>

          <CatalogSearch
            options={options}
            views={views}
            view={shelf ?? grouping ?? ""}
            onViewChange={(value) => {
              const library = value === "recent" || value === "favorites";
              const next = viewParams(library ? "" : value);
              if (library) next.set("shelf",value);
              else next.delete("shelf");
              setReset(null);
              setSearchParams(next, { preventScrollReset: true });
              setFeedback("");
            }}
            filters={{ q: query, direction: directionCode, department: departmentCode }}
            onChange={setFilters}
            onReset={resetFilters}
          />

          {Boolean(query || directionCode || departmentCode || reset || shelf || (hydrated && hasTestResult(loaderData.release.release_key))) &&
            <div className="ux-tools" role="status">
              {Boolean(query || directionCode || departmentCode || shelf) && <span key={displayedPrograms.length}>Найдено · {displayedPrograms.length}</span>}
              {reset && <button type="button" onClick={()=>{setSearchParams(reset,{replace:true,preventScrollReset:true});setReset(null);}}>Отменить сброс</button>}
              {shelf==="favorites" && !favorites.length && <span>Добавляй программы в избранное с помощью закладки на карточке.</span>}
              {hydrated && hasTestResult(loaderData.release.release_key) && <Link to="/discover">К результатам теста →</Link>}
            </div>}
          <p className={feedback ? feedbackStyles.feedback : styles.srOnly} role="status" aria-live="polite">{feedback}{feedback && <i className="ux-time" aria-hidden />}</p>
          {grouping && groupKey ? (
            <div className={styles.groupHeading}>
              <Link className={styles.catalogView} to={{ search: viewParams(grouping).toString() }} preventScrollReset>
                {grouping === "direction" ? "← К направлениям" : "← К кафедрам"}
              </Link>
              <h3 id="catalog-group-title" tabIndex={-1}>{selectedGroup?.name ?? "Программы группы"}</h3>
            </div>
          ) : null}
          {grouping && !groupKey && groups.length ? (
            <ul className={`${styles.grid} ${styles.groupGrid}`}>
              {groups.map(({ key, code, name, programs }) => (
                <li key={key}>
                  <Link className={`${styles.programCard} ${styles.groupCard}`} to={{ search: viewParams(grouping, key).toString() }} preventScrollReset>
                    <div className={styles.cardTop}>
                      {code && code !== name ? <span className={styles.programCode}>{code}</span> : null}
                    </div>
                    <div className={styles.programSummary}>
                      <h3 className={styles.programTitle}>{name}</h3>
                      <span className={styles.programFacts}>
                        {programs.length} {russianPlural(programs.length, ["программа", "программы", "программ"])}
                      </span>
                      <span className={styles.detailsButton}>Смотреть программы</span>
                    </div>
                  </Link>
                </li>
              ))}
            </ul>
          ) : (
            <ProgramList programs={groupKey ? selectedGroup?.programs ?? [] : displayedPrograms}
              expectedReleaseKey={loaderData.release.release_key} onSelectionLimit={setFeedback} />
          )}

          <CompareDock programs={loaderData.programs} report={setFeedback} />
          <p className={styles.releaseNote}>МГТУ имени Н. Э. Баумана · {import.meta.env.VITE_ANDROMEDA_DB2 === "1"
            ? <>выпуск <span title={loaderData.release.release_key}>{(loaderData.release.release_key.split(":")[1] ?? loaderData.release.release_key).slice(0, 12)}</span></>
            : "данные 2026 года"}</p>
        </section>
      </main>
    </div>
  );
}

export function ErrorBoundary() {
  const error = useRouteError();
  const revalidator = useRevalidator();
  const releaseChanged = error instanceof AcademicReleaseMismatchError;
  const pending = revalidator.state === "loading";
  return (
    <div className={styles.page}>
      <AndromedaHeader />
      <main className={styles.main}>
        <section className={styles.state} role="alert">
          <h1>{releaseChanged ? "Каталог обновился" : "Каталог временно недоступен"}</h1>
          <p>{releaseChanged
            ? "Опубликован новый академический выпуск. Обновите страницу, чтобы получить согласованные данные. Сохранённый выбор программ останется."
            : "Не получилось загрузить программы. Проверьте соединение и повторите попытку."}</p>
          <div className={styles.stateActions}>
            <button className={styles.retryAdmission} type="button" disabled={pending} onClick={() => {
              if (releaseChanged) window.location.reload();
              else void revalidator.revalidate();
            }}>{pending ? "Загружаем…" : releaseChanged ? "Обновить страницу" : "Повторить загрузку"}</button>
            <Link viewTransition className={styles.programLink} to="/">На главную</Link>
          </div>
        </section>
      </main>
    </div>
  );
}
