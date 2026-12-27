import "@testing-library/jest-dom/vitest";
import { cleanup, render, screen, act } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";
import { catalog, firstPage, pageParams, verify, PortalError, type Card } from "@/features/cohorts/api";
import { Coverage } from "@/features/cohorts/common";
import { EntranceExams } from "@/features/cohorts/entrance-exams";
import { Subjects } from "@/features/cohorts/plan";
import { academicProof, db2, requireDB2 } from "@/shared/api/mode";
import { useLive } from "@/features/cohorts/use-live";

const release = "00000000-0000-4000-8000-000000000001";
const digest = "f".repeat(64);
const data = { release_id: release, source: { sha256: digest } };
function response(releaseId = release, source = digest, mode = "db2") {
  return new Response(null, { headers: { "X-DB-Mode": mode, "X-Source-Id": source, "X-Release-Id": releaseId } });
}

afterEach(cleanup);

describe("published DB2 browser contract", () => {
  it("preserves filters and resets both continuation parameters together", () => {
    const filters = new URLSearchParams({ q: "09.03.04", organization: "nn", year: "2025" });
    const next = pageParams(filters, "key", release);
    expect(next.get("after")).toBe("key");
    expect(next.get("expected_release_id")).toBe(release);
    expect(firstPage(next).toString()).toBe(filters.toString());
    expect(filters.has("after")).toBe(false);
  });

  it.each(["after=key", "expected_release_id=release", "after=&expected_release_id=release"])(
    "rejects an incomplete continuation before network access (%s)", async search => {
      await expect(catalog(new URLSearchParams(search), new AbortController().signal)).rejects.toMatchObject({ status: 422 });
    },
  );

  const canonical = "ab123456-abcd-4567-8123-123456789abc";
  const packed = canonical.replaceAll("-", "");
  const published = { ...data, release_id: canonical };

  it.each([canonical.toUpperCase(), packed, packed.toUpperCase(), "{" + canonical + "}",
    "urn:uuid:" + canonical.toUpperCase()])("accepts alternate input for the same UUID (%s)", expected => {
    expect(verify({ response: response(canonical), data: published }, expected)).toBe(published);
  });

  it.each([canonical.slice(0, -1) + "D", "{" + canonical, canonical.replace("-", ""),
    "URN:UUID:" + canonical, "urn:uuid:" + packed, "{" + packed + "}",
    "urn:uuid:" + canonical + "x", "urn:uuid:{" + canonical + "}"])("keeps a different or malformed expected release distinct (%s)", expected => {
    expect(() => verify({ response: response(canonical), data: published }, expected))
      .toThrow(expect.objectContaining({ status: 409 }));
  });

  it("still compares the server release header to the body byte for byte", () => {
    expect(() => verify({ response: response(canonical.toUpperCase()), data: published }, canonical.toUpperCase()))
      .toThrow(expect.objectContaining({ status: 502 }));
  });

  it("never folds opaque identifiers", () => {
    expect(() => verify({ response: response("Abc"), data: { ...data, release_id: "Abc" } }, "abc"))
      .toThrow(expect.objectContaining({ status: 409 }));
  });

  it("binds the body to its release and source", () => {
    expect(verify({ response: response(), data }, release)).toBe(data);
    expect(() => verify({ response: response(), data }, "other")).toThrow(PortalError);
    expect(() => verify({ response: response("other"), data })).toThrow(PortalError);
    expect(() => verify({ response: response(release, "other"), data })).toThrow(PortalError);
    expect(() => verify({ response: response(release, digest, "db1"), data })).toThrow(PortalError);
    expect(() => verify({ response: new Response(), data })).toThrow(PortalError);
    expect(() => verify({ response: new Response(null, { status: 404 }), data })).toThrow(PortalError);
  });

  it("also binds catalog manifests", () => {
    const page = { release_id: release, manifest_sha256: digest };
    expect(() => verify({ response: response(release, "other"), data: page })).toThrow(PortalError);
  });

  it("refuses an older response after navigation or a failed replacement", async () => {
    function pending() {
      let resolve!: (value: string) => void;
      const promise = new Promise<string>(done => { resolve = done; });
      return { promise, resolve };
    }
    const late = pending();
    const next = pending();
    function Example({ load }: { load: () => Promise<string> }) {
      const result = useLive(load);
      return <p>{result?.value ?? result?.error ?? "loading"}</p>;
    }
    const view = render(<Example load={() => late.promise}/>);
    view.rerender(<Example load={() => next.promise}/>);
    await act(async () => next.resolve("current"));
    expect(screen.getByText("current")).toBeVisible();
    await act(async () => late.resolve("old"));
    expect(screen.queryByText("old")).toBeNull();
    view.rerender(<Example load={async () => { throw new PortalError(404); }}/>);
    expect(screen.queryByText("current")).toBeNull();
    expect(await screen.findByText(/Карточка недоступна/)).toBeVisible();
  });

  it("executes under the DB2 flag and never accepts a successful legacy response", () => {
    expect(db2).toBe(true);
    expect(() => requireDB2(response(release, digest, "db1"))).toThrow();
    expect(() => requireDB2(response())).not.toThrow();
    expect(() => requireDB2(response("other-release"))).toThrow();
  });

  it("pins the compatibility source as well as the release across requests", () => {
    const proof = academicProof();
    proof.headers(response());
    proof.verify({ release_key: release, source_bundle_sha256: digest });
    expect(() => proof.headers(response("new-release"))).toThrow();
    expect(() => proof.headers(response(release, "b".repeat(64)))).toThrow();
    expect(() => proof.verify({ release_key: "new-release", source_bundle_sha256: digest })).toThrow();
    expect(() => proof.verify({ release_key: release, source_bundle_sha256: "a".repeat(64) })).toThrow();
    expect(() => academicProof().headers(new Response())).toThrow();
  });

  it.each([401, 403, 404, 503])("removes a previously visible result on focus after HTTP %s", async status => {
    let ok = true;
    const load = async () => {
      if (!ok) throw new PortalError(status);
      return "snapshot";
    };
    function View() {
      const result = useLive(load);
      return <p>{result?.value ?? result?.error}</p>;
    }
    render(<View/>);
    expect(await screen.findByText("snapshot")).toBeVisible();
    ok = false;
    await act(async () => { window.dispatchEvent(new Event("focus")); });
    expect(await screen.findByText(new PortalError(status).message)).toBeVisible();
    expect(screen.queryByText("snapshot")).toBeNull();
  });

  it("rechecks a restored page before displaying its old data", async () => {
    let count = 0;
    const load = async () => ++count === 1 ? "snapshot" : new Promise<string>(() => {});
    function View() {
      const result = useLive(load);
      return <p>{result?.value ?? "revalidating"}</p>;
    }
    render(<View/>);
    expect(await screen.findByText("snapshot")).toBeVisible();
    await act(async () => { window.dispatchEvent(new PageTransitionEvent("pageshow", { persisted: true })); });
    expect(await screen.findByText("revalidating")).toBeVisible();
    expect(screen.queryByText("snapshot")).toBeNull();
  });

  it("separates entry bases and shows uncertain minima independently of the slot", () => {
    render(<EntranceExams entry={{ year: 2026, statement: "Тест",
      source: { id: "fixture", sha256: digest, locator: "строка 1", observed_at: "2026-01-01", url: "https://example.test/" },
      exams: [
        { basis: "СОО", funding: "Б", slot: 1, subject: "Предмет A", minimum_state: "known", minimum: 0, applicability: "documented" },
        { basis: "СОО", funding: "К", slot: 1, subject: "Предмет B", minimum_state: "unknown", minimum: null, applicability: "limited" },
        { basis: "СПО", funding: null, slot: null, subject: "Предмет C", minimum_state: "known", minimum: 45, applicability: "conflicting" },
        { basis: "СПО", funding: null, slot: null, subject: "Предмет D", minimum_state: "not_applicable", minimum: null, applicability: "documented" },
      ],
    }}/>);
    act(() => screen.getByText("Предметы и минимумы").click());
    expect(screen.getAllByRole("table")).toHaveLength(2);
    expect(screen.getByText("СОО · 2026 · fixture")).toBeVisible();
    expect(screen.getByText("СПО · 2026 · fixture")).toBeVisible();
    expect(screen.getByText("0")).toBeVisible();
    expect(screen.getByText("Нет сведений")).toBeVisible();
    expect(screen.getByText("45")).toBeVisible();
    expect(screen.getByText("Не применяется")).toBeVisible();
    expect(screen.getByText("Противоречие")).toBeVisible();
    expect(screen.getByText("Ограниченный охват")).toBeVisible();
  });

  it("labels the demonstration extract distinctly", () => {
    render(<Coverage item={{ coverage: "excerpt" } as Card}/>);
    expect(screen.getByText(/только часть учебного плана/)).toBeVisible();
  });

  it("distinguishes zero, unknown and not applicable semester values", () => {
    const plan: NonNullable<Card["plan"]> = {
      id: "fixture", career: [], choice_groups: [],
      elements: [{ locator: "line1", title: "Тест", kind: "item", scope: "required",
        group_key: null, parent_locator: null, selectable: false,
        terms: [{ semester: 1, control_state: "unknown", controls: [], quantities: [
          { measure: "hours", state: "known", value: 0, unit: "academic_hour" },
          { measure: "credits", state: "unknown", value: null, unit: "ZET" },
          { measure: "laboratory", state: "not_applicable", value: null, unit: "academic_hour" },
        ] }],
      }],
    };
    render(<Subjects plan={plan}/>);
    expect(screen.getByText("Часы · 0 ак. ч.")).toBeInTheDocument();
    expect(screen.getByText("Зачётные единицы · нет сведений")).toBeInTheDocument();
    expect(screen.getByText("laboratory · не применяется")).toBeInTheDocument();
  });
});
