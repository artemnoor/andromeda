import "@testing-library/jest-dom/vitest";
import { cleanup, render, screen, fireEvent } from "@testing-library/react";
import { MemoryRouter, useLocation } from "react-router";
import { afterEach, expect, it, vi } from "vitest";
import ProgramsRoute from "~/routes/programs";
import { clientLoader } from "~/routes/live-programs";
import { categoryCaption } from "@/shared/sharing/report-model";
import { categoryColor } from "@/features/comparison/presentation";
import { percentage } from "@/features/comparison/category-chart";

vi.mock("@/widgets/andromeda-navigation/andromeda-header", () => ({ AndromedaHeader: () => null }));
afterEach(cleanup);

function Search() {
  const { search } = useLocation();
  return <output data-testid="query">{search}</output>;
}
function open(filter: string) {
  const loaderData = { programs: [], release: { release_key: "fixture" } } as unknown as Parameters<typeof ProgramsRoute>[0]["loaderData"];
  render(<MemoryRouter initialEntries={["/programs?" + filter]}>
    <ProgramsRoute loaderData={loaderData}/><Search/>
  </MemoryRouter>);
}
const params = () => new URLSearchParams(screen.getByTestId("query").textContent!);

it("identifies the loaded release without assuming the campaign year", () => {
  open("scope=bmstu");
  expect(screen.queryByText(/2026 года/)).not.toBeInTheDocument();
  expect(screen.getByTitle("fixture")).toHaveTextContent("fixture");
});

it("keeps the BMSTU catalog while editing a legacy code and undoing a reset", () => {
  open("code=01.03.02");
  fireEvent.change(screen.getByRole("searchbox"), { target: { value: "01.03.03" } });
  expect(params().get("q")).toBe("01.03.03");
  expect(params().has("code")).toBe(false);
  expect(params().get("scope")).toBe("bmstu");
  fireEvent.click(screen.getByText("Сбросить фильтры"));
  expect(params().toString()).toBe("scope=bmstu");
  fireEvent.click(screen.getByText("Отменить сброс"));
  expect(params().get("q")).toBe("01.03.03");
  expect(params().get("scope")).toBe("bmstu");
});

it("keeps BMSTU after dropping the only direction", () => {
  open("direction=01.03.02");
  fireEvent.click(screen.getByRole("button", { name: /Убрать фильтр/ }));
  expect(params().toString()).toBe("scope=bmstu");
});

it("leaves unscoped q to the university portal", async () => {
  const request = new Request("https://example.test/programs?q=01.03.03");
  expect(await clientLoader({ request } as Parameters<typeof clientLoader>[0])).toBeNull();
});

it("prints the numerator and denominator independently of the category colors", () => {
  expect(categoryCaption("Категория не указана", 15336, 15408)).toMatch(/99,53% часов · 15\s336 из 15\s408/);
  expect(categoryColor("general:Физическая культура", null, 0)).not.toBe(categoryColor("__unclassified__", null, 1));
});

it("only shows exact endpoints for true empty or complete shares", () => {
  expect(percentage(15336, 15408, true)).toBe("99,53%");
  expect(percentage(72, 15408, true)).toBe("0,47%");
  expect(percentage(1, 100000, true)).toBe("<0,01%");
  expect(percentage(99999, 100000, true)).toBe(">99,99%");
  expect(percentage(0, 100, true)).toBe("0%");
  expect(percentage(100, 100, true)).toBe("100%");
  expect(percentage(0, 100, false)).toBe("—");
});
