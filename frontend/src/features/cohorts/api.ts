import createClient from "openapi-fetch";
import type { components, paths } from "@/shared/api/schema.db2";

type Schemas = components["schemas"];
export type Summary = Schemas["Summary"];
export type Card = Schemas["Card"];
export type Evaluation = Schemas["Evaluation"];
export type Catalog = Schemas["PortalCatalog"];
export type Correction = Schemas["Correction"];
export type Receipt = Schemas["Mutation"];
export type Withdrawal = Schemas["Withdrawal"];
export type Choices = Record<string, string[]>;

export class PortalError extends Error {
  constructor(public status: number) {
    super(({
      401: "Нужен действующий ключ доступа.",
      403: "Нет права на это действие.",
      404: "Карточка недоступна в этом выпуске.",
      409: "Выпуск изменился или команда уже использована. Обновите страницу.",
      422: "Проверьте значения полей и выбранные дисциплины.",
      429: "Слишком много запросов. Повторите позже.",
    } as Record<number, string>)[status] ?? "Сервис недоступен. Повторите запрос.");
  }
}

export function message(error: unknown) {
  return error instanceof PortalError ? error.message : "Не удалось получить подтверждённые данные. Повторите запрос.";
}

const client = createClient<paths>({ baseUrl: "", cache: "no-store", credentials: "omit", redirect: "error", referrerPolicy: "no-referrer" });

export function verify<T extends { release_id: string }>(result: { response: Response; data?: T }, expected?: string) {
  const { response, data } = result;
  if (!response.ok) throw new PortalError(response.status);
  if (!data || !data.release_id || response.headers.get("X-DB-Mode") !== "db2"
    || !response.headers.get("X-Source-Id") || response.headers.get("X-Release-Id") !== data.release_id) {
    throw new PortalError(502);
  }
  const declared = "source" in data ? (data.source as Card["source"]).sha256
    : "manifest_sha256" in data ? data.manifest_sha256 : null;
  if (declared !== null && response.headers.get("X-Source-Id") !== declared) throw new PortalError(502);
  if (expected !== undefined && !sameRelease(expected, data.release_id)) throw new PortalError(409);
  return data;
}

// The UUID routes accept alternate spellings and return a canonical UUID.
// Only the expected input may vary. Source and response headers must still match exactly.
function sameRelease(expected: string, actual: string): boolean {
  if (expected === actual) return true;
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(actual)) return false;
  if (expected.startsWith("urn:uuid:")) return expected.slice(9).toLowerCase() === actual;
  const lower = expected.toLowerCase();
  return lower === actual || lower === "{" + actual + "}" || lower === actual.replaceAll("-", "");
}

export function firstPage(params: URLSearchParams) {
  const clean = new URLSearchParams(params);
  clean.delete("after");
  clean.delete("expected_release_id");
  return clean;
}

export function pageParams(params: URLSearchParams, after: string, release: string) {
  const next = firstPage(params);
  next.set("after", after);
  next.set("expected_release_id", release);
  return next;
}

export async function catalog(params: URLSearchParams, signal: AbortSignal, limit = 20): Promise<Catalog> {
  const q = params.get("q")?.trim();
  const organization = params.get("organization");
  const year = params.get("year");
  const after = params.get("after");
  const expected = params.get("expected_release_id");
  if ((after !== null || expected !== null) && (!after || !expected)) throw new PortalError(422);
  const query = { limit, ...(after && expected && { after, expected_release_id: expected }), ...(q && { q }), ...(organization && { organization }), ...(year && { year: Number(year) }) };
  const page = verify(await client.GET("/api/v2/programs", { params: { query }, signal }), expected ?? undefined);
  const ids = new Set(page.items.map(item => item.id));
  if (page.items.length > limit || ids.size !== page.items.length || (after && ids.has(after))
    || (page.next_after !== null && (!page.next_after || page.next_after !== page.items.at(-1)?.id))) {
    throw new PortalError(502);
  }
  if (page.items.some(item => item.release_id !== page.release_id)) throw new PortalError(409);
  return page;
}

export async function card(id: string, signal: AbortSignal): Promise<Card> {
  const record = verify(await client.GET("/api/v2/programs/{id}", { params: { path: { id } }, signal }));
  if (record.id !== id) throw new PortalError(502);
  return record;
}

export async function compare(ids: string[], signal: AbortSignal): Promise<Card[]> {
  const cards = await Promise.all(ids.map(id => card(id, signal)));
  if (new Set(cards.map(item => item.release_id)).size > 1) throw new PortalError(409);
  return cards;
}

export async function evaluate(item: Card, choices: Choices, signal: AbortSignal): Promise<Evaluation> {
  const result = verify(await client.POST("/api/v2/programs/{id}/evaluate", {
    params: { path: { id: item.id } }, body: { release_id: item.release_id, choices }, signal,
  }), item.release_id);
  if (result.id !== item.id || result.source.sha256 !== item.source.sha256) throw new PortalError(502);
  return result;
}

const auth = (token: string) => ({ Authorization: "Bearer " + token.trim() });

export async function history(id: string, release_id: string, token: string, signal: AbortSignal): Promise<Card> {
  const record = verify(await client.GET("/api/v2/programs/{id}/history/{release_id}", {
    params: { path: { id, release_id } }, headers: auth(token), signal,
  }), release_id);
  if (record.id !== id) throw new PortalError(502);
  return record;
}

export async function withdrawal(id: string, release_id: string, token: string, signal: AbortSignal): Promise<Withdrawal> {
  const response = await client.GET("/api/v2/programs/{id}/history/{release_id}/withdrawal", {
    params: { path: { id, release_id } }, headers: auth(token), signal,
  });
  const record = verify(response, release_id);
  const headers = response.response.headers;
  if (record.id !== id || headers.get("X-Source-Id") !== record.source_sha256 ||
      !headers.get("X-Request-Id") || !headers.get("Cache-Control")?.includes("no-store") ||
      !(record.reason_status === "recorded" && record.reason?.trim() ||
        record.reason_status === "legacy_unknown" && record.reason === null)) throw new PortalError(502);
  return record;
}

export async function evaluateHistory(item: Card, token: string, choices: Choices, signal: AbortSignal): Promise<Evaluation> {
  const result = verify(await client.POST("/api/v2/programs/{id}/history/{release_id}/evaluate", {
    params: { path: { id: item.id, release_id: item.release_id } }, headers: auth(token), body: { choices }, signal,
  }), item.release_id);
  if (result.id !== item.id || result.source.sha256 !== item.source.sha256) throw new PortalError(502);
  return result;
}

export async function change(item: Card, token: string, command_id: string, action: Correction | { reason: string }): Promise<Receipt> {
  const request = {
    params: { path: { id: item.id } }, headers: auth(token), signal: AbortSignal.timeout(15000),
    body: { expected_release_id: item.release_id, command_id },
  };
  const publishing = !("reason" in action);
  const result = publishing
    ? verify(await client.POST("/api/v2/programs/{id}/publish", { ...request, body: { ...request.body, correction: action } }))
    : verify(await client.POST("/api/v2/programs/{id}/revoke", { ...request, body: { ...request.body, reason: action.reason } }));
  if (result.id !== item.id || result.action !== (publishing ? "publish" : "revoke")) throw new PortalError(502);
  return result;
}
