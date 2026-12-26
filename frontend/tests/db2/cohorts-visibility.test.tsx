import "@testing-library/jest-dom/vitest";
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { MemoryRouter } from "react-router";
import { afterEach, expect, it, vi } from "vitest";
import { card, evaluate, history, PortalError, type Card, type Evaluation } from "@/features/cohorts/api";
import { useLive } from "@/features/cohorts/use-live";
import { AcademicGuard } from "@/features/cohorts/common";
import { getActiveRelease } from "@/shared/api/client";
import Cohort from "~/routes/cohort";
import Editor from "~/routes/editor";

vi.mock("@/features/cohorts/api", async importOriginal => ({
  ...await importOriginal<typeof import("@/features/cohorts/api")>(),
  card: vi.fn(), history: vi.fn(), evaluate: vi.fn(),
}));
vi.mock("@/shared/api/client", () => ({ getActiveRelease: vi.fn() }));
vi.mock("@/widgets/andromeda-navigation/andromeda-header", () => ({ AndromedaHeader: () => null }));

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  vi.resetAllMocks();
});

function pending<T = string>() {
  let resolve!: (value: T) => void;
  let reject!: (error: Error) => void;
  const promise = new Promise<T>((done, fail) => { resolve = done; reject = fail; });
  return { promise, resolve, reject };
}

function view() {
  const load = vi.fn<(signal: AbortSignal) => Promise<string>>().mockResolvedValueOnce("published");
  function Example() {
    const result = useLive(load);
    return <p>{result?.value ?? result?.error ?? "checking"}</p>;
  }
  render(<Example/>);
  return load;
}

function visibility(hidden: boolean) {
  vi.spyOn(document, "hidden", "get").mockReturnValue(hidden);
  act(() => { document.dispatchEvent(new Event("visibilitychange")); });
}

const focus = () => act(() => { window.dispatchEvent(new Event("focus")); });

const item = {
  id: "test", release_id: "A", name: "Карточка А", admission: [],
  source: { id: "source", locator: "строка", observed_at: "2026-01-01", sha256: "a".repeat(64) },
  plan: {
    elements: [{ title: "Тема", locator: "1", scope: "choice", terms: [] }],
    choice_groups: [{ key: "g", options: ["1"] }], career: [],
  },
} as unknown as Card;

it("preserves selection for the same card and resets it for a new release", async () => {
  const update = pending<Card>();
  vi.mocked(card).mockResolvedValueOnce(item).mockReturnValueOnce(update.promise)
    .mockResolvedValueOnce({ ...item, release_id: "B" });
  vi.mocked(evaluate).mockResolvedValue({ career: [], status: "locally_compatible" } as unknown as Evaluation);
  render(<MemoryRouter><Cohort/></MemoryRouter>);
  fireEvent.click(await screen.findByRole("checkbox"));
  await screen.findByText(/Внутри групп/);
  visibility(true);
  visibility(false);
  expect(screen.getByText(item.name)).not.toBeVisible();
  expect(screen.queryByRole("checkbox")).toBeNull();
  await act(async () => update.resolve({ ...item }));
  expect(screen.getByRole("checkbox")).toBeChecked();
  focus();
  expect(await screen.findByText("B")).toBeVisible();
  expect(screen.getByRole("checkbox")).not.toBeChecked();
});

it("preserves a draft but drops a historical view on a failed check", async () => {
  const update = pending<Card>();
  vi.mocked(card).mockResolvedValueOnce(item).mockReturnValueOnce(update.promise);
  vi.mocked(history).mockResolvedValueOnce(item).mockRejectedValueOnce(new PortalError(403));
  render(<MemoryRouter initialEntries={["/editor?id=test"]}><Editor/></MemoryRouter>);
  fireEvent.click(screen.getByText("Загрузить карточку"));
  fireEvent.change(await screen.findByLabelText("Публичное пояснение"), { target: { value: "Черновик" } });
  fireEvent.change(screen.getByLabelText(/Ключ редактора/), { target: { value: "fixture" } });
  fireEvent.click(screen.getByText("Открыть историю"));
  await screen.findByText("Исторический выпуск");
  focus();
  expect(screen.queryByDisplayValue("Черновик")).toBeNull();
  expect(screen.getByText("Исторический выпуск")).not.toBeVisible();
  await act(async () => update.resolve(item));
  expect(screen.getByDisplayValue("Черновик")).toBeVisible();
  expect(screen.getByText(/Нет права/)).toBeVisible();
  expect(screen.queryByText("Исторический выпуск")).toBeNull();
});

it("keeps academic input hidden during revalidation and removes it on failure", async () => {
  type Release = Awaited<ReturnType<typeof getActiveRelease>>;
  const update = pending<Release>();
  vi.mocked(getActiveRelease).mockResolvedValueOnce({} as Release).mockReturnValueOnce(update.promise)
    .mockRejectedValueOnce(new PortalError(503));
  render(<MemoryRouter><AcademicGuard><input/></AcademicGuard></MemoryRouter>);
  fireEvent.change(await screen.findByRole("textbox"), { target: { value: "Ответ" } });
  focus();
  expect(screen.getByDisplayValue("Ответ")).not.toBeVisible();
  await act(async () => update.resolve({} as Release));
  expect(screen.getByDisplayValue("Ответ")).toBeVisible();
  focus();
  await screen.findByRole("alert");
  expect(screen.queryByDisplayValue("Ответ")).toBeNull();
});

it("hides stale content while focus is verifying a withdrawal in another browser", async () => {
  const load = view();
  await screen.findByText("published");
  const update = pending();
  load.mockReturnValueOnce(update.promise);
  focus();
  expect(screen.getByText("checking")).toBeVisible();
  await act(async () => update.reject(new PortalError(404)));
  expect(screen.getByText(/Карточка недоступна/)).toBeVisible();
  expect(screen.queryByText("published")).toBeNull();
});

it("restarts a pending check after leaving and returning to a visible window", async () => {
  const load = view();
  await screen.findByText("published");
  const late = pending();
  load.mockReturnValueOnce(late.promise).mockRejectedValueOnce(new PortalError(404));
  focus();
  act(() => { window.dispatchEvent(new Event("blur")); });
  focus();
  expect(load.mock.calls[1]![0].aborted).toBe(true);
  await act(async () => late.resolve("old"));
  expect(screen.getByText(/Карточка недоступна/)).toBeVisible();
});

it("aborts pending work on hide and checks visibility even without a focus event", async () => {
  const load = view();
  await screen.findByText("published");
  const late = pending();
  const update = pending();
  load.mockReturnValueOnce(late.promise).mockReturnValueOnce(update.promise);
  focus();
  visibility(true);
  expect(load.mock.calls[1]![0].aborted).toBe(true);
  visibility(false);
  expect(load).toHaveBeenCalledTimes(3);
  expect(screen.getByText("checking")).toBeVisible();
  await act(async () => update.reject(new PortalError(404)));
  await act(async () => late.resolve("old"));
  expect(screen.getByText(/Карточка недоступна/)).toBeVisible();
});

it("coalesces focus after visibility but supersedes that check on publication", async () => {
  let publish!: () => void;
  vi.stubGlobal("BroadcastChannel", class {
    set onmessage(handler: () => void) { publish = handler; }
    close() {}
  });
  const load = view();
  await screen.findByText("published");
  const late = pending();
  load.mockReturnValueOnce(late.promise).mockRejectedValueOnce(new PortalError(404));
  visibility(true);
  visibility(false);
  focus();
  expect(load).toHaveBeenCalledTimes(2);
  await act(async () => publish());
  expect(load.mock.calls[1]![0].aborted).toBe(true);
  await act(async () => late.resolve("old"));
  expect(screen.getByText(/Карточка недоступна/)).toBeVisible();
});
