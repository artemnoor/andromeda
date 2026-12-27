import { afterEach, expect, it, vi } from "vitest";
import type { ProgramAdmissionData } from "@/features/catalog/admission-model";
import type { CatalogProgram } from "@/features/catalog/model";

const digest = "a".repeat(64);
const program = { external_key: "program", directionCode: "01.03.02", departments: [] } as unknown as CatalogProgram;
const campaign = { external_key: "current", year: 2026, campaign_kind: "admission" };
const pool = {
  campaign_key: "current", offering_keys: ["a"], places: 0, external_key: "zero",
  funding_type: "budget", quota_type: "general_competition", observed_at: "2026-10-03T08:13:59Z",
};
function published(rows: unknown[] = [pool]) {
  return {
    releaseKey: "edition", campaigns: [campaign], pools: rows, offerings: [{
      external_key: "a", program_key: "program", campaign_key: "current", program_link_status: "exact",
    }],
  } as unknown as ProgramAdmissionData;
}

type Post = {
  query_kind: string; target_ids: string[]; as_of: string; campaign_ref: string;
  quota_type_ref: string; funding_type_ref: string; expected_release_key: string;
};

function server(patch: Record<string, unknown> = {}, header: Record<string, string> = {}) {
  const calls: Post[] = [];
  vi.stubGlobal("fetch", vi.fn(async (url: string, init: RequestInit) => {
    expect(url).toBe("/api/v2/admissions/seats");
    expect(init).toMatchObject({ method: "POST", cache: "no-store", credentials: "omit", redirect: "error" });
    const body = JSON.parse(String(init.body)) as Post;
    calls.push(body);
    const { query_kind, target_ids, expected_release_key, ...context } = body;
    const capacity = query_kind === "pool_capacity";
    const status = capacity ? "indeterminate" : "unknown";
    return Response.json({
      context, query_kind, query_targets: target_ids,
      release_key: expected_release_key, corpus_checksum: digest, value: null,
      status, aggregation_status: status, rule_version: "seat-aggregation-v3",
      completeness: "unknown", uncertain_scope: capacity ? target_ids.map(id => ({ id, reason: "valid_period_unknown" })) : [],
      reasons: [capacity ? "no_definite_applicable_allocation" : "dedicated_distribution_not_stated"],
      raw_pools: capacity ? target_ids.map(key => ({
        pool_key: key, funding_type: body.funding_type_ref, quota_type: body.quota_type_ref,
        pool_capacity: key === "zero" ? 0 : null,
      })) : [],
      ...patch,
    }, { headers: {
      "X-DB-Mode": "db2", "X-Source-Id": digest, "X-Release-Id": "edition",
      "X-Request-Id": "request", "Cache-Control": "no-store", ...header,
    } });
  }));
  return calls;
}

async function review(data = published(), enabled = true) {
  vi.stubEnv("VITE_ANDROMEDA_DB2", enabled ? "1" : "0");
  const { reviewAdmissions } = await import("@/features/catalog/seat-review");
  return reviewAdmissions(program, data.campaigns[0]!, data, new AbortController().signal);
}

afterEach(() => {
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
  vi.resetModules();
});

it("checks capacity and dedicated allocations separately in the observed campaign", async () => {
  const calls = server();
  const result = await review(published([
    pool, { ...pool, external_key: "extra", places: null, funding_type: "paid" },
    { ...pool, external_key: "special", quota_type: "special" },
    { ...pool, external_key: "prior", campaign_key: "old" },
  ]));
  const evidence = { asOf: "2026-10-03", scope: "undated", distribution: "not-stated", poolCount: 1 };
  expect(result).toEqual({ budget: evidence, paid: evidence });
  expect(calls).toHaveLength(4);
  for (const [funding, id] of [["budget", "zero"], ["paid", "extra"]]) {
    const context = {
      campaign_ref: campaign.external_key, as_of: "2026-10-03", funding_type_ref: funding,
      quota_type_ref: "general_competition", expected_release_key: "edition",
    };
    expect(calls).toContainEqual({ ...context, query_kind: "pool_capacity", target_ids: [id] });
    expect(calls).toContainEqual({ ...context, query_kind: "dedicated_allocation", target_ids: ["a"] });
  }
});

it("does not interpret a shared offering as a personal allocation", async () => {
  const data = published();
  const calls = server();
  const result = await review({
    ...data, offerings: [{ ...data.offerings[0]!, shared_program_keys: ["program", "other"] }],
  });
  expect(result.budget?.distribution).toBe("unavailable");
  expect(calls.map(call => call.query_kind)).toEqual(["pool_capacity"]);
});

it("does not ask about seats in legacy mode", async () => {
  const calls = server();
  expect(await review(published(), false)).toEqual({});
  expect(calls).toHaveLength(0);
});

it.each([null, "2024-12-31", "invalid"])("never substitutes today's date for %s", async observed_at => {
  const calls = server();
  expect(await review(published([{ ...pool, observed_at }]))).toEqual({});
  expect(calls).toHaveLength(0);
});

it("refuses duplicate targets before posting", async () => {
  const calls = server();
  await expect(review(published([pool, pool]))).rejects.toThrow();
  expect(calls).toHaveLength(0);
});

it.each([
  ["release", { release_key: "withdrawn" }],
  ["source", { corpus_checksum: "b".repeat(64) }],
  ["targets", { query_targets: ["other"] }],
  ["context", { context: { campaign_ref: "old" } }],
  ["unreviewed exact value", { value: 0, status: "exact", aggregation_status: "exact" }],
  ["missing uncertainty", { uncertain_scope: null }],
  ["foreign uncertainty", { uncertain_scope: [{ id: "other", reason: "valid_period_unknown" }] }],
  ["missing raw pool", { raw_pools: [] }],
  ["zero changed to unknown", { raw_pools: [{
    pool_key: "zero", pool_capacity: null, funding_type: "budget", quota_type: "general_competition",
  }] }],
] as const)("rejects an inconsistent %s", async (_, patch) => {
  server(patch);
  await expect(review()).rejects.toThrow();
});

it.each(["X-Request-Id", "X-Release-Id", "X-Source-Id", "X-DB-Mode", "Cache-Control"])(
  "requires %s on every response", async header => {
    server({}, { [header]: "" });
    await expect(review()).rejects.toThrow();
  },
);
