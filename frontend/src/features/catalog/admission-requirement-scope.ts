import type { ApiSchemas } from "@/shared/api/client";
import type { CatalogProgram } from "./model";
import { db2 } from "@/shared/api/mode";

type Requirement = ApiSchemas["RequirementTreeRecord"];
// Appendix 1, verified against the exact retained PDF. Table 1 continues
// from page 1 onto page 2; page 3 table 1 is Kaluga, table 2 is GUIMC.
const APPENDIX_1_SHA256 = "0d1820ede1e3ceaaab7109f3cb32ac723c9b5e3634d68100d74c87e514ed1afd";

export function requirementAdmissionScope(requirement: Requirement): string | null {
  const scopes = new Set<string>();
  for (const source of [...(requirement.sources ?? []), ...(requirement.root.sources ?? [])]) {
    if (source.sha256 !== APPENDIX_1_SHA256 || !source.locator || typeof source.locator !== "object") continue;
    const { page, table } = source.locator;
    if ((page === 1 || page === 2) && table === 1) scopes.add("head_moscow");
    if (page === 2 && table === 2) scopes.add("branch_mytishchi");
    if (page === 3 && table === 1) scopes.add("branch_kaluga");
    if (page === 3 && table === 2) scopes.add("guimc");
  }
  if (db2 && scopes.size !== 1) return null;
  return [...scopes][0] ?? null;
}

export function requirementMatchesProgramScope(requirement: Requirement, program: CatalogProgram): boolean {
  const scope = requirementAdmissionScope(requirement);
  if (scope === null) return !db2;
  return program.campus_status === "verified" && scope === program.campus_scope;
}

export const directionScopeNote = "Условия относятся к направлению. Применимость к конкретному профилю и форме обучения не подтверждена.";
export const multipleConditions = "Минимальные баллы для выбранной программы требуют уточнения по правилам приёма.";

export function requirementApplicantCategory(value: string | null | undefined): string | null {
  const text = value?.trim().replace(/\s+/gu, " ");
  if (!text) return null;
  // Legacy extraction captured the PDF page/table context here, including
  // unrelated directions. It is provenance, not an applicant category.
  if (/\d{2}\.\d{2}\.\d{2}/u.test(text)
    || /приложение\s*\d|минимально\s*необходимые\s*баллы|код\s*нп/iu.test(text)) return null;
  return text;
}

// Keep source counts, but do not treat a repeated citation as a second rule.
// Compare the tree itself, not just its rounded human-readable rendering.
export function requirementIdentity(row: Requirement) {
  function condition(node: Requirement["root"]): unknown {
    return node.kind === "leaf"
      ? [node.kind, node.subject_code, node.subject_name, node.is_choice, minimumLabel(node.minimum_score), node.tiebreak_rank]
      : [node.kind, node.operator, node.threshold, node.children.map(condition)];
  }
  return JSON.stringify([requirementApplicantCategory(row.applicant_category), condition(row.root)]);
}

export function scopedRequirements(program: CatalogProgram, rows: readonly Requirement[]) {
  const direction = rows.filter(row => row.direction_key === program.direction_key);
  const requirements = direction.filter(row => requirementMatchesProgramScope(row, program));
  const issue = !direction.length ? "В выпуске нет условий для этого направления."
    : !requirements.length ? "Применимость условий к кампусу программы не подтверждена." : null;
  return { requirements, issue };
}

/** Preserve a missing threshold as unknown and distinguish it from zero. */
export function minimumLabel(value: string | null | undefined) {
  const text = value?.trim();
  if (!text || !/^\d+(?:\.\d+)?$/.test(text)) return null;
  const [whole, fraction = ""] = text.split(".");
  const digits = fraction.replace(/0+$/, "");
  const integer = Number(whole);
  if (integer > 100 || (integer === 100 && digits)) return null;
  return digits ? integer + "," + digits : String(integer);
}

// Scores entered by applicants are integers. An exact decimal threshold
// requires the next integer even when its fractional part is below JS precision.
function integerThresholds(node: Requirement["root"]): Requirement["root"] {
  if (node.kind === "operator") return { ...node, children: node.children.map(integerThresholds) };
  const minimum = minimumLabel(node.minimum_score);
  if (!minimum) return { ...node, minimum_score: null };
  const [whole, digits] = minimum.split(",");
  return { ...node, minimum_score: String(Number(whole) + (digits ? 1 : 0)) };
}

export function profileRequirements(program: CatalogProgram, rows: readonly Requirement[]) {
  const { requirements, issue } = scopedRequirements(program, rows);
  const first = requirements[0];
  if (!first) return { issue, requirements: [] };
  if (new Set(requirements.map(requirementIdentity)).size > 1) return { issue: multipleConditions, requirements: [] };
  return {
    issue: incompleteRule(first.root),
    requirements: [{ ...first, root: integerThresholds(first.root) }],
  };
}

function incompleteRule(node: Requirement["root"]): string | null {
  if (node.kind === "leaf") {
    if (minimumLabel(node.minimum_score) === null) return "Минимум не указан или не подтверждён.";
    if (!node.subject_code) return "Не подтверждён код предмета.";
    return null;
  }
  if (!node.children.length || (node.operator === "AT_LEAST"
    && (!Number.isInteger(node.threshold) || !node.threshold || node.threshold < 1 || node.threshold > node.children.length))) {
    return "Не подтверждено число обязательных испытаний.";
  }
  for (const child of node.children) {
    const issue = incompleteRule(child);
    if (issue) return issue;
  }
  return null;
}
