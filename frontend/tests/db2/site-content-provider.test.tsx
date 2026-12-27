import { act, cleanup, render, screen } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { SiteContentProvider, useSiteContent } from "@/shared/site-content/content";
import { db2Defaults } from "@/shared/site-content/db2-defaults";

function Description() {
  return <p>{useSiteContent().footer.description}</p>;
}

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
});

it.each([
  [200, "studio-db2", "Новая публикация"],
  [200, "", db2Defaults.footer.description],
  [503, "studio-db2", db2Defaults.footer.description],
] as const)("reads only the published Studio document (%i, %s)", async (status, source, expected) => {
  const body = { ...db2Defaults, footer: { ...db2Defaults.footer, description: "Новая публикация" } };
  const fetchDocument = vi.fn().mockResolvedValue(Response.json(body, { status, headers: { "X-Site-Content": source } }));
  vi.stubGlobal("fetch", fetchDocument);
  await act(async () => {
    render(<SiteContentProvider><Description /></SiteContentProvider>);
  });
  expect(fetchDocument).toHaveBeenCalledWith("/data/site-content.json", expect.objectContaining({ credentials: "omit" }));
  expect(screen.getByText(expected)).toBeTruthy();
});
