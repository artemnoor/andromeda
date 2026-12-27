import "@testing-library/jest-dom/vitest";
import { act, cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { createMemoryRouter, RouterProvider } from "react-router";
import { afterEach, expect, it, vi } from "vitest";
import { Subjects } from "@/features/cohorts/plan";
import { catalog, type Card, type Catalog } from "@/features/cohorts/api";
import LivePrograms from "~/routes/live-programs";

vi.mock("@/features/cohorts/api", async importOriginal => ({
  ...await importOriginal<typeof import("@/features/cohorts/api")>(),
  catalog: vi.fn(),
}));
vi.mock("@/widgets/andromeda-navigation/andromeda-header", () => ({ AndromedaHeader: () => null }));
afterEach(() => {
  cleanup();
  vi.resetAllMocks();
});

function openCatalog(entry: string) {
  const router = createMemoryRouter(
    [{ path: "/programs", element: <LivePrograms loaderData={null}/> }],
    { initialEntries: [entry] },
  );
  render(<RouterProvider router={router}/>);
}

function result(visible: boolean) {
  return {
    items: [], release_id: visible ? "first" : "second",
    facets: {
      organizations: visible ? [{ organization: "nn", university: "ННГУ" }] : [],
      years: visible ? [2025] : [],
    },
  } as unknown as Catalog;
}

it("keeps both active URL filters visible when their last offering is withdrawn", async () => {
  vi.mocked(catalog).mockResolvedValueOnce(result(true)).mockResolvedValue(result(false));
  openCatalog("/programs?organization=nn&year=2025");
  await screen.findByText("first");
  const university = screen.getByRole("combobox", { name: /Вуз/ });
  const year = screen.getByRole("combobox", { name: /Год набора/ });
  expect(university).toHaveDisplayValue("ННГУ");
  expect(year).toHaveDisplayValue("2025");
  act(() => { window.dispatchEvent(new Event("focus")); });
  await screen.findByText("second");
  expect(university).toHaveValue("nn");
  expect(year).toHaveValue("2025");
  expect(university).toHaveDisplayValue(/nn.*недоступ/);
  expect(year).toHaveDisplayValue(/2025.*недоступ/);
  expect(screen.queryByText("ННГУ")).not.toBeInTheDocument();
  fireEvent.change(year, { target: { value: "" } });
  await screen.findByText("second");
  expect(vi.mocked(catalog).mock.calls.at(-1)?.[0].toString()).toBe("organization=nn");
  fireEvent.click(screen.getByText("Сбросить"));
  await screen.findByText("second");
  expect(vi.mocked(catalog).mock.calls.at(-1)?.[0].toString()).toBe("");
  expect(university).toHaveDisplayValue("Все вузы");
  expect(year).toHaveDisplayValue("Все годы");
});

it("shows the numeric year sent to the API for a bookmarked padded year", async () => {
  vi.mocked(catalog).mockResolvedValue(result(true));
  openCatalog("/programs?year=02025");
  await screen.findByText("first");
  const year = screen.getByRole("combobox", { name: /Год набора/ });
  expect(year).toHaveDisplayValue("2025");
  expect(year).toHaveValue("2025");
  expect(screen.queryByText(/набор недоступен/)).toBeNull();
  fireEvent.change(year, { target: { value: "" } });
  await screen.findByText("first");
  expect(year).toHaveDisplayValue("Все годы");
  expect(vi.mocked(catalog).mock.calls.at(-1)?.[0].has("year")).toBe(false);
});

it("does not express weekly source observations as semester totals or disguise zero", () => {
  const plan = (semester: number) => ({
    elements: [{ locator: "p2:r8", title: "История России", scope: "mandatory", terms: [{
      semester, control_state: "unknown", controls: [], quantities: [
        { measure: "hours", unit: "academic", state: "unknown", value: null },
        { measure: "credits", unit: "ZET", state: "known", value: 4 },
        { measure: "lecture_source_units", unit: "source", state: "known", value: 5 },
        { measure: "lab_source_units", unit: "source", state: "known", value: 0 },
        { measure: "practice_source_units", unit: "source", state: "unavailable", value: null },
        { measure: "СР", unit: "academic", state: "known", value: 10 },
      ],
    }] }],
  }) as unknown as NonNullable<Card["plan"]>;
  const view = render(<Subjects plan={plan(1)} />);
  expect(screen.getByText("Часы · нет сведений")).toBeInTheDocument();
  expect(screen.getByText("Зачётные единицы · 4 з.е.")).toBeInTheDocument();
  expect(screen.getByText("Лекции · 5 ед. по документу")).toBeInTheDocument();
  expect(screen.getByText("Лабораторные · 0 ед. по документу")).toBeInTheDocument();
  expect(screen.getByText("Практические · сведения недоступны")).toBeInTheDocument();
  expect(screen.getByText("СР · 10 ак. ч.")).toBeInTheDocument();
  fireEvent.change(screen.getByRole("combobox"), { target: { value: "1" } });
  view.rerender(<Subjects plan={plan(2)} />);
  expect(screen.getByRole("combobox")).toHaveValue("1");
  expect(screen.getByRole("combobox")).toHaveDisplayValue(/1.*недоступ/);
});

it("offers the same search in the academic catalogue without portal paging or other filters", async () => {
  vi.mocked(catalog).mockResolvedValue(result(true));
  const q = "01.03.02 + ИУ&год";
  const params = new URLSearchParams({ q, after: "last", expected_release_id: "one", year: "2025" });
  openCatalog("/programs?" + params);
  await screen.findByText("first");
  const name = "Искать в каталоге МГТУ";
  const link = () => screen.getByRole("link", { name }).getAttribute("href")!;
  expect(link()).toBe("/programs?" + new URLSearchParams({ q, scope: "bmstu" }));
  const search = screen.getByRole("searchbox");
  fireEvent.change(search, { target: { value: "новый запрос" } });
  expect(link()).toBe("/programs?" + new URLSearchParams({ q: "новый запрос", scope: "bmstu" }));
  fireEvent.change(search, { target: { value: "   " } });
  expect(screen.queryByRole("link", { name })).not.toBeInTheDocument();
});

it("does not let a pending search replace a slow switch to the academic catalogue", async () => {
  vi.mocked(catalog).mockResolvedValue(result(true));
  let resolve!: (value: null) => void;
  const delayed = new Promise<null>(done => { resolve = done; });
  const router = createMemoryRouter([{
    path: "/programs",
    element: <LivePrograms loaderData={null}/>,
    loader: ({ request }) => new URL(request.url).searchParams.has("scope") ? delayed : null,
  }], { initialEntries: ["/programs?q=09"], hydrationData: { loaderData: { "0": null } } });
  render(<RouterProvider router={router}/>);
  await screen.findByText("first");
  const input = screen.getByRole("searchbox");
  vi.useFakeTimers();
  try {
    fireEvent.change(input, { target: { value: "01.03.03" } });
    const target = "?q=01.03.03&scope=bmstu";
    fireEvent.click(screen.getByRole("link", { name: "Искать в каталоге МГТУ" }));
    expect(router.state.navigation.location?.search).toBe(target);
    await act(async () => vi.advanceTimersByTimeAsync(500));
    expect(router.state.navigation.location?.search).toBe(target);
    await act(async () => { resolve(null); });
    expect(router.state.location.search).toBe(target);
  } finally {
    resolve(null);
    router.dispose();
    vi.useRealTimers();
  }
});

it.each(["organization", "year"] as const)("combines rapid changes beginning with %s and drops pagination", async first => {
  vi.mocked(catalog).mockResolvedValue(result(true));
  openCatalog("/programs?after=card&expected_release_id=release&q=09");
  await screen.findByText("first");
  const org = screen.getByRole("combobox", { name: /Вуз/ });
  const year = screen.getByRole("combobox", { name: /Год набора/ });
  const setOrg = () => fireEvent.change(org, { target: { value: "nn" } });
  const setYear = () => fireEvent.change(year, { target: { value: "2025" } });
  await act(async () => {
    if (first === "organization") {
      setOrg();
      setYear();
    } else {
      setYear();
      setOrg();
    }
  });
  const last = vi.mocked(catalog).mock.calls.at(-1)![0];
  expect(Object.fromEntries(last)).toEqual({ q: "09", organization: "nn", year: "2025" });
  expect(org).toHaveValue("nn");
  expect(year).toHaveValue("2025");
});

it("combines a pending text edit with both filters and resets every field", async () => {
  vi.mocked(catalog).mockResolvedValue(result(true));
  openCatalog("/programs");
  await screen.findByText("first");
  const org = screen.getByRole("combobox", { name: /Вуз/ });
  const year = screen.getByRole("combobox", { name: /Год набора/ });
  const query = screen.getByRole("searchbox");
  await act(async () => {
    fireEvent.change(query, { target: { value: "09.03.04" } });
    fireEvent.change(org, { target: { value: "nn" } });
    fireEvent.change(year, { target: { value: "2025" } });
  });
  const last = () => Object.fromEntries(vi.mocked(catalog).mock.calls.at(-1)![0]);
  expect(last()).toEqual({ q: "09.03.04", organization: "nn", year: "2025" });
  fireEvent.click(screen.getByRole("link", { name: "Сбросить" }));
  await waitFor(() => expect(last()).toEqual({}));
  expect(org).toHaveValue("");
  expect(year).toHaveValue("");
  expect(query).toHaveValue("");
});

it("keeps a quick clear of either filter while the other one is cleared", async () => {
  vi.mocked(catalog).mockResolvedValue(result(true));
  openCatalog("/programs?organization=nn&year=2025&q=09");
  await screen.findByText("first");
  const org = screen.getByRole("combobox", { name: /Вуз/ });
  const year = screen.getByRole("combobox", { name: /Год набора/ });
  await act(async () => {
    fireEvent.change(org, { target: { value: "" } });
    fireEvent.change(year, { target: { value: "" } });
  });
  expect(Object.fromEntries(vi.mocked(catalog).mock.calls.at(-1)![0])).toEqual({ q: "09" });
});
