import { useState } from "react";
import type { Summary } from "./api";
import ui from "./cohorts.module.css";

type Entry = Summary["admission"][number];
type Exam = Entry["exams"][number];

function minimum(row: Exam) {
  if (row.minimum_state === "not_applicable") return "Не применяется";
  if (row.minimum_state === "known" && row.minimum != null) return row.minimum;
  return "Нет сведений";
}

export function EntranceExams({ entry }: { entry: Entry }) {
  const [open, setOpen] = useState(false);
  if (!entry.exams?.length) return null;
  const groups = new Map<string, Exam[]>();
  for (const row of entry.exams) {
    const group = groups.get(row.basis) ?? [];
    group.push(row);
    groups.set(row.basis, group);
  }
  return <details className={ui.exams} open={open} onToggle={event => setOpen(event.currentTarget.open)}>
    <summary>Предметы и минимумы</summary>
    <p>В пределах одного основания и варианта оплаты одинаковый номер означает предметы на выбор. Прочерк означает, что номер или вариант оплаты не указан.</p>
    <p>Б/К — обозначение из источника. Минимум за предмет не определяет проходной балл.</p>
    {[...groups].map(([basis, rows]) => <div key={basis}>
      <table>
        <caption>{basis} · {entry.year} · {entry.source.id}</caption>
        <thead><tr><th scope="col">№</th><th scope="col">Предмет</th><th scope="col">Б/К</th><th scope="col">Минимум</th></tr></thead>
        <tbody>{rows.map((row, i) => <tr key={i}>
          <td>{row.slot ?? "—"}</td>
          <th scope="row">{row.subject}
            {row.applicability === "limited" && <small>Ограниченный охват</small>}
            {row.applicability === "conflicting" && <small>Противоречие</small>}
          </th>
          <td>{row.funding ?? "—"}</td>
          <td>{minimum(row)}</td>
        </tr>)}</tbody>
      </table>
      {rows.some(row => row.applicability === "limited") &&
        <p>Охват ограничен. Источник не подтверждает применимость этих условий ко всем вариантам программы.</p>}
      {rows.some(row => row.applicability === "conflicting") &&
        <p>В сведениях есть противоречие. Уточните требования в приёмной комиссии.</p>}
    </div>)}
  </details>;
}
