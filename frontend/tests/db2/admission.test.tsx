import "@testing-library/jest-dom/vitest";
import { cleanup, render, screen } from "@testing-library/react";
import { MemoryRouter } from "react-router";
import { afterEach, expect, it, vi } from "vitest";
import { getProgramAdmission } from "@/features/catalog/admission-api";
import { buildAdmissionSummary } from "@/features/catalog/admission-model";
import { AdmissionExams } from "@/features/catalog/admission-facts";
import type { CatalogProgram } from "@/features/catalog/model";
import { loadProfTestAdmissionStatus } from "@/features/prof-test/api";
import { RecommendationCard } from "@/features/prof-test/prof-test-page";
import type { RankedCareerProfile } from "@/features/prof-test/model";
import type { RequirementDto } from "@/shared/api/client";

const api = vi.hoisted(() => ({ campaigns: vi.fn(), requirements: vi.fn(), active: vi.fn() }));
vi.mock("@/shared/api/client", async importOriginal => {
  const empty = async () => ({ items: [] });
  return {
    ...await importOriginal<typeof import("@/shared/api/client")>(),
    assertSingleRelease: vi.fn(), getActiveRelease: api.active, getCampaigns: api.campaigns, getRequirements: api.requirements,
    getCampaignCalendar: empty, getCampaignOfferings: empty, getPlaceQuotas: empty,
    getCompetitionPools: empty, getStatistics: empty, getTuition: empty,
  };
});

afterEach(() => { cleanup(); vi.clearAllMocks(); });
const campaign = (year: number, external_key = String(year)) => ({ campaign_kind: "admission", year, external_key });
const appendix = "0d1820ede1e3ceaaab7109f3cb32ac723c9b5e3634d68100d74c87e514ed1afd";
function rule(page: number, minimum: string | null, campaign_key = "2027") {
  return {
    campaign_key, direction_key: "d", external_key: "rule-" + page, ingested_at: "2026-01-01",
    root: { kind: "leaf", node_key: "math", subject_code: "mathematics", minimum_score: minimum },
    sources: [{ source_artifact_key: "appendix-1", sha256: appendix, locator: { page, table: 1 } }],
  } as RequirementDto;
}

async function show(releaseKey: string, campaigns: ReturnType<typeof campaign>[], rules: RequirementDto[], verified = true) {
  api.active.mockResolvedValue({ release_key: releaseKey });
  api.campaigns.mockResolvedValue({ items: campaigns, releaseKey });
  api.requirements.mockResolvedValue({ items: rules, releaseKey });
  const program = {
    name: "Программа", code: "01.03.02-01", external_key: "test", direction_key: "d", directionCode: "01.03.02", departments: [],
    campus_scope: "head_moscow", campus_status: verified ? "verified" : "unverified",
  } as unknown as CatalogProgram;
  const data = await loadProfTestAdmissionStatus(releaseKey);
  const summary = buildAdmissionSummary(program, await getProgramAdmission(program, { expectedReleaseKey: releaseKey }));
  const item = {
    profile: { program, plan: {}, assignedRows: 1, assignedHours: 100, categoryShares: new Map(), activityShares: {} },
    score: 55, activityFit: null, positivePreferences: [],
  } as unknown as RankedCareerProfile;
  render(<MemoryRouter><RecommendationCard item={item} rank={1}
    answers={{ interests: [], activity: "", avoid: [], comparisons: [] }} categories={new Map()}
    admissionState={{ status: "ready", data }} applicantScores={{ mathematics: 50 }}
    comparisonKeys={[]} onToggleComparison={vi.fn()}/>
    <aside data-testid="exams"><AdmissionExams summary={summary}/></aside>
  </MemoryRouter>);
  return { article: screen.getByRole("article"), exams: screen.getByTestId("exams"), summary };
}

it("uses the same latest campaign and Moscow scope for the program and profile", async () => {
  const { article, exams, summary } = await show("current", [campaign(2026), campaign(2027)], [
    rule(3, "10"), rule(1, "60"), rule(1, "1", "2026"),
  ]);
  expect(api.requirements.mock.calls.map(args => args[0])).toEqual(["2027", "2027"]);
  expect(summary.year).toBe(2027);
  expect(article).toHaveTextContent("2027");
  expect(article).toHaveTextContent("минимумы не пройдены");
  expect(exams).toHaveTextContent("от 60");
  for (const element of [article, exams]) expect(element).toHaveTextContent("форме обучения не подтверждена");
});

it("declines an ambiguous latest year without choosing a campaign or losing the ranking", async () => {
  const { article, exams, summary } = await show("tie", [campaign(2027), campaign(2026), campaign(2027, "other")], [rule(1, "40")]);
  expect(api.requirements).not.toHaveBeenCalled();
  expect(summary.year).toBeNull();
  for (const element of [article, exams]) expect(element).toHaveTextContent(/несколько кампаний.*2027/i);
  expect(article).toHaveTextContent("55");
});

it("does not imply there are no requirements when the campus is unverified", async () => {
  const { article, exams } = await show("unverified", [campaign(2027)], [rule(1, "30")], false);
  for (const element of [article, exams]) expect(element).toHaveTextContent(/кампус/i);
  expect(article).not.toHaveTextContent("минимумы пройдены");
});

it("distinguishes a missing minimum from missing applicant scores", async () => {
  const { article, exams } = await show("unknown", [campaign(2027)], [rule(1, null)]);
  for (const element of [article, exams]) expect(element).toHaveTextContent(/минимум не указан/i);
  expect(article).not.toHaveTextContent("не хватает допустимых оценок");
});

it("reports absent requirements separately", async () => {
  const { article, exams } = await show("absent", [campaign(2027)], []);
  for (const element of [article, exams]) expect(element).toHaveTextContent(/нет условий/i);
});

it("does not select a favorable option among different conditions", async () => {
  const { article, exams } = await show("variants", [campaign(2027)], [rule(1, "30"), rule(2, "60")]);
  for (const element of [article, exams]) expect(element).toHaveTextContent(/требуют уточнения/i);
  expect(article).not.toHaveTextContent("минимумов пройден");
});

it.each([
  ["0.000", "от 0", "минимумы пройдены"],
  ["50.00000000000000001", "от 50,00000000000000001", "минимумы не пройдены"],
  [" ", "Минимум не указан", "сверка недоступна"],
])("preserves the published threshold %s with an integer applicant score", async (minimum, label, status) => {
  const { article, exams } = await show("minimum-" + minimum, [campaign(2027)], [rule(1, minimum)]);
  expect(article).toHaveTextContent(status);
  expect(exams).toHaveTextContent(label);
});

it("preserves the ranking if no campaign was published", async () => {
  const { article, exams } = await show("empty", [], []);
  expect(api.requirements).not.toHaveBeenCalled();
  for (const element of [article, exams]) expect(element).toHaveTextContent("нет приёмной кампании");
  expect(article).toHaveTextContent("55");
});

it("does not attribute a rule with conflicting source locations to Moscow", async () => {
  const row = rule(1, "10");
  row.root.sources = rule(3, "10").sources!;
  const { article, exams } = await show("conflict", [campaign(2027)], [row]);
  for (const element of [article, exams]) expect(element).toHaveTextContent("кампусу");
  expect(article).not.toHaveTextContent("минимумы пройдены");
});

it("treats identical conditions with separate citations as a single set in both views", async () => {
  const { article, summary } = await show("duplicates", [campaign(2027)], [rule(1, "40"), rule(2, "40.00")]);
  expect(summary.requirements).toHaveLength(1);
  expect(summary.requirements[0]?.sourceRecordCount).toBe(2);
  expect(article).toHaveTextContent("минимумы пройдены");
});

it("rechecks the publication on a fulfilled admission cache hit", async () => {
  const request = { expectedReleaseKey: "withdrawal-check" };
  const program = { external_key: "cached" } as CatalogProgram;
  api.campaigns.mockResolvedValue({ items: [], releaseKey: request.expectedReleaseKey });
  api.active.mockResolvedValueOnce({ release_key: request.expectedReleaseKey });
  await expect(getProgramAdmission(program, request)).resolves.toMatchObject({ releaseKey: request.expectedReleaseKey });
  api.active.mockRejectedValueOnce(new Error("Publication withdrawn"));
  await expect(getProgramAdmission(program, request)).rejects.toThrow("Publication withdrawn");
  expect(api.campaigns).toHaveBeenCalledTimes(1);
  expect(api.active).toHaveBeenCalledTimes(2);
});
