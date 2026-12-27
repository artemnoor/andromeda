import "@testing-library/jest-dom/vitest";
import { cleanup, render, screen } from "@testing-library/react";
import { MemoryRouter } from "react-router";
import { afterEach, expect, it, vi } from "vitest";
import { RecommendationCard } from "@/features/prof-test/prof-test-page";
import { SavedResultView } from "@/features/prof-test/saved-result-view";
import { buildResultSnapshot } from "@/features/prof-test/result-share";
import { profTestReport } from "@/features/prof-test/prof-test-report";
import type { ProfTestData } from "@/features/prof-test/api";
import type { RankedCareerProfile } from "@/features/prof-test/model";

vi.mock("@/features/comparison/api", () => ({
  loadProgramComparison: async () => ({ releaseKey: "fixture" }),
}));
vi.mock("@/shared/sharing/report-model", () => ({ comparisonReport: () => ({}) }));
afterEach(cleanup);

const answers = { interests: ["01"], activity: "lecture_hours", avoid: ["02"], comparisons: [] } as const;
const program = { code: "01.03.02-01", external_key: "test", directionCode: "01.03.02", name: "Программа", departments: [] };
const item = {
  profile: {
    program, plan: { item_count: 111 }, assignedRows: 42, reviewRows: 42, totalHours: 5688, assignedHours: 5688,
    categoryShares: new Map([["01", .7], ["02", .3]]), maxCategoryShares: new Map([["01", .9]]),
    activityShares: { lecture_hours: .4 },
  },
  score: 55, activityFit: .7, positivePreferences: [["01", 1]],
} as unknown as RankedCareerProfile;

it("labels only the hours used by the title rules on the live recommendation", () => {
  render(<MemoryRouter><RecommendationCard item={item} rank={1} answers={answers} categories={new Map()}
    admissionState={{ status: "loading" }} applicantScores={{}} comparisonKeys={[]} onToggleComparison={vi.fn()}/>
  </MemoryRouter>);
  const article = screen.getByRole("article");
  expect(article).toHaveTextContent(/5\s?688 ч/);
  expect(screen.getByText(/Все условия направления/)).toHaveAttribute("href", "/programs?direction=01.03.02&scope=bmstu");
  expect(article).toHaveTextContent("42 из 111 строк");
  expect(article).toHaveTextContent("title-rules-v1");
  expect(article).toHaveTextContent("доля учтённых часов");
  expect(article).toHaveTextContent("40% часов, распределённых по форматам");
  expect(article).not.toHaveTextContent(/Jev|100% указанных часов|ч в учебном плане/);
});

it("discloses the same denominators on a saved result without attaching current coverage", () => {
  render(<MemoryRouter><SavedResultView onRestart={vi.fn()} snapshot={{
    schemaVersion: 1, releaseKey: "fixture", answers, rankedProgramCount: 1, programCount: 1, otherPrograms: [],
    preferences: { interests: [], avoid: [], activity: { key: "lecture_hours", title: "Лекции" } },
    recommendations: [{ ...program, rank: 1, alternative: false, programKey: "test", directionName: null,
      reviewRows: 42, activityShare: .4, score: 55, reasons: [{ code: "01", title: "Тема", share: .7 }], avoids: [] }],
  }}/></MemoryRouter>);
  expect(screen.getByText(/title-rules-v1/)).toBeVisible();
  expect(screen.getByText(/конкретный набор и форму обучения/)).toBeVisible();
  expect(screen.getByText(/доля учтённых часов/)).toBeVisible();
  expect(screen.getByText(/40% часов, распределённых по форматам/)).toBeVisible();
});

it("retains small positive shares and remainders when saving and reopening a recommendation", () => {
  const snapshot = buildResultSnapshot({
    data: { releaseKey: "fixture", programs: [program] } as unknown as ProfTestData,
    answers, categories: new Map(),
    ranked: [{ ...item, profile: { ...item.profile, categoryShares: new Map([["01", .99999], ["02", .00001]]) } }],
  });
  render(<MemoryRouter><SavedResultView onRestart={vi.fn()} snapshot={snapshot}/></MemoryRouter>);
  expect(screen.getByText(">99,99%")).toBeVisible();
  expect(screen.getByText("<0,01%")).toBeVisible();
});

it("includes the method in the printable body of the report", async () => {
  const report = await profTestReport({ releaseKey: "fixture", categories: [] } as unknown as ProfTestData, answers, [item], "");
  expect(report.result?.method).toContain("title-rules-v1");
  expect(report.result?.method).toContain("конкретный набор и форму обучения");
  expect(report.result?.method).toContain("только");
});
