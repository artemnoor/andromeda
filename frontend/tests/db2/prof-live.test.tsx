import "@testing-library/jest-dom/vitest";
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { MemoryRouter } from "react-router";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { ProfTestPage } from "@/features/prof-test/prof-test-page";
import { ResultShareError, type ResultSnapshot } from "@/features/prof-test/result-share";

const { release, load, resolve } = vi.hoisted(() => ({
  release: vi.fn(), load: vi.fn(), resolve: vi.fn(),
}));
vi.mock("@/shared/api/client", async importOriginal => ({
  ...await importOriginal<typeof import("@/shared/api/client")>(), getActiveRelease: release,
}));
vi.mock("@/features/prof-test/api", () => ({
  loadProfTestData: load, loadProfTestAdmissionStatus: async () => ({}),
}));
vi.mock("@/features/prof-test/result-share", async importOriginal => ({
  ...await importOriginal<typeof import("@/features/prof-test/result-share")>(), resolveProfTestResult: resolve,
}));
vi.mock("@/widgets/andromeda-navigation/andromeda-header", () => ({ AndromedaHeader: () => null }));

const active = { release_key: "fixture" };
const saved: ResultSnapshot = {
  schemaVersion: 1, releaseKey: "fixture", rankedProgramCount: 0, programCount: 0, otherPrograms: [],
  answers: { interests: [], activity: "lecture_hours", avoid: [], comparisons: [] },
  preferences: { interests: [], avoid: [], activity: null }, recommendations: [],
};
const link = "#result=" + "a".repeat(43);

beforeEach(() => {
  vi.useFakeTimers();
  HTMLElement.prototype.scrollIntoView = vi.fn();
  vi.stubGlobal("matchMedia", () => ({ matches: true }));
  vi.spyOn(document, "visibilityState", "get").mockReturnValue("visible");
  release.mockResolvedValue(active);
  resolve.mockResolvedValue(saved);
  load.mockResolvedValue({
    releaseKey: "fixture", programs: [], categories: [], profiles: [], assignedRows: 0,
    totalCurriculumRows: 0, classifiedRows: 0, reviewRows: 0, unavailableProgramCount: 0,
  });
});
afterEach(() => {
  cleanup();
  Reflect.deleteProperty(HTMLElement.prototype, "scrollIntoView");
  vi.useRealTimers();
  vi.unstubAllGlobals();
  sessionStorage.clear();
  localStorage.clear();
  window.history.replaceState(null, "", "/");
});

async function open(hash = "") {
  window.history.replaceState(null, "", "/discover" + hash);
  await act(async () => { render(<MemoryRouter><ProfTestPage /></MemoryRouter>); });
}
function next() {
  fireEvent.click(screen.getByText("Продолжить"));
}
async function answer() {
  await open();
  fireEvent.click(screen.getByText("Пока трудно выбрать"));
  next();
  fireEvent.click(screen.getByText("Не уверен — пропустить"));
  next();
}

it("checks compatibility again before displaying a newly computed result", async () => {
  await answer();
  release.mockResolvedValue({ release_key: "different" });
  await act(async () => next());
  expect(screen.queryByText("Уточним твои интересы")).toBeNull();
  expect(screen.getByRole("alert")).toBeVisible();
});

it("removes a live result when the active release is withdrawn", async () => {
  await answer();
  await act(async () => next());
  expect(screen.getByText("Уточним твои интересы")).toBeVisible();
  release.mockRejectedValue(new Error("withdrawn"));
  await act(() => vi.advanceTimersByTimeAsync(45_000));
  expect(screen.queryByText("Уточним твои интересы")).toBeNull();
  expect(screen.getByRole("alert")).toBeVisible();
  expect(load).toHaveBeenCalledOnce();
});

it("stops showing an expired or revoked saved result on a visible tab", async () => {
  await open(link);
  expect(screen.getByText("Твои рекомендации")).toBeVisible();
  resolve.mockRejectedValue(new ResultShareError("result_not_found", "gone"));
  await act(() => vi.advanceTimersByTimeAsync(45_000));
  expect(screen.queryByText("Твои рекомендации")).toBeNull();
  expect(screen.getByRole("alert")).toHaveTextContent("недействительна");
  expect(resolve).toHaveBeenCalledTimes(2);
  expect(load).not.toHaveBeenCalled();
});

async function visibility(value: DocumentVisibilityState) {
  vi.spyOn(document, "visibilityState", "get").mockReturnValue(value);
  await act(async () => { document.dispatchEvent(new Event("visibilitychange")); });
}

it("holds an interrupted test until confirmation, preserving input on the same release", async () => {
  await open();
  fireEvent.click(screen.getByText("Пока трудно выбрать"));
  await visibility("hidden");
  expect(screen.queryByText("Пока трудно выбрать")).toBeNull();
  await visibility("visible");
  expect(screen.getByText("Пока трудно выбрать").closest("button")).toHaveAttribute("aria-pressed", "true");
  window.dispatchEvent(new Event("pagehide"));
  release.mockRejectedValue(new Error("withdrawn"));
  await act(async () => { window.dispatchEvent(new PageTransitionEvent("pageshow", { persisted: true })); });
  expect(screen.queryByText("Пока трудно выбрать")).toBeNull();
  expect(screen.getByRole("alert")).toBeVisible();
  expect(load).toHaveBeenCalledOnce();
});

it("ignores an older saved resolution after returning to a revoked link", async () => {
  let complete!: (snapshot: ResultSnapshot) => void;
  resolve.mockReturnValueOnce(new Promise<ResultSnapshot>(done => { complete = done; }));
  await open(link);
  await visibility("hidden");
  resolve.mockRejectedValue(new ResultShareError("result_not_found", "gone"));
  await visibility("visible");
  await act(async () => complete(saved));
  expect(screen.queryByText("Твои рекомендации")).toBeNull();
  expect(screen.getByRole("alert")).toHaveTextContent("недействительна");
});

it("limits display even when a refresh hangs, without overlapping polls", async () => {
  await open(link);
  expect(screen.getByText("Твои рекомендации")).toBeVisible();
  resolve.mockReturnValue(new Promise(() => {}));
  await act(() => vi.advanceTimersByTimeAsync(90_000));
  expect(screen.queryByText("Твои рекомендации")).toBeNull();
  expect(screen.getByRole("alert")).toBeVisible();
  expect(resolve).toHaveBeenCalledTimes(2);
});

it("retains a search while the same release is confirmed after a visibility change", async () => {
  await answer();
  await act(async () => next());
  fireEvent.click(screen.getByText("Посмотреть все предпочтения"));
  fireEvent.change(screen.getByRole("searchbox"), { target: { value: "проект" } });
  await visibility("hidden");
  expect(screen.queryByRole("searchbox")).toBeNull();
  await visibility("visible");
  expect(screen.getByRole("searchbox")).toHaveValue("проект");
  expect(load).toHaveBeenCalledOnce();
});

it("checks a saved snapshot against the active release and pauses polling on rejection", async () => {
  release.mockResolvedValue({ release_key: "different" });
  await open(link);
  expect(screen.queryByText("Твои рекомендации")).toBeNull();
  expect(screen.getByRole("alert")).toBeVisible();
  await act(() => vi.advanceTimersByTimeAsync(120_000));
  expect(resolve).toHaveBeenCalledOnce();
});

it("deduplicates restore events and never polls a hidden link", async () => {
  await open(link);
  await visibility("hidden");
  await act(() => vi.advanceTimersByTimeAsync(120_000));
  expect(resolve).toHaveBeenCalledOnce();
  vi.spyOn(document, "visibilityState", "get").mockReturnValue("visible");
  await act(async () => {
    document.dispatchEvent(new Event("visibilitychange"));
    window.dispatchEvent(new PageTransitionEvent("pageshow", { persisted: true }));
  });
  expect(resolve).toHaveBeenCalledTimes(2);
  expect(screen.getByText("Твои рекомендации")).toBeVisible();
});

it("keeps a late resolution from replacing a different fragment", async () => {
  let complete!: (snapshot: ResultSnapshot) => void;
  resolve.mockReturnValueOnce(new Promise<ResultSnapshot>(done => { complete = done; }));
  await open(link);
  resolve.mockRejectedValue(new ResultShareError("result_not_found", "gone"));
  await act(async () => {
    window.history.replaceState(null, "", "/discover#result=" + "b".repeat(43));
    window.dispatchEvent(new Event("popstate"));
    window.dispatchEvent(new Event("hashchange"));
  });
  await act(async () => complete(saved));
  expect(screen.queryByText("Твои рекомендации")).toBeNull();
  expect(screen.getByRole("alert")).toHaveTextContent("недействительна");
  expect(resolve).toHaveBeenCalledTimes(2);
});

it("blocks a foreground result during revalidation and ignores a late poll", async () => {
  await answer();
  await act(async () => next());
  let complete!: (value: typeof active) => void;
  release.mockReturnValueOnce(new Promise<typeof active>(done => { complete = done; }));
  await act(() => vi.advanceTimersByTimeAsync(30_000));
  expect(screen.getByText("Уточним твои интересы")).toBeVisible();
  release.mockRejectedValue(new Error("withdrawn"));
  await act(async () => { window.dispatchEvent(new Event("focus")); });
  await act(async () => complete(active));
  expect(screen.queryByText("Уточним твои интересы")).toBeNull();
  expect(screen.getByRole("alert")).toBeVisible();
  release.mockResolvedValue(active);
  await act(async () => fireEvent.click(screen.getByText("Повторить загрузку")));
  expect(screen.getByText("Уточним твои интересы")).toBeVisible();
  expect(load).toHaveBeenCalledOnce();
});
