import "@testing-library/jest-dom/vitest";
import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, expect, it } from "vitest";
import type { Evaluation } from "@/features/cohorts/api";
import { Careers } from "@/features/cohorts/plan";

afterEach(cleanup);

function show(extent: string, state: string, applicability: string) {
  const citation = {
    source_key: "source", origin: "https://example.test/", sha256: "a".repeat(64), sequence: 1,
    document_edition: "edition", organization_id: "org", review: "review", subject_key: "subject",
  };
  const career: Evaluation["career"] = [{
    state: "evidence_available",
    requirement: { ...citation, document_id: "doc", function_code: "B", role_key: "programmer", statement: "Задача", locator: "§1" },
    grounds: [{
      ...citation, extent, state, applicability, plan_locator: "B5", evidence_locator: "§2", outcome: "Наблюдение",
      requirement_sequence: 1, evidence_document_id: "doc2", edition_id: "edition",
      corroboration_document_id: null, corroboration_origin: null, corroboration_locator: null, corroboration_sha256: null,
    }],
  }];
  render(<Careers career={career}/>);
  expect(screen.getByText("Наблюдение")).toBeVisible();
  return screen.getByRole("article").querySelector("strong");
}

it.each(["undetermined", "selected_unverified"])("retains a contradiction with conditional applicability %s", applicability => {
  const label = show("contradiction", "conditional", applicability);
  expect(label).toHaveTextContent("Противоречие");
  expect(label).toHaveTextContent("применимость не подтверждена");
  expect(label).not.toHaveTextContent("Условная связь");
});

it.each(["independent", "selected_local"])("identifies local and independent partial evidence (%s)", applicability => {
  expect(show("partial", "reasoned", applicability)).toHaveTextContent("Частичное соответствие");
});

it("retains a conditional partial link", () => {
  expect(show("partial", "conditional", "undetermined")).toHaveTextContent("Условная связь");
});

it("keeps a direct contradiction negative", () => {
  expect(show("contradiction", "contradiction", "independent")).toHaveTextContent("Противоречие · B5");
});

it.each([
  ["unknown", "reasoned", "independent"],
  ["conditional", "reasoned", "independent"],
  ["partial", "unknown", "selected_local"],
  ["partial", "reasoned", "unknown"],
])("avoids a positive default for %s / %s / %s", (extent, state, applicability) => {
  expect(show(extent, state, applicability)).toHaveTextContent("Связь не подтверждена");
});
