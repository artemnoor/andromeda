import type { paths } from "@/shared/api/schema.db2";
import { db2, requireDB2 } from "@/shared/api/mode";
import { AcademicApiContractError, AcademicReleaseMismatchError } from "@/shared/api/client";
import { selectRelatedPools, type ProgramAdmissionData } from "./admission-model";
import type { CatalogProgram } from "./model";

type SeatPost = paths["/api/v2/admissions/seats"]["post"];
type Query = SeatPost["requestBody"]["content"]["application/json"];
type Answer = SeatPost["responses"][200]["content"]["application/json"];
type Funding = "budget" | "paid";
type Campaign = ProgramAdmissionData["campaigns"][number];
type Pool = ProgramAdmissionData["pools"][number];

export interface SeatReview {
  readonly asOf: string;
  readonly poolCount: number;
  readonly scope: "undated" | "incomplete";
  readonly distribution: "unavailable" | "not-stated";
}

function invalid(): never {
  throw new AcademicApiContractError("Не удалось проверить область сведений о местах приёма.");
}

function sameTargets(keys: readonly string[], requested: readonly string[]) {
  return Array.isArray(keys) && keys.length === requested.length
    && new Set(keys).size === keys.length && requested.every(key => keys.includes(key));
}

async function evaluate(body: Query, signal: AbortSignal): Promise<Answer> {
  const response = requireDB2(await fetch("/api/v2/admissions/seats", {
    method: "POST", cache: "no-store", credentials: "omit", redirect: "error", referrerPolicy: "no-referrer",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body), signal: AbortSignal.any([signal, AbortSignal.timeout(15000)]),
  }));
  if (!response.ok || !response.headers.get("x-request-id") || !response.headers.get("cache-control")?.includes("no-store")) invalid();
  const data = await response.json() as Answer;
  if (data.release_key !== body.expected_release_key) {
    throw new AcademicReleaseMismatchError(body.expected_release_key, data.release_key);
  }
  if (response.headers.get("x-release-id") !== data.release_key
    || response.headers.get("x-source-id") !== data.corpus_checksum
    || data.query_kind !== body.query_kind || !sameTargets(data.query_targets, body.target_ids)
    || data.context?.campaign_ref !== body.campaign_ref || data.context.as_of !== body.as_of
    || data.context.funding_type_ref !== body.funding_type_ref || data.context.quota_type_ref !== body.quota_type_ref
    || data.rule_version !== "seat-aggregation-v3" || !data.status || data.status !== data.aggregation_status
    || !data.completeness || !Array.isArray(data.reasons) || !Array.isArray(data.uncertain_scope)
    || !Array.isArray(data.raw_pools) || data.value !== null
    || !["indeterminate", "unknown", "partial_lower_bound", "not_applicable", "conflict", "invalid_context"].includes(data.status)
    || data.uncertain_scope.some(item => !item.id || !item.reason)
    || (data.query_kind === "pool_capacity" && data.uncertain_scope.some(item => !body.target_ids.includes(item.id)))) invalid();
  return data;
}

function sourceDay(rows: readonly Pool[], campaign: Campaign) {
  // Use the last source observation, never the download date or browser clock.
  const dates = rows.map(pool => pool.observed_at ? Date.parse(pool.observed_at) : NaN);
  if (!dates.every(Number.isFinite)) return null;
  const when = new Date(Math.max(...dates));
  return when.getUTCFullYear() === campaign.year ? when.toISOString().slice(0, 10) : null;
}

export async function reviewAdmissions(
  program: CatalogProgram, campaign: Campaign, data: ProgramAdmissionData, signal: AbortSignal,
): Promise<Partial<Record<Funding, SeatReview>>> {
  if (!db2) return {};
  const offerings = data.offerings.filter(row => row.campaign_key === campaign.external_key);
  const related = selectRelatedPools(program, data.pools.filter(row => row.campaign_key === campaign.external_key), offerings);
  const reviews: Partial<Record<Funding, SeatReview>> = {};
  await Promise.all((["budget", "paid"] as const).map(async (funding) => {
    const rows = related.rows.filter(pool => pool.funding_type === funding);
    if (!rows.length) return;
    const asOf = sourceDay(rows, campaign);
    if (!asOf) return;
    const ids = rows.map(row => row.external_key);
    if (new Set(ids).size !== ids.length || ids.length > 100) invalid();
    const linked = new Set(rows.flatMap(row => [...(row.offering_keys ?? []), ...(row.offering_key ? [row.offering_key] : [])]));
    const targets = offerings.filter(row => linked.has(row.external_key) && row.program_link_status === "exact"
      && row.program_key === program.external_key && (row.shared_program_keys?.length ?? 0) <= 1).map(row => row.external_key);
    const context = {
      expected_release_key: data.releaseKey, campaign_ref: campaign.external_key,
      as_of: asOf, funding_type_ref: funding, quota_type_ref: "general_competition" as const,
    };
    const [capacity, allocation] = await Promise.all([
      evaluate({ ...context, query_kind: "pool_capacity", target_ids: ids }, signal),
      targets.length ? evaluate({ ...context, query_kind: "dedicated_allocation", target_ids: targets }, signal) : null,
    ]);
    if (!sameTargets(capacity.raw_pools.map(p => p.pool_key), ids) || capacity.raw_pools.some(p => (
      p.funding_type !== funding || p.quota_type !== "general_competition"
      || p.pool_capacity !== (rows.find(row => row.external_key === p.pool_key)?.places ?? null)
    ))) invalid();
    reviews[funding] = {
      asOf, poolCount: ids.length,
      scope: capacity.uncertain_scope.some(item => item.reason === "valid_period_unknown") ? "undated"
        : "incomplete",
      distribution: allocation?.reasons.includes("dedicated_distribution_not_stated") ? "not-stated"
        : "unavailable",
    };
  }));
  return reviews;
}
