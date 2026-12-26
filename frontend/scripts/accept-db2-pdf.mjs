// Called by pdf_live.py only against its disposable DB2 application.
import { chromium, expect } from "@playwright/test";
import assert from "node:assert/strict";
import { once } from "node:events";
import { readFile } from "node:fs/promises";

const site = process.argv[2];
assert.match(site, /^http:\/\/127\.0\.0\.1:[0-9]+$/);
const params = new URLSearchParams({ shared: "1" });
params.append("program", "program:bmstu:01.03.02:ИУ9:01.03.02-01:source:1-1");
params.append("program", "program:bmstu:01.03.03:ФН11:01.03.03-03:source:2-1");
const url = site + "/compare?" + params;
const releaseUrl = site + "/api/v1/release";
let denied = 0, pageErrors = 0, downloads = 0;
const releases = [], seats = [];
let barrier, stage = "browser";

async function withdraw() {
  assert.equal(releases.length, 1);
  assert.equal(releases[0].status(), 200);
  const acknowledgement = once(process.stdin, "data");
  process.stdout.write("withdraw\n");
  const [reply] = await acknowledgement;
  process.stdin.pause();
  assert.equal(reply.toString(), "done\n");
}

const browser = await chromium.launch({ headless: true });
try {
  const context = await browser.newContext({ serviceWorkers: "block", locale: "ru-RU", reducedMotion: "reduce" });
  await context.route("**/*", async route => {
    const target = new URL(route.request().url());
    // SiteContentProvider reads local Studio copy. Academic snapshots stay forbidden.
    const snapshot = target.pathname.startsWith("/data/") && target.pathname !== "/data/site-content.json";
    if (target.origin !== site || snapshot || target.pathname.startsWith("/insights/")) {
      denied++;
      return route.abort();
    }
    // Hold the real font requests until the editor has committed the withdrawal.
    if (stage === "second export" && target.pathname.startsWith("/assets/fonts/NotoSans-")) {
      barrier ??= withdraw();
      await barrier;
    }
    await route.continue();
  });
  const page = await context.newPage();
  page.setDefaultTimeout(30000);
  page.on("pageerror", () => pageErrors++);
  page.on("download", () => downloads++);
  page.on("response", response => {
    if (response.url() === releaseUrl) releases.push(response);
    if (response.url() === site + "/api/v2/admissions/seats") seats.push(response);
  });
  const panel = page.locator('[data-qa="share-actions"]');
  const button = panel.getByRole("button", { name: "Скачать PDF" });
  const table = page.getByRole("region", { name: "План мест приёма · 2026" });
  async function compare() {
    stage = "comparison";
    seats.length = 0;
    await page.goto(url);
    await button.waitFor();
    await expect(table.locator("td strong")).toHaveText([
      "Вместимость пула · 34 места", "Вместимость пула · 38 мест",
      "Вместимость пула · 18 мест", "Вместимость пула · 18 мест",
    ], { timeout: 30000 });
    assert.equal(await table.getByText("предложение приёма", { exact: true }).count(), 4);
    assert.equal(await table.getByText("Число мест, выделенных программе, не подтверждено.", { exact: true }).count(), 4);
    const explanation = table.getByText("Как проверены места", { exact: true });
    await expect(explanation).toHaveCount(4);
    await explanation.first().click();
    await expect(table.getByText(/Срок действия сведений не указан/).first()).toBeVisible();
    await expect(table.getByText(/Отдельного распределения по программам в источнике нет/).first()).toBeVisible();
    const seen = new Set();
    for (const response of seats) {
      const body = response.request().postDataJSON();
      assert.equal(confirmed(response), body.expected_release_key);
      assert.equal(body.quota_type_ref, "general_competition");
      assert.equal(body.as_of, "2026-10-03");
      seen.add(JSON.stringify([body.query_kind, body.funding_type_ref, body.target_ids]));
    }
    assert.equal(seen.size, 8);
    releases.length = 0;
  }
  function confirmed(response) {
    assert.equal(response.status(), 200);
    const headers = response.headers();
    assert.equal(headers["x-db-mode"], "db2");
    assert.ok(headers["cache-control"].includes("no-store"));
    assert.ok(headers["x-release-id"]);
    assert.match(headers["x-source-id"], /^[a-f0-9]{64}$/);
    return headers["x-release-id"];
  }

  await compare();
  stage = "first export";
  const [download] = await Promise.all([page.waitForEvent("download"), button.click()]);
  assert.equal(downloads, 1);
  assert.equal(download.suggestedFilename(), "andromeda-comparison.pdf");
  assert.equal(releases.length, 2);
  const release = confirmed(releases[0]);
  assert.equal(confirmed(releases[1]), release);
  const { activated_at } = await releases[1].json();
  const pdf = await readFile(await download.path());
  process.stdout.write(JSON.stringify({ release, activated_at, pdf: pdf.toString("base64") }) + "\n");

  await compare(); // New document with a cold PDF font cache.
  stage = "second export";
  const [rejected] = await Promise.all([
    page.waitForResponse(r => r.url() === releaseUrl && r.status() === 503),
    button.click(),
  ]);
  assert.ok(barrier);
  assert.equal(confirmed(releases[0]), release);
  assert.equal(releases[1], rejected);
  await expect(panel.getByRole("status")).toContainText("Не получилось создать PDF");
  stage = "automatic refresh";
  await page.getByRole("alert").getByRole("button", { name: "Обновить" }).waitFor({ timeout: 45000 });
  await expect(panel).toHaveCount(0);
  await expect(table).toHaveCount(0);
  stage = "refresh response";
  assert.equal(releases.at(-1).status(), 503);
  assert.ok(releases.length >= 3);
  stage = "download count";
  assert.equal(downloads, 1);
  stage = "local requests";
  assert.equal(denied, 0);
  stage = "page errors";
  assert.equal(pageErrors, 0);
  process.stdout.write(JSON.stringify({
    downloaded_before: 1, downloaded_after: downloads - 1, release_check_after: rejected.status(),
    hidden_after_refresh: true, checked_cells: 4, seat_queries: seats.length, forbidden: denied, page_errors: pageErrors,
  }) + "\n");
} catch (error) {
  console.error("PDF acceptance failed at " + stage + " (" + error.name + ")");
  process.exitCode = 1;
} finally {
  await browser.close();
}
