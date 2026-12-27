import { cleanup, render } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { AdmissionPlacesTable } from "@/features/catalog/admission-facts";
import { buildAdmissionSummary, type AdmissionSummary, type ProgramAdmissionData } from "@/features/catalog/admission-model";
import { presentCompetition } from "@/features/catalog/admission-results";
import type { CatalogProgram } from "@/features/catalog/model";
import { comparisonReport } from "@/shared/sharing/report-model";

const program = {
  external_key: "program", direction_key: "direction", directionCode: "01.03.02", departments: [],
  code: "test", name: "Программа", campus_scope: "head_moscow", campus_status: "verified",
} as unknown as CatalogProgram;

type Pool = ProgramAdmissionData["pools"][number];
function pool(places: number | null, fields: Partial<Pool> = {}): Pool {
  return {
    external_key: "pool", campaign_key: "current", scope_level: "direction", direction_code: program.directionCode,
    funding_type: "budget", quota_type: "general_competition", department_status: "not_stated",
    ingested_at: "2026-01-01", places, ...fields,
  };
}

function data(...pools: Pool[]): ProgramAdmissionData {
  return {
    releaseKey: "test", campaigns: [{ external_key: "current", year: 2026, campaign_kind: "admission" }],
    pools, offerings: [], quotas: [], requirements: [], history: [], campaignStatistics: [], tuition: [], calendar: [],
  } as unknown as ProgramAdmissionData;
}

function reportSeats(summary: AdmissionSummary) {
  const report = comparisonReport({
    programs: [program], admission: new Map([[program.external_key, summary]]),
    releaseKey: "test", curriculum: { programs: [], taxonomyCategories: [] },
  } as unknown as Parameters<typeof comparisonReport>[0], "");
  return report.sections.flatMap(section => section.rows).find(row => row[0] === "Места")?.[1];
}

afterEach(() => {
  cleanup();
  vi.unstubAllEnvs();
  vi.resetModules();
});

it("DB2 does not sum overlapping pools in the program, comparison or report", () => {
  const summary = buildAdmissionSummary(program, data(pool(40), pool(40, { external_key: "other" })));
  const table = render(<AdmissionPlacesTable columns={[{ key: "a", label: "A", summary }]} year={2026} />);
  expect.soft(summary.seats[0]).toMatchObject({ value: "Общая сумма не подтверждена", numericValue: null });
  expect.soft(table.container.textContent).toContain("Общая сумма не подтверждена");
  expect.soft(reportSeats(summary)).not.toContain("80 мест");
  expect(reportSeats(summary)).toContain("Общая сумма не подтверждена");
});

it("DB2 shows a single zero as pool capacity without inferring the program has no seats", () => {
  const summary = buildAdmissionSummary(program, data(pool(0), pool(9, { campaign_key: "old" })));
  expect.soft(summary.seats[0]).toMatchObject({ value: "Вместимость пула · 0 мест", numericValue: null });
  expect.soft(presentCompetition(summary, "budget", "general").value).toBe("Результат не опубликован");
  expect(reportSeats(summary)).toContain("направление");
  expect(reportSeats(summary)).toContain("2026");
});

it("DB2 keeps unknown, conflicting, partial and absent values distinct", () => {
  const unknown = buildAdmissionSummary(program, data(pool(null)));
  expect(unknown.seats[0]).toMatchObject({ value: "Не указано", numericValue: null });
  expect(unknown.seats[1]).toMatchObject({ value: "—", numericValue: null });
  const conflict = pool(null, { places_by_source_row: [{ places: 1 }, { places: 2 }] });
  expect(buildAdmissionSummary(program, data(conflict)).seats[0]?.value).toBe("Конфликт в источнике");
  const partial = buildAdmissionSummary(program, data(pool(12), pool(null, { external_key: "other" })));
  expect(partial.seats[0]).toMatchObject({ numericValue: null, note: expect.stringContaining("1 из 2") });
});

it("DB2 protects shared offerings, paid pools and quota facts", () => {
  const linked = { scope_level: "offering", offering_key: "offer" };
  const shared = data(pool(5, linked), pool(7, { ...linked, external_key: "two", funding_type: "paid" }),
    pool(2, { ...linked, external_key: "quota", quota_type: "special" }));
  const offerings = [{ external_key: "offer", shared_program_keys: ["program", "other"], campus_scope: "head_moscow" }];
  const summary = buildAdmissionSummary(program, { ...shared, offerings } as unknown as ProgramAdmissionData);
  expect(summary.seatScope).toContain("нескольких программ");
  expect(summary.seats[0]?.value).toBe("Вместимость пула · 5 мест");
  expect(summary.seats[1]?.value).toBe("Вместимость пула · 7 мест");
  expect(summary.quotas[0]?.value).toBe("Вместимость пула · 2 места");
  expect(reportSeats(summary)).toContain("нескольких программ");
});

it("DB2 comparison keeps each scope in the corresponding campaign year", () => {
  const summary = buildAdmissionSummary(program, data(pool(30)));
  const other = { ...buildAdmissionSummary(program, data(pool(60))), year: 2025 };
  const table = render(<AdmissionPlacesTable year={2026} columns={[
    { key: "a", label: "A", summary }, { key: "b", label: "B", summary: other },
  ]} />);
  expect(table.container.textContent).toContain("30 мест");
  expect(table.container.textContent).toContain("направление");
  expect(table.container.textContent).not.toContain("60 мест");
});

it("DB1 keeps its existing sum, zero and partial data behavior", async () => {
  vi.stubEnv("VITE_ANDROMEDA_DB2", "0");
  vi.resetModules();
  const { buildAdmissionSummary: legacy } = await import("@/features/catalog/admission-model");
  const { presentCompetition: legacyCompetition } = await import("@/features/catalog/admission-results");
  expect(legacy(program, data(pool(40), pool(40, { external_key: "other" }))).seats[0])
    .toMatchObject({ value: "80 мест", numericValue: 80 });
  expect(legacy(program, data(pool(0))).seats[0]).toMatchObject({ value: "0 мест", numericValue: 0 });
  expect(legacyCompetition(legacy(program, data(pool(0))), "budget", "general").value)
    .toBe("Бюджетные места не предусмотрены");
  expect(legacy(program, data(pool(40), pool(null))).seats[0]?.value).toBe("Частичные данные");
});

it("DB2 does not infer a program-wide zero from a bare numeric metric", () => {
  const summary = buildAdmissionSummary(program, data(pool(0)));
  const metric = { ...summary.seats[0]!, numericValue: 0 };
  expect(presentCompetition({ ...summary, seats: [metric] }, "budget", "general").value)
    .toBe("Результат не опубликован");
});

it("DB2 identifies the release in PDF without claiming freshness at download time", () => {
  const report = comparisonReport({
    programs: [program], admission: new Map(), releaseKey: "snapshot",
    releaseActivatedAt: "2026-03-19T13:03:00Z", curriculum: { programs: [], taxonomyCategories: [] },
  } as unknown as Parameters<typeof comparisonReport>[0], "");
  const note = report.sections.at(-1)?.note;
  expect(report.sections.at(-1)?.rows.length).toBeGreaterThan(0);
  expect.soft(note).not.toContain("на дату скачивания");
  expect(note).toContain("2026-03-19");
  expect(note).toContain("snapshot");
});

it("DB2 excludes pools when the campaign is ambiguous", () => {
  const input = data(pool(3));
  const summary = buildAdmissionSummary(program, {
    ...input, campaigns: [...input.campaigns, { ...input.campaigns[0]!, external_key: "alternate" }],
  });
  expect(summary.seats[0]?.value).toBe("—");
});
