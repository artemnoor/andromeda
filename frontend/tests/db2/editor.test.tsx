import "@testing-library/jest-dom/vitest";
import { cleanup, render, screen, fireEvent, act } from "@testing-library/react";
import { MemoryRouter } from "react-router";
import { afterEach, expect, it, vi } from "vitest";
import Editor from "~/routes/editor";
import { card, change, history, withdrawal, type Withdrawal, PortalError, type Card } from "@/features/cohorts/api";
import { Subjects } from "@/features/cohorts/plan";

vi.mock("@/features/cohorts/api", async importOriginal => ({
  ...await importOriginal<typeof import("@/features/cohorts/api")>(), card: vi.fn(), change: vi.fn(), history: vi.fn(), withdrawal: vi.fn(),
}));
vi.mock("@/widgets/andromeda-navigation/andromeda-header", () => ({ AndromedaHeader: () => null }));

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
  sessionStorage.clear();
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

const fill = (name: string | RegExp, value: string) => fireEvent.change(screen.getByLabelText(name), { target: { value } });
const click = (name: string) => fireEvent.click(screen.getByText(name));
const reasonLabel = "Причина снятия с публикации";
const revoke = "Снять с публикации";
const inspect = "Проверить снятие с публикации";
const record: Withdrawal = {
  id: "test", release_id: "B", previous_release_id: "A", decision_id: "decision", recorded_at: "2026-12-27T10:00:00Z",
  source_sha256: "a".repeat(64), reason: "Нужна сверка", reason_status: "recorded",
};

it("requires a separate reason and clears rejected commands", async () => {
  vi.stubGlobal("BroadcastChannel", undefined);
  await open();
  fill(/Ключ редактора/, "fixture");
  fill("Публичное пояснение", "Пояснение");
  const confirm = vi.fn().mockReturnValueOnce(false).mockReturnValue(true);
  vi.stubGlobal("confirm", confirm);
  for (const invalid of ["", "  ", " Portal ReVoKe ", "я".repeat(501)]) {
    fill(reasonLabel, invalid);
    expect(screen.getByText(revoke)).toBeDisabled();
  }
  expect(confirm).not.toHaveBeenCalled();
  fill(reasonLabel, "  Нужна сверка  ");
  click(revoke);
  expect(change).not.toHaveBeenCalled();
  vi.mocked(change).mockRejectedValue(new PortalError(403));
  for (let attempt = 0; attempt < 2; attempt++) {
    click(revoke);
    await screen.findByText("Нет права на это действие.");
    expect(screen.getByLabelText(reasonLabel)).toHaveValue("  Нужна сверка  ");
  }
  const command = vi.mocked(change).mock.calls[0]![2];
  expect(change).toHaveBeenNthCalledWith(2, item("A"), "fixture", expect.any(String), { reason: record.reason });
  expect(vi.mocked(change).mock.calls[1]![2]).not.toBe(command);
  fill(reasonLabel, "я".repeat(500));
  vi.mocked(change).mockResolvedValueOnce({ action: "revoke", id: "test", release_id: "B", replayed: false });
  click(revoke);
  await screen.findByText("Карточка снята с публикации");
  expect(vi.mocked(change).mock.calls[2]![2]).not.toBe(command);
  expect(screen.getByText("B")).toHaveAttribute("data-receipt", "B");
  expect(screen.getByLabelText("Идентификатор выпуска")).toHaveValue("A");
  expect(sessionStorage.length).toBe(0);
});

it("requires review after a revoke conflict and clears the reason when changing program", async () => {
  await open();
  vi.stubGlobal("confirm", () => true);
  fill(/Ключ редактора/, "fixture");
  fill(reasonLabel, "Проверить год");
  vi.mocked(change).mockRejectedValueOnce(new PortalError(409));
  vi.mocked(card).mockResolvedValueOnce(item("B"));
  click(revoke);
  await screen.findByText("Карточка B");
  expect(screen.getByLabelText(reasonLabel)).toHaveValue("Проверить год");
  expect(screen.getByText(revoke)).toBeDisabled();
  fill(reasonLabel, "Проверить год ещё раз");
  expect(screen.getByText(revoke)).toBeDisabled();
  click("Причина сверена с новым выпуском");
  expect(screen.getByText(revoke)).toBeEnabled();
  fill("Идентификатор программы", "else");
  vi.mocked(card).mockResolvedValueOnce({ ...item("C"), id: "else" });
  click("Загрузить карточку");
  await screen.findByText("Карточка C");
  expect(screen.getByLabelText(reasonLabel)).toHaveValue("");
  expect(screen.getByText(revoke)).toBeDisabled();
});

it("replaces a saved conflict only after confirmation on a second conflicting release", async () => {
  await conflict();
  click("Сохранить в этой вкладке");
  const key = sessionStorage.key(0)!;
  const initial = sessionStorage.getItem(key);
  click("Правки сверены с новым выпуском");
  fill("Публичное пояснение", "Вторая правка");
  fill(reasonLabel, "Причина не для хранения");
  vi.mocked(card).mockResolvedValue(item("C"));
  fireEvent.focus(window);
  await screen.findByText("Карточка C");
  const confirm = vi.fn().mockReturnValueOnce(false).mockReturnValue(true);
  vi.stubGlobal("confirm", confirm);
  click("Заменить сохранённую копию");
  expect(sessionStorage.getItem(key)).toBe(initial);
  expect(screen.getByLabelText("Публичное пояснение")).toHaveValue("Вторая правка");
  click("Заменить сохранённую копию");
  expect(confirm).toHaveBeenCalledTimes(2);
  expect(JSON.parse(sessionStorage.getItem(key)!)).toEqual({ base: "B", note: "Вторая правка" });
  expect(screen.queryByText("Заменить сохранённую копию")).toBeNull();
});

it("isolates withdrawal history by program, release and reviewer even with delayed responses", async () => {
  render(<MemoryRouter initialEntries={["/editor?id=test"]}><Editor/></MemoryRouter>);
  fill(/Ключ редактора/, "fixture");
  fill("Идентификатор выпуска", "B");
  let complete!: (record: Withdrawal) => void;
  vi.mocked(withdrawal).mockImplementationOnce(() => new Promise(resolve => { complete = resolve; }));
  click(inspect);
  expect(withdrawal).toHaveBeenCalledWith("test", "B", "fixture", expect.anything());
  fill("Идентификатор выпуска", "C");
  vi.mocked(withdrawal).mockResolvedValueOnce({ ...record, release_id: "C", reason: null, reason_status: "legacy_unknown" });
  click(inspect);
  await screen.findByText(/В старой записи причина неизвестна/);
  await act(async () => complete(record));
  expect(screen.queryByText("Нужна сверка")).toBeNull();
  fill(/Ключ редактора/, "other");
  expect(screen.queryByText(/В старой записи причина неизвестна/)).toBeNull();
  fill("Идентификатор выпуска", "B");
  vi.mocked(withdrawal).mockResolvedValueOnce(record);
  click(inspect);
  await screen.findByText("Нужна сверка");
  fill("Идентификатор программы", "another");
  expect(screen.queryByText("Нужна сверка")).toBeNull();
  expect(history).not.toHaveBeenCalled();
  expect(card).not.toHaveBeenCalled();
});

const resend = "Повторить ту же команду";
const discard = "Отказаться от повтора";

async function loseReceipt(action: "publish" | "revoke") {
  vi.stubGlobal("BroadcastChannel", undefined);
  vi.stubGlobal("confirm", () => true);
  await open();
  fill(/Ключ редактора/, "fixture");
  if (action === "publish") fill("Публичное пояснение", "Уточнить строку");
  else fill(reasonLabel, "Проверить год");
  vi.mocked(change).mockRejectedValueOnce(new TypeError("lost"));
  click(action === "publish" ? "Опубликовать уточнение" : revoke);
  await act(async () => {});
  expect(screen.queryByText("Повтор ранее выполненной команды.")).toBeNull();
  expect(sessionStorage.length).toBe(0);
}

it.each(["revoke", "publish"] as const)("replays the exact %s after refresh hides the original release", async action => {
  await loseReceipt(action);
  if (action === "revoke") vi.mocked(card).mockRejectedValueOnce(new PortalError(404));
  else vi.mocked(card).mockResolvedValueOnce(item("B"));
  fireEvent.focus(window);
  await screen.findByText(action === "revoke" ? /Карточка недоступна/ : "Карточка B");
  expect(screen.queryByText("Карточка A")).toBeNull();
  vi.mocked(change).mockResolvedValueOnce({ id: "test", release_id: "B", action, replayed: true });
  click(resend);
  await screen.findByText("Повтор ранее выполненной команды.");
  expect(vi.mocked(change).mock.calls[1]).toEqual(vi.mocked(change).mock.calls[0]);
  expect(screen.getByLabelText("Идентификатор выпуска")).toHaveValue("A");
  expect(screen.queryByText(resend)).toBeNull();
  expect(sessionStorage.length).toBe(0);
});

it.each(["key", "program", "discard", "denied"])("clears an uncertain command on %s", async event => {
  await loseReceipt("revoke");
  expect(screen.getByText(resend)).toBeVisible();
  expect(screen.queryByText("Карточка снята с публикации")).toBeNull();
  if (event === "key") fill(/Ключ редактора/, "other");
  if (event === "program") fill("Идентификатор программы", "another");
  if (event === "discard") click(discard);
  if (event === "denied") {
    vi.mocked(change).mockRejectedValueOnce(new PortalError(403));
    click(resend);
    await screen.findByText("Нет права на это действие.");
  }
  expect(screen.queryByText(resend)).toBeNull();
  expect(change).toHaveBeenCalledTimes(event === "denied" ? 2 : 1);
});
