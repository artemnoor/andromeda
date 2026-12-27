import "@testing-library/jest-dom/vitest";
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { MemoryRouter } from "react-router";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { ProfTestPage } from "@/features/prof-test/prof-test-page";
import { ResultShareError } from "@/features/prof-test/result-share";

const { save, resolve, download } = vi.hoisted(() => ({ save: vi.fn(), resolve: vi.fn(), download: vi.fn() }));
vi.mock("@/shared/api/client", async original => ({
  ...await original<typeof import("@/shared/api/client")>(), getActiveRelease: async () => ({ release_key: "fixture" }),
}));
vi.mock("@/features/prof-test/result-share", async original => ({
  ...await original<typeof import("@/features/prof-test/result-share")>(),
  saveProfTestResult: save, resolveProfTestResult: resolve,
}));
vi.mock("@/features/prof-test/api", () => ({
  loadProfTestAdmissionStatus: async () => ({ status: "unavailable", requirementsByDirection: new Map() }),
  loadProfTestData: async () => {
    const program = { name: "Программа", code: "01", external_key: "program", departments: [] };
    const activity = { lecture_hours: 1 };
    return {
      releaseKey: "fixture", programs: [program], categories: [], totalCurriculumRows: 1,
      assignedRows: 1, reviewRows: 1, unavailableProgramCount: 0,
      profiles: [{ program, plan: {}, assignedRows: 1, assignedHours: 10, categoryShares: new Map(),
        activityShares: activity, maxActivityShares: activity }],
    };
  },
}));
vi.mock("@/features/prof-test/prof-test-report", () => ({
  profTestReport: async (_data: unknown, _answers: unknown, _ranked: unknown, link: string) => ({ link }),
}));
vi.mock("@/shared/sharing/download-report", () => ({ downloadReport: download }));
vi.mock("@/widgets/andromeda-navigation/andromeda-header", () => ({ AndromedaHeader: () => null }));

const create = "Создать ссылку на час";
const label = "Ссылка на сохранённый результат";
const qr = /QR-код со ссылкой/;
async function click(text: string) {
  await act(async () => { fireEvent.click(screen.getByText(text)); });
}
function link() {
  return (screen.getByLabelText(label) as HTMLInputElement).value;
}

beforeEach(async () => {
  vi.useFakeTimers();
  HTMLElement.prototype.scrollIntoView = vi.fn();
  vi.stubGlobal("matchMedia", () => ({ matches: true, addEventListener: vi.fn(), removeEventListener: vi.fn() }));
  save.mockResolvedValue("created");
  resolve.mockImplementation(async () => save.mock.calls.at(-1)?.[1]);
  await act(async () => { render(<MemoryRouter><ProfTestPage /></MemoryRouter>); });
  await click("Пока трудно выбрать");
  await click("Продолжить");
  await click("Слушать и разбираться");
  await click("Продолжить");
  await click("Продолжить");
  await click(create);
  expect(screen.getByAltText(qr)).toBeVisible();
});
afterEach(() => {
  cleanup();
  Reflect.deleteProperty(HTMLElement.prototype, "scrollIntoView");
  vi.useRealTimers();
  vi.unstubAllGlobals();
  sessionStorage.clear();
  localStorage.clear();
});

it("retires the creator's QR and PDF link after an hour even if a check is pending", async () => {
  const original = link();
  await act(() => vi.advanceTimersByTimeAsync(3_599_000));
  expect(link()).toEqual(original);
  resolve.mockReturnValue(new Promise(() => {}));
  await act(() => vi.advanceTimersByTimeAsync(1_000));
  expect(screen.queryByLabelText(label)).toBeNull();
  expect(screen.queryByAltText(qr)).toBeNull();
  expect(screen.getByText("Лучшие совпадения")).toBeVisible();
  expect(save).toHaveBeenCalledOnce();
  await click("Скачать PDF");
  expect(download).toHaveBeenCalledWith({ link: "" });
  resolve.mockImplementation(async () => save.mock.calls.at(-1)?.[1]);
  await click(create);
  expect(link()).not.toEqual(original);
  expect(save).toHaveBeenCalledTimes(2);
});

it("keeps a valid link on return and stops sharing a revoked one without losing answers", async () => {
  const original = link();
  await act(async () => { window.dispatchEvent(new Event("focus")); });
  expect(link()).toBe(original);
  await click("Скачать PDF");
  expect(download.mock.calls.at(-1)?.[0]).toEqual({ link: original });
  await click("Скопировать ссылку");
  expect(screen.getByText(/Ссылка (скопирована|выделена)/)).toBeVisible();
  resolve.mockRejectedValue(new ResultShareError("result_not_found", "gone", 404));
  await act(() => vi.advanceTimersByTimeAsync(30_000));
  expect(screen.queryByAltText(qr)).toBeNull();
  expect(screen.queryByLabelText(label)).toBeNull();
  expect(screen.queryByText(/Ссылка (скопирована|выделена)/)).toBeNull();
  expect(screen.getByText(create)).toBeVisible();
  expect(save).toHaveBeenCalledOnce();
});

it("recovers the same link after a temporary failure without another save", async () => {
  const original = link();
  resolve.mockRejectedValueOnce(new ResultShareError("result_quota", "busy", 429));
  await act(async () => { window.dispatchEvent(new Event("focus")); });
  expect(screen.queryByLabelText(label)).toBeNull();
  expect(screen.queryByAltText(qr)).toBeNull();
  await click("Проверить ссылку");
  expect(link()).toEqual(original);
  expect(save).toHaveBeenCalledOnce();
});

it("omits a link revoked while the PDF renderer is waiting for fonts", async () => {
  const original = link();
  let finish!: () => void;
  let rendered: string | undefined;
  download.mockImplementationOnce(async (report: { link: string }) => {
    expect(report.link).toBe(original);
    await new Promise<void>(done => { finish = done; });
    rendered = report.link;
  });
  await click("Скачать PDF");
  resolve.mockRejectedValue(new ResultShareError("result_not_found", "gone", 404));
  await act(() => vi.advanceTimersByTimeAsync(30_000));
  await act(async () => finish());
  expect(rendered).toBe("");
  expect(save).toHaveBeenCalledOnce();
});

it("does not restore the old QR after a delayed check finishes behind a revocation", async () => {
  let finish!: () => void;
  resolve.mockImplementationOnce(() => new Promise(done => {
    finish = () => done(save.mock.calls[0]?.[1]);
  }));
  await act(() => vi.advanceTimersByTimeAsync(30_000));
  resolve.mockRejectedValueOnce(new ResultShareError("result_not_found", "gone", 404));
  await act(async () => { window.dispatchEvent(new Event("focus")); });
  await act(async () => finish());
  expect(screen.queryByAltText(qr)).toBeNull();
  expect(screen.getByText(create)).toBeVisible();
  expect(save).toHaveBeenCalledOnce();
});

it("bounds an existing save by the original attempt after a lost response", async () => {
  await act(() => vi.advanceTimersByTimeAsync(3_600_000));
  save.mockRejectedValueOnce(new ResultShareError("request_timeout", "lost"));
  await click(create);
  await act(() => vi.advanceTimersByTimeAsync(3_590_000));
  save.mockResolvedValueOnce("existing");
  await click("Повторить сохранение");
  expect(save.mock.calls.at(-1)?.[0]).toBe(save.mock.calls.at(-2)?.[0]);
  expect(screen.getByAltText(qr)).toBeVisible();
  let reject!: (error: Error) => void;
  resolve.mockImplementationOnce(() => new Promise((_, fail) => { reject = fail; }));
  await act(() => vi.advanceTimersByTimeAsync(10_001));
  expect(screen.queryByAltText(qr)).toBeNull();
  await act(async () => reject(new ResultShareError("result_not_found", "gone", 404)));
  expect(screen.getByText(create)).toBeVisible();
});

it("stops offering retries after the original hour when the response was lost", async () => {
  await act(() => vi.advanceTimersByTimeAsync(3_600_000));
  save.mockRejectedValueOnce(new ResultShareError("request_timeout", "lost"));
  await click(create);
  await act(() => vi.advanceTimersByTimeAsync(3_600_000));
  expect(screen.queryByText("Повторить сохранение")).toBeNull();
  expect(screen.getByText(/С первой попытки прошёл час/)).toBeVisible();
  expect(save).toHaveBeenCalledTimes(2);
});

it("does not copy a link removed since the last poll", async () => {
  const writeText = vi.fn();
  const clipboard = Object.getOwnPropertyDescriptor(navigator, "clipboard");
  Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText } });
  try {
    resolve.mockRejectedValue(new ResultShareError("result_not_found", "gone", 404));
    await click("Скопировать ссылку");
    expect(writeText).not.toHaveBeenCalled();
    expect(screen.queryByAltText(qr)).toBeNull();
  } finally {
    if (clipboard) Object.defineProperty(navigator, "clipboard", clipboard);
    else Reflect.deleteProperty(navigator, "clipboard");
  }
});

it("exports without a removed link before the next poll", async () => {
  resolve.mockRejectedValue(new ResultShareError("result_not_found", "gone", 404));
  await click("Скачать PDF");
  expect(download).toHaveBeenCalledWith({ link: "" });
  expect(screen.queryByAltText(qr)).toBeNull();
});
