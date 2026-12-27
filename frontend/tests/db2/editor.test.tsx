import "@testing-library/jest-dom/vitest";
import { cleanup, render, screen, fireEvent, act } from "@testing-library/react";
import { MemoryRouter } from "react-router";
import { afterEach, expect, it, vi } from "vitest";
import Editor from "~/routes/editor";
import { card, change, history, PortalError, type Card } from "@/features/cohorts/api";
import { Subjects } from "@/features/cohorts/plan";

vi.mock("@/features/cohorts/api", async importOriginal => ({
  ...await importOriginal<typeof import("@/features/cohorts/api")>(), card: vi.fn(), change: vi.fn(), history: vi.fn(),
}));
vi.mock("@/widgets/andromeda-navigation/andromeda-header", () => ({ AndromedaHeader: () => null }));

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
  vi.resetAllMocks();
});

const item = (version: string) => ({
  id: "test", release_id: version, name: "Карточка " + version,
  source: { id: "source", locator: "строка " + version, observed_at: "2026-01-01", sha256: "a".repeat(64) },
} as Card);

async function open() {
  vi.mocked(card).mockResolvedValueOnce(item("A"));
  render(<MemoryRouter initialEntries={["/editor?id=test"]}><Editor/></MemoryRouter>);
  fireEvent.click(screen.getByText("Загрузить карточку"));
  await screen.findByText("Карточка A");
}

it("hides the publicly loaded card and its fields after withdrawal without a key", async () => {
  await open();
  vi.mocked(card).mockRejectedValue(new PortalError(404));
  fireEvent.focus(window);
  expect(await screen.findByText(/Карточка недоступна/)).toBeVisible();
  expect(screen.queryByText("Карточка A")).toBeNull();
  expect(screen.queryByDisplayValue("строка A")).toBeNull();
});

it("keeps edits across publication but requires review against the new release", async () => {
  let notify!: () => void;
  vi.stubGlobal("BroadcastChannel", class {
    set onmessage(handler: () => void) { notify = handler; }
    close() {}
  });
  await open();
  fireEvent.change(screen.getByLabelText(/Ключ редактора/), { target: { value: "fixture" } });
  fireEvent.change(screen.getByLabelText("Публичное пояснение"), { target: { value: "Черновик" } });
  vi.mocked(card).mockResolvedValue(item("B"));
  act(() => notify());
  expect(await screen.findByText("Карточка B")).toBeVisible();
  expect(screen.queryByText("Карточка A")).toBeNull();
  expect(screen.getByDisplayValue("Черновик")).toBeVisible();
  expect(screen.getByLabelText("Идентификатор выпуска")).toHaveValue("B");
  expect(screen.getByDisplayValue("строка B")).toBeVisible();
  expect(screen.getByText(/Черновик устарел/)).toBeVisible();
  expect(screen.getByText("Опубликовать уточнение")).toBeDisabled();
  expect(screen.getByText("Снять с публикации")).toBeDisabled();
  fireEvent.click(screen.getByText("Правки сверены с новым выпуском"));
  expect(screen.getByText("Опубликовать уточнение")).toBeEnabled();
  expect(change).not.toHaveBeenCalled();
});

it("refreshes on a write conflict and preserves the edited locator through an unavailable release", async () => {
  await open();
  fireEvent.change(screen.getByLabelText(/Ключ редактора/), { target: { value: "fixture" } });
  fireEvent.change(screen.getByLabelText("Уточнённая координата источника"), { target: { value: "Правка" } });
  fireEvent.change(screen.getByLabelText("Публичное пояснение"), { target: { value: "Текст" } });
  vi.mocked(change).mockRejectedValueOnce(new PortalError(409));
  vi.mocked(card).mockRejectedValueOnce(new PortalError(404));
  fireEvent.click(screen.getByText("Опубликовать уточнение"));
  expect(await screen.findByText(/Карточка недоступна/)).toBeVisible();
  expect(screen.queryByDisplayValue("Правка")).toBeNull();
  expect(screen.queryByText("Опубликовать уточнение")).toBeNull();
  fireEvent.click(screen.getByText("Сохранить в этой вкладке"));
  expect(screen.queryByText("Вернуть черновик")).toBeNull();
  expect(screen.queryByDisplayValue("Правка")).toBeNull();
  fireEvent.click(screen.getByText("Удалить копию"));
  expect(screen.queryByText("Удалить копию")).toBeNull();
  vi.mocked(card).mockResolvedValueOnce(item("B"));
  fireEvent.focus(window);
  expect(await screen.findByDisplayValue("Правка")).toBeVisible();
  expect(screen.getByDisplayValue("Текст")).toBeVisible();
  expect(screen.getByText("Опубликовать уточнение")).toBeDisabled();
});

it("pins a submitted history default to its release when the live card changes", async () => {
  await open();
  fireEvent.change(screen.getByLabelText(/Ключ редактора/), { target: { value: "fixture" } });
  const release = screen.getByLabelText("Идентификатор выпуска");
  expect(release).toHaveValue("A");
  vi.mocked(history).mockResolvedValue({ ...item("A"), admission: [] });
  fireEvent.click(screen.getByText("Открыть историю"));
  await screen.findByText("Исторический выпуск");
  vi.mocked(card).mockResolvedValue(item("B"));
  fireEvent.focus(window);
  await screen.findByText("Карточка B");
  expect(await screen.findByText("Карточка A")).toBeVisible();
  expect(release).toHaveValue("A");
  expect(vi.mocked(history).mock.calls.every(([, version]) => version === "A")).toBe(true);
  fireEvent.change(release, { target: { value: "C" } });
  expect(screen.queryByText("Исторический выпуск")).toBeNull();
  fireEvent.click(screen.getByText("Загрузить карточку"));
  await screen.findByDisplayValue("B");
});

it("distinguishes all five scopes independently of group membership", () => {
  const elements = ["mandatory", "optional", "plan_required", "unknown", "choice", "optional"].map((scope, index) => ({
    scope, kind: "item", locator: String(index), title: "Тема " + index, terms: [],
    group_key: index === 5 ? "G" : null, parent_locator: null, selectable: false,
  }));
  render(<Subjects plan={{ id: "fixture", career: [], choice_groups: [], elements }}/>);
  for (const [i, label] of ["обязательная часть", "факультатив", "обязательно по плану", "обязательность не указана", "по выбору", "факультатив · группа выбора G"].entries()) {
    expect(screen.getByText(new RegExp("Тема " + i + " · " + label))).toBeVisible();
  }
});

async function conflict() {
  let notify!: () => void;
  vi.stubGlobal("BroadcastChannel", class {
    set onmessage(handler: () => void) { notify = handler; }
    close() {}
  });
  await open();
  fireEvent.change(screen.getByLabelText(/Ключ редактора/), { target: { value: "temporary-input" } });
  fireEvent.change(screen.getByLabelText("Публичное пояснение"), { target: { value: "Оставить для проверки" } });
  vi.mocked(card).mockResolvedValue(item("B"));
  act(() => notify());
  await screen.findByText(/Черновик устарел/);
}

it("restores only explicitly saved public edits and requires comparison after reload", async () => {
  sessionStorage.clear();
  await conflict();
  expect(sessionStorage.length).toBe(0);
  fireEvent.click(screen.getByText("Сохранить в этой вкладке"));
  const value = sessionStorage.getItem(sessionStorage.key(0)!)!;
  expect(JSON.parse(value)).toEqual({ base: "A", note: "Оставить для проверки" });
  cleanup();
  render(<MemoryRouter initialEntries={["/editor?id=else"]}><Editor/></MemoryRouter>);
  fireEvent.click(screen.getByText("Загрузить карточку"));
  await screen.findByText("Карточка B");
  expect(screen.queryByText("Вернуть черновик")).toBeNull();
  cleanup();
  render(<MemoryRouter initialEntries={["/editor?id=test"]}><Editor/></MemoryRouter>);
  fireEvent.click(screen.getByText("Загрузить карточку"));
  fireEvent.click(await screen.findByText("Вернуть черновик"));
  expect(screen.getByLabelText(/Ключ редактора/)).toHaveValue("");
  expect(screen.getByLabelText("Публичное пояснение")).toHaveValue("Оставить для проверки");
  expect(screen.getByLabelText("Уточнённая координата источника")).toHaveValue("строка B");
  expect(screen.getByText(/Черновик устарел/)).toBeVisible();
  fireEvent.change(screen.getByLabelText(/Ключ редактора/), { target: { value: "temporary-input" } });
  expect(screen.getByText("Опубликовать уточнение")).toBeDisabled();
  fireEvent.click(screen.getByText("Сбросить правки"));
  expect(sessionStorage.length).toBe(0);
  expect(screen.getByLabelText("Публичное пояснение")).toHaveValue("");
  expect(change).not.toHaveBeenCalled();
});

it("retains the unsent draft when storage is disabled", async () => {
  await conflict();
  vi.stubGlobal("sessionStorage", { setItem: () => { throw new Error("disabled"); } });
  fireEvent.click(screen.getByText("Сохранить в этой вкладке"));
  expect(await screen.findByText(/Не удалось сохранить черновик/)).toBeVisible();
  expect(screen.getByDisplayValue("Оставить для проверки")).toBeVisible();
  expect(screen.getByText("Опубликовать уточнение")).toBeDisabled();
});
