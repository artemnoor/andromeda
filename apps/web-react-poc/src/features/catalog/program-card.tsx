import { Favorite } from "./library";
import { memo } from "react";
import { Link, useLocation } from "react-router";
import { programPath } from "./program-path";
import type { CatalogProgram } from "./model";
import { comparisonSelection, useHydrated, useIsCompared } from "@/shared/browser-state/hooks";
import { getComparisonSnapshot, MAX_COMPARE_PROGRAMS } from "@/shared/browser-state/storage";
import { ComparisonMorph } from "@/shared/ui/comparison-morph";
import styles from "./programs.module.css";

function Highlight({ text, query }: { text: string; query: string }) {
  const start = text.toLocaleLowerCase("ru").indexOf(query.trim().toLocaleLowerCase("ru"));
  if (!query.trim() || start < 0) return text;
  const end = start + query.trim().length;
  return <>{text.slice(0, start)}<mark>{text.slice(start, end)}</mark>{text.slice(end)}</>;
}

export const ProgramCard = memo(function ProgramCard({ program, onSelectionLimit }: {
  program: CatalogProgram;
  expectedReleaseKey: string;
  onSelectionLimit: (message: string) => void;
}) {
  const location = useLocation();
  const params = new URLSearchParams(useHydrated() ? location.search : "");
  const query = params.get("q") || params.get("code") || "";
  const key = program.external_key;
  const isCompared = useIsCompared(key);
  const direction = [program.directionCode, program.directionName].filter(Boolean).join(" · ");
  const department = program.departments.length > 0
    ? program.departments.map((item) => [item.code, item.name].filter(Boolean).join(" · ")).join(", ")
    : program.departmentStatus === "unresolved" ? "Связь не подтверждена" : "";

  function toggleComparison() {
    const comparison = getComparisonSnapshot();
    const selected = comparison.includes(key);
    if (!selected && comparison.length >= MAX_COMPARE_PROGRAMS) {
      onSelectionLimit("Можно сравнить не более трёх программ. Выбери программу для замены в открывшейся панели.");
      return false;
    }
    const status = comparisonSelection.toggle(key, !selected);
    onSelectionLimit(status === "unavailable"
      ? "Браузер не сохранил сравнение. Разрешите localStorage и попробуйте снова."
      : "");
    return status !== "unavailable";
  }

  return (
    <article data-selected={isCompared} className={styles.programCard} data-program-code={program.code} data-program-key={program.external_key}>
      <div className={styles.cardTop}>
        <span className={program.code ? styles.programCode : styles.missingCode} title={program.code}><Highlight text={program.code || "Код не указан"} query={query} /></span>
        <div className={styles.cardActions}>
          <ComparisonMorph programKey={key} selected={isCompared} onToggle={toggleComparison} />
        </div>
      </div>

      <div className={styles.programDetails}>
        <div className={styles.programSummary}>
          <h2 className={styles.programTitle}><Highlight text={program.name || "Название не указано"} query={query} /></h2>
          {direction || department ? (
            <span className={styles.programFacts}>
              {direction && <span><Highlight text={direction} query={query} /></span>}
              {department && <span><Highlight text={department} query={query} /></span>}
            </span>
          ) : null}
          {program.campus_status !== "verified" || program.campus_scope !== "head_moscow" ? (
            <span className={styles.campusTag}>{program.campus_status === "verified" && program.campus_scope === "other"
              ? "МГТУ им. Н. Э. Баумана · другой кампус"
              : "МГТУ им. Н. Э. Баумана · кампус не подтверждён"}</span>
          ) : null}
          <Link
            className={styles.detailsButton}
            to={programPath(program)}
            state={{ catalogSearch: location.search, catalogKey: key }}
            viewTransition
          >
            Подробнее
          </Link>
          <Favorite id={key} report={onSelectionLimit} />
        </div>
      </div>
    </article>
  );
});
