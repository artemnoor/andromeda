import { readFileSync } from "node:fs";
import { afterEach, expect, it, vi } from "vitest";
import type { PdfReport } from "@/shared/sharing/report-model";

const release = vi.hoisted(() => vi.fn());
vi.mock("@/shared/api/client", () => ({ getActiveRelease: release }));

afterEach(() => {
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
  release.mockReset();
});

async function setup(mode = "1") {
  vi.resetModules();
  vi.stubEnv("VITE_ANDROMEDA_DB2", mode);
  release.mockResolvedValue({ release_key: "snapshot" });
  const fonts = vi.fn(async (path: string) => new Response(readFileSync("public" + path)));
  vi.stubGlobal("fetch", fonts);
  const create = vi.fn(() => "blob:fixture");
  vi.stubGlobal("URL", class extends URL { static override createObjectURL = create; });
  const click = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {});
  const { downloadReport } = await import("@/shared/sharing/download-report");
  const report: PdfReport = {
    title: "Сравнение", description: "", filename: "comparison.pdf", releaseKey: "snapshot",
    sections: [], categories: [], semesters: [], link: "",
    programs: ["A", "B"].map(code => ({
      code, name: code, department: "МГТУ", color: "#171b2e", status: "",
      hours: null, credits: null, subjects: null,
    })),
  };
  return { downloadReport, report, fonts, create, click };
}

it.each(["withdrawn", "replaced"])("blocks an already %s comparison before loading fonts", async status => {
  const { downloadReport, report, fonts, create, click } = await setup();
  if (status === "withdrawn") release.mockRejectedValue(new Error("withdrawn"));
  else release.mockResolvedValue({ release_key: "new" });
  const result = await downloadReport(report).catch(error => error);
  expect(click).not.toHaveBeenCalled();
  expect(create).not.toHaveBeenCalled();
  expect(fonts).not.toHaveBeenCalled();
  expect(result).toBeInstanceOf(Error);
});

it.each(["withdrawn", "replaced"])("blocks delivery when the release is %s during font loading", async status => {
  const { downloadReport, report, fonts, create, click } = await setup();
  fonts.mockImplementationOnce(async path => {
    if (status === "withdrawn") release.mockRejectedValue(new Error("withdrawn"));
    else release.mockResolvedValue({ release_key: "new" });
    return new Response(readFileSync("public" + path));
  });
  const result = await downloadReport(report).catch(error => error);
  expect(click).not.toHaveBeenCalled();
  expect(create).not.toHaveBeenCalled();
  expect(release).toHaveBeenCalledTimes(2);
  expect(result).toBeInstanceOf(Error);
});

it("checks DB2 before fonts and after rendering, even with cached fonts", async () => {
  const { downloadReport, report, fonts, create, click } = await setup();
  const rendered = vi.fn();
  vi.stubGlobal("Blob", class extends Blob {
    constructor(parts: BlobPart[], options: BlobPropertyBag) {
      super(parts, options);
      if (options?.type === "application/octet-stream") rendered();
    }
  });
  await downloadReport(report);
  expect(release).toHaveBeenCalledBefore(fonts);
  expect(rendered.mock.invocationCallOrder[0]).toBeLessThan(release.mock.invocationCallOrder[1]!);
  expect(release.mock.invocationCallOrder[1]).toBeLessThan(create.mock.invocationCallOrder[0]!);
  expect(click).toHaveBeenCalledOnce();
  release.mockRejectedValue(new Error("withdrawn"));
  await expect(downloadReport(report)).rejects.toThrow("withdrawn");
  expect(click).toHaveBeenCalledOnce();
});

it("blocks a prof-test link that expires during the final DB2 check", async () => {
  const { downloadReport, report, click } = await setup();
  let link = "https://example.org/result";
  release.mockResolvedValueOnce({ release_key: "snapshot" }).mockImplementationOnce(async () => {
    link = "";
    return { release_key: "snapshot" };
  });
  const result = await downloadReport({
    ...report, get link() { return link; },
    result: { preferences: [["Выбор", "A"]], recommendations: [] },
  }).catch(error => error);
  expect(click).not.toHaveBeenCalled();
  expect(result).toBeInstanceOf(Error);
});

it("retains DB1 export without any release request", async () => {
  const { downloadReport, report, click } = await setup("0");
  release.mockRejectedValue(new Error("offline"));
  await downloadReport(report);
  expect(click).toHaveBeenCalledOnce();
  expect(release).not.toHaveBeenCalled();
});

it("blocks a link withdrawn while the report was being rendered", async () => {
  const { downloadReport, report, create, click } = await setup();
  const verifyLink = vi.fn(async () => false);
  await expect(downloadReport({ ...report, link: "https://example.org/" }, verifyLink)).rejects.toThrow();
  expect(verifyLink).toHaveBeenCalledOnce();
  expect(create).not.toHaveBeenCalled();
  expect(click).not.toHaveBeenCalled();
});
