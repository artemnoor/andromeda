// Exercise a disposable, populated integration cluster. No mocks or production traffic.
import { chromium, expect } from "@playwright/test";
import assert from "node:assert/strict";
import { stat, writeFile } from "node:fs/promises";

const env = process.env;
const origin = env.WEB_ORIGIN || "http://127.0.0.1:4181";
if (!/^http:\/\/127\.0\.0\.1:[0-9]+$/.test(origin)) throw Error("Use a loopback WEB_ORIGIN");
const target = env.DB2_PROGRAM_ID || "nn-rpis-2025";
const revoked = env.DB2_REVOKE_ID || "nn-rpis-2024";
const readOnly = env.DB2_READ_ONLY === "1";
const after = env.DB2_AFTER_REVOKE === "1";
const editor = env.DB2_EDITOR_TOKEN;
const reviewer = env.DB2_REVIEWER_TOKEN;
if (!readOnly && env.DB2_SPB_ONLY !== "1" && env.DB2_PROFILE_ONLY !== "1" && (!editor || !reviewer || editor === reviewer)) throw Error("Two distinct local test roles are required");
const note = "Для сверки трёх групп выбора Б1.В.ДВ.01–03 используйте лист «План», строки 62–72.";
const startedAt = performance.now();
const evidence = { checks: [], requests: [], pageErrors: 0, forbidden: 0, elapsedMs: 0, timingsMs: {} };
let step = "browser";
const browserEnv = Object.fromEntries(Object.entries(env).filter(([key]) => !/^DB2_/i.test(key)));
const browser = await chromium.launch({ headless: true, env: browserEnv });
let saves = 0;
function traceResponse(response, dropped = false) {
  const url = new URL(response.url());
  if (!url.pathname.startsWith("/api/")) return;
  const h = response.headers();
  evidence.requests.push({ path: url.pathname, status: response.status(), mode: h["x-db-mode"], request: h["x-request-id"],
    release: h["x-release-id"], source: h["x-source-id"], noStore: h["cache-control"]?.includes("no-store"), ...(dropped && { dropped: true }) });
}
async function isolatedContext() {
  const context = await browser.newContext({ serviceWorkers: "block", locale: "ru-RU", reducedMotion: "reduce" });
  await context.route("**/*", route => {
    const url = new URL(route.request().url());
    if (url.origin !== origin || url.pathname === "/data/prof-test-profile-snapshot.json" || url.pathname.startsWith("/insights/")) {
      evidence.forbidden++;
      return route.abort();
    }
    return route.continue();
  });
  context.on("request", request => {
    if (new URL(request.url()).pathname === "/api/v1/prof-test/results" && request.method() === "POST") saves++;
  });
  context.on("response", response => {
    traceResponse(response);
  });
  context.on("page", page => page.on("pageerror", () => { evidence.pageErrors++; }));
  return context;
}
const context = await isolatedContext();
const page = await context.newPage();
page.setDefaultTimeout(20000);
const visible = locator => expect(locator).toBeVisible({ timeout: 20000 });
const go = (path, tab = page) => tab.goto(origin + path);
const button = (name, tab = page) => tab.getByRole("button", { name, exact: true });
const detail = id => "/programs/cohort/" + encodeURIComponent(id);
let last = performance.now();
const finish = () => {
  const end = performance.now();
  evidence.timingsMs[step] = Math.round(end - last);
  last = end;
  evidence.checks.push(step);
};
const cohort = id => page.locator('[data-cohort="' + id + '"]');
const expectedGround = "План!A66:CY66";

async function profile() {
  step = "profile-load";
  await go("/discover");
  await page.getByRole("button", { name: /математик/i }).first().click();
  finish();
  step = "profile-answers";
  await button("Продолжить").click();
  await page.getByRole("button", { name: /Слушать и разбираться/ }).click();
  await button("Продолжить").click();
  await page.getByRole("button", { name: /Готов попробовать всё/ }).click();
  await button("Продолжить").click();
  for (let i = 0; i < 10; ++i) {
    const tie = page.getByRole("button", { name: /Одинаково/ });
    const results = page.locator("#results-title");
    await visible(tie.or(results).first());
    if (await results.isVisible()) break;
    await tie.click();
    await page.getByRole("button", { name: /Продолжить|Показать результат/ }).click();
  }
  finish();
  step = "profile-opt-in";
  await visible(page.locator("#results-title"));
  await expect(page.getByRole("button", { name: "Создать ссылку на час" }).or(page.locator("#result-share-link"))).toBeVisible();
  assert.equal(saves, 0, "Test answers were posted without consent");
  await expect(page.locator("#result-share-link")).toHaveCount(0);
  await visible(page.getByText(/Ссылка будет действовать один час/));
  if (env.DB2_TEST_PDF) {
    step = "profile-pdf-local";
    const pending = page.waitForEvent("download");
    await button("Скачать PDF").first().click();
    const local = await pending;
    assert.equal(await local.failure(), null);
    assert.ok((await stat(await local.path())).size > 10000);
    await local.delete();
    assert.equal(saves, 0, "Downloading a local PDF must not save answers");
    finish();
    step = "profile-opt-in";
  }
  await button("Создать ссылку на час").click();
  finish();
  step = "profile-save";
  await visible(page.locator("#result-share-link"));
  assert.equal(saves, 1);
  const link = await page.locator("#result-share-link").inputValue();
  if (new URL(link).origin !== origin) throw Error("Unexpected result origin");
  finish();
  step = "profile-resolve";
  const saved = await context.newPage();
  await saved.goto(link);
  await visible(saved.getByRole("heading", { name: "Сохранённый результат", level: 1 }));
  await visible(saved.getByText(/Снимок по выпуску/));
  await saved.close();
  finish();
  if (env.DB2_TEST_PDF) {
    step = "profile-pdf";
    const savedFile = page.waitForEvent("download");
    await button("Скачать PDF").first().click();
    const result = await savedFile;
    assert.equal(await result.failure(), null);
    await result.saveAs(env.DB2_TEST_PDF);
    finish();
  }
  step = "compare-recommendations";
  await page.getByRole("link", { name: "Сравнить рекомендации" }).click();
  await visible(page.getByRole("heading", { name: "Необходимые экзамены" }));
  await visible(page.getByRole("heading", { name: "Куда уходит учебное время" }));
  finish();
}

async function edit() {
  step = "reviewer-denied";
  const admin = await context.newPage();
  await go("/editor?id=" + encodeURIComponent(target), admin);
  const load = button("Загрузить карточку", admin);
  const token = admin.locator('input[type="password"]');
  await load.click();
  const previous = await admin.locator("[data-release]").getAttribute("data-release");
  await token.fill(reviewer);
  await admin.getByLabel("Уточнённая координата источника").fill("План!A62:CY72");
  await admin.getByLabel("Публичное пояснение").fill(note);
  await button("Опубликовать уточнение", admin).click();
  await visible(admin.getByRole("alert"));
  assert.ok(evidence.requests.some(r => r.path === "/api/v2/programs/" + target + "/publish" && r.status === 403));
  finish();
  const continuation = env.DB2_FULL === "1" ? await context.newPage() : null;
  if (continuation) {
    step = "open-continuation";
    await go("/programs", continuation);
    await continuation.getByRole("link", { name: "Следующая страница" }).click();
    await visible(continuation.getByRole("link", { name: "К началу списка" }));
    assert.equal(new URL(continuation.url()).searchParams.get("expected_release_id"), previous);
    finish();
  }
  // A second tab follows the live card, with a historical query already open.
  // Its prefilled version must not follow the next publication.
  step = "open-current-history";
  const observer = await context.newPage();
  await go("/editor?id=" + encodeURIComponent(target), observer);
  await button("Загрузить карточку", observer).click();
  const version = observer.getByLabel("Идентификатор выпуска", { exact: true });
  const archived = observer.getByRole("region", { name: "История" });
  await expect(version).toHaveValue(previous);
  await version.fill(previous.toUpperCase());
  await observer.locator('input[type="password"]').fill(reviewer);
  await button("Открыть историю", observer).click();
  await visible(archived);
  await expect(archived.locator("[data-release]")).toHaveAttribute("data-release", previous);
  finish();
  // A different browser profile does not receive the editor's BroadcastChannel.
  step = "other-reader";
  const separate = await isolatedContext();
  const rival = await separate.newPage();
  const contenderNote = "Выбор Б1.В.ДВ.03 включает строку 72.";
  await go("/editor?id=" + encodeURIComponent(target), rival);
  await button("Загрузить карточку", rival).click();
  await expect(rival.locator("[data-release]")).toHaveAttribute("data-release", previous);
  await rival.locator('input[type="password"]').fill(editor);
  await rival.getByLabel("Публичное пояснение").fill(contenderNote);
  const remote = await separate.newPage();
  remote.setDefaultTimeout(20000);
  await go(detail(target), remote);
  const remoteChoice = remote.getByRole("checkbox", { name: /План!A66:CY66/ });
  await visible(remoteChoice);
  await expect(remote.locator("[data-release]")).toHaveAttribute("data-release", previous);
  finish();
  step = "editor-publication";
  await token.fill(editor);
  await button("Опубликовать уточнение", admin).click();
  await visible(admin.locator("[data-receipt]"));
  const published = await admin.locator("[data-receipt]").getAttribute("data-receipt");
  assert.notEqual(published, previous);
  await visible(page.getByText(note, { exact: true }));
  assert.equal(await page.locator("[data-release]").getAttribute("data-release"), published);
  evidence.previous = previous;
  evidence.published = published;
  finish();
  step = "other-reader-conflict";
  const rejected = remote.waitForResponse(response =>
    new URL(response.url()).pathname === "/api/v2/programs/" + target + "/evaluate");
  await remoteChoice.click();
  assert.equal((await rejected).status(), 409);
  await expect(remote.locator("[data-release]")).toHaveAttribute("data-release", published, { timeout: 20000 });
  await visible(remote.getByText(note, { exact: true }));
  await expect(remoteChoice).not.toBeChecked();
  await remote.close();
  finish();
  step = "competing-correction";
  const conflict = rival.waitForResponse(response =>
    new URL(response.url()).pathname === "/api/v2/programs/" + target + "/publish");
  await button("Опубликовать уточнение", rival).click();
  assert.equal((await conflict).status(), 409);
  await visible(rival.getByText(/Черновик устарел/));
  await expect(button("Опубликовать уточнение", rival)).toBeDisabled();
  await button("Сохранить в этой вкладке", rival).click();
  await visible(button("Удалить копию", rival));
  finish();
  step = "restore-conflict";
  await rival.reload();
  await button("Загрузить карточку", rival).click();
  await expect(rival.locator('input[type="password"]')).toHaveValue("");
  await expect(rival.locator("[data-release]")).toHaveAttribute("data-release", published);
  await button("Вернуть черновик", rival).click();
  await expect(rival.getByLabel("Публичное пояснение")).toHaveValue(contenderNote);
  await expect(rival.getByLabel("Уточнённая координата источника")).toHaveValue("План!A62:CY72");
  await rival.locator('input[type="password"]').fill(editor);
  await expect(button("Опубликовать уточнение", rival)).toBeDisabled();
  await button("Сбросить правки", rival).click();
  await expect(button("Удалить копию", rival)).toHaveCount(0);
  await expect(rival.getByLabel("Публичное пояснение")).toHaveValue(note);
  finish();
  step = "keep-requested-history";
  const liveEditor = observer.locator("form").filter({ has: observer.locator('input[name="locator"]') });
  await expect(liveEditor.locator("[data-release]")).toHaveAttribute("data-release", published, { timeout: 20000 });
  await expect(version).toHaveValue(previous.toUpperCase());
  await expect(archived.locator("[data-release]")).toHaveAttribute("data-release", previous);
  await expect(archived.getByText(note, { exact: true })).toHaveCount(0);
  await observer.close();
  finish();
  if (continuation) {
    step = "stale-continuation";
    await visible(continuation.getByRole("alert").filter({ hasText: "Не удалось продолжить список" }));
    await expect(continuation.locator("[data-cohort]")).toHaveCount(0);
    assert.ok(evidence.requests.some(r => r.path === "/api/v2/programs" && r.status === 409));
    await continuation.getByRole("link", { name: "К началу списка" }).click();
    await visible(continuation.getByText(published, { exact: true }));
    await expect(continuation.locator("[data-cohort]")).toHaveCount(20);
    await continuation.close();
    finish();
  }
  step = "privileged-history";
  await token.fill(reviewer);
  await button("Открыть историю", admin).click();
  const history = admin.getByRole("region", { name: "История" });
  await visible(history);
  assert.equal(await history.locator("[data-release]").getAttribute("data-release"), previous);
  assert.equal(await history.getByText(note, { exact: true }).count(), 0);
  finish();
  step = "historical-choice";
  for (const n of [63, 66, 71]) {
    await history.getByRole("checkbox", { name: new RegExp("План!A" + n + ":CY" + n) }).check();
  }
  await visible(history.getByText(/Внутри групп требования выполнены/));
  await visible(history.locator('[data-ground="' + expectedGround + '"]').first());
  assert.ok(evidence.requests.some(r => r.path.endsWith("/history/" + previous + "/evaluate") && r.release === previous));
  finish();
  step = "reset-history";
  const reopened = admin.waitForResponse(response =>
    new URL(response.url()).pathname === "/api/v2/programs/" + target + "/history/" + previous);
  await button("Сбросить выбор", history).click();
  assert.equal((await reopened).status(), 200);
  await expect(history.locator("[data-release]")).toHaveAttribute("data-release", previous);
  await expect(history.getByRole("checkbox", { name: /План!A66:CY66/ })).not.toBeChecked();
  await expect(history.getByText(note, { exact: true })).toHaveCount(0);
  finish();
  step = "clear-history";
  await token.fill("");
  await expect(history).toHaveCount(0);
  finish();
  step = "lost-revoke-receipt";
  await go("/editor?id=" + encodeURIComponent(revoked), rival);
  await button("Загрузить карточку", rival).click();
  await expect(rival.locator("[data-release]")).toHaveAttribute("data-release", published);
  await rival.locator('input[type="password"]').fill(editor);
  await rival.getByLabel("Публичное пояснение").fill("Сверить год выпуска с титулом.");
  await go(detail(revoked));
  await visible(page.locator("[data-release]"));
  await admin.getByLabel("Идентификатор программы").fill(revoked);
  await load.click();
  await visible(admin.locator("[data-release]"));
  await token.fill(editor);
  const reason = "Учебная проверка отзыва перед повторной сверкой набора 2024 года";
  await expect(button("Снять с публикации", admin)).toBeDisabled();
  await admin.getByLabel("Причина снятия с публикации").fill(reason);
  const revokePath = "/api/v2/programs/" + encodeURIComponent(revoked) + "/revoke";
  const revokeUrl = origin + revokePath;
  let dropped, firstBody;
  await admin.route(revokeUrl, async route => {
    try {
      firstBody = route.request().postData();
      dropped = await route.fetch({ maxRedirects: 0 });
      traceResponse(dropped, true);
    } finally {
      await route.abort("connectionreset");
    }
  }, { times: 1 });
  admin.once("dialog", dialog => dialog.accept());
  await button("Снять с публикации", admin).click();
  await visible(admin.getByText(/Подтверждение не получено/));
  await expect(admin.locator("[data-receipt]")).toHaveCount(0);
  assert.equal(dropped.status(), 200);
  const original = await dropped.json();
  assert.equal(original.action, "revoke");
  assert.equal(original.id, revoked);
  assert.equal(original.replayed, false);
  assert.equal(original.release_id, dropped.headers()["x-release-id"]);
  const command = JSON.parse(firstBody);
  assert.ok(command.command_id);
  assert.equal(command.expected_release_id, published);
  assert.equal(command.reason, reason);
  const refreshed = admin.waitForResponse(origin + "/api/v2/programs/" + encodeURIComponent(revoked));
  await admin.evaluate(() => window.dispatchEvent(new Event("focus")));
  assert.equal((await refreshed).status(), 404);
  await visible(admin.getByText("Карточка недоступна в этом выпуске.", { exact: true }));
  await expect(admin.locator("[data-release]")).toHaveCount(0);
  finish();
  step = "revocation";
  const repeated = admin.waitForResponse(revokeUrl);
  await button("Повторить ту же команду", admin).click();
  const replay = await repeated;
  assert.equal(replay.status(), 200);
  assert.equal(replay.request().postData(), firstBody);
  assert.deepEqual(await replay.json(), { ...original, replayed: true });
  const firstRequest = dropped.headers()["x-request-id"];
  const retryRequest = replay.headers()["x-request-id"];
  assert.notEqual(firstRequest, retryRequest);
  assert.equal(evidence.requests.filter(r => r.path === revokePath).length, 2);
  evidence.revokeReplay = { release_id: original.release_id, firstRequest, retryRequest, identical: true, replayed: true };
  await visible(admin.getByText("Повтор ранее выполненной команды."));
  await expect(button("Повторить ту же команду", admin)).toHaveCount(0);
  await visible(admin.locator("[data-receipt]"));
  const withdrawn = await admin.locator("[data-receipt]").getAttribute("data-receipt");
  assert.ok(withdrawn && withdrawn !== published);
  assert.equal(withdrawn, original.release_id);
  await visible(page.getByText("Карточка недоступна в этом выпуске."));
  assert.equal(await page.locator("[data-release]").count(), 0);
  finish();
  step = "other-editor-withdrawal";
  const invalid = rival.waitForResponse(response =>
    new URL(response.url()).pathname === "/api/v2/programs/" + revoked + "/publish");
  await button("Опубликовать уточнение", rival).click();
  assert.equal((await invalid).status(), 409);
  await visible(rival.getByText("Карточка недоступна в этом выпуске.", { exact: true }));
  await expect(rival.locator("[data-release]")).toHaveCount(0);
  await expect(rival.getByLabel("Публичное пояснение")).toHaveCount(0);
  await expect(button("Опубликовать уточнение", rival)).toHaveCount(0);
  await button("Сохранить в этой вкладке", rival).click();
  await expect(button("Вернуть черновик", rival)).toHaveCount(0);
  await button("Удалить копию", rival).click();
  await expect(button("Удалить копию", rival)).toHaveCount(0);
  await separate.close();
  finish();
  step = "history-after-withdrawal";
  await token.fill(reviewer);
  await button("Открыть историю", admin).click();
  await visible(history);
  assert.equal(await history.locator("[data-release]").getAttribute("data-release"), published);
  await admin.close();
  finish();
  step = "withdrawal-history";
  const auditContext = await isolatedContext();
  const audit = await auditContext.newPage();
  await go("/editor?id=" + encodeURIComponent(revoked), audit);
  const auditKey = audit.locator('input[type="password"]');
  await auditKey.fill(reviewer);
  const entered = withdrawn.replaceAll("-", "").toUpperCase();
  await audit.getByLabel("Идентификатор выпуска").fill(entered);
  const auditPath = "/api/v2/programs/" + revoked + "/history/" + entered + "/withdrawal";
  const pending = audit.waitForResponse(response => new URL(response.url()).pathname === auditPath);
  await button("Проверить снятие с публикации", audit).click();
  const response = await pending;
  assert.equal(response.status(), 200);
  const record = await response.json();
  assert.equal(record.id, revoked);
  assert.equal(record.release_id, withdrawn);
  assert.equal(record.previous_release_id, published);
  assert.equal(record.reason_status, "recorded");
  assert.equal(record.reason, reason);
  assert.equal(record.source_sha256, response.headers()["x-source-id"]);
  assert.equal(response.headers()["x-release-id"], withdrawn);
  assert.ok(record.decision_id);
  const panel = audit.getByRole("region", { name: "Снятие с публикации" });
  for (const value of [reason, withdrawn, published, record.decision_id, record.source_sha256]) {
    await visible(panel.getByText(value, { exact: true }));
  }
  await auditKey.fill("");
  await expect(panel).toHaveCount(0);
  await auditContext.close();
  evidence.withdrawal = { release_id: withdrawn, decision_id: record.decision_id, previous_release_id: published };
  finish();
}

async function academic() {
  step = "bmstu";
  await go("/programs?scope=bmstu");
  await visible(page.getByRole("heading", { name: "Каталог программ" }));
  finish();
  step = "bmstu-query-bookmark";
  await go("/programs?q=01.03.03");
  const academicSearch = page.getByRole("link", { name: "Искать в каталоге МГТУ", exact: true });
  await expect(page.getByRole("searchbox")).toHaveValue("01.03.03");
  await expect(academicSearch).toHaveAttribute("href", "/programs?q=01.03.03&scope=bmstu");
  await page.getByRole("link", { name: "Сбросить", exact: true }).focus();
  await page.keyboard.press("Tab");
  await expect(academicSearch).toBeFocused();
  assert.ok(await academicSearch.evaluate(el => {
    const css = getComputedStyle(el);
    return css.outlineStyle !== "none" && parseFloat(css.outlineWidth) > 0 &&
      el.getBoundingClientRect().height >= 44;
  }));
  await page.keyboard.press("Enter");
  await expect(page).toHaveURL(origin + "/programs?q=01.03.03&scope=bmstu");
  await expect(page.locator("#program-search")).toHaveValue("01.03.03");
  await visible(page.locator('[data-program-code="01.03.03-02"]'));
  finish();
  step = "bmstu-code-bookmark";
  await go("/programs?code=01.03.02");
  const search = page.locator("#program-search");
  await expect(search).toHaveValue("01.03.02");
  await search.fill("01.03.03");
  await expect(page).toHaveURL(url => url.searchParams.get("scope") === "bmstu"
    && url.searchParams.get("q") === "01.03.03" && !url.searchParams.has("code"));
  await visible(page.locator('[data-program-code="01.03.03-02"]'));
  await button("Сбросить фильтры").click();
  await expect(page).toHaveURL(origin + "/programs?scope=bmstu");
  await expect(search).toHaveValue("");
  finish();
  step = "bmstu-direction-bookmark";
  await go("/programs?direction=01.03.02");
  const direction = page.locator("#direction-filter");
  await expect(direction).toHaveValue("01.03.02");
  await direction.selectOption("");
  await expect(page).toHaveURL(origin + "/programs?scope=bmstu");
  await expect(direction).toHaveValue("");
  await visible(search);
  finish();
  step = "bmstu-program";
  await go("/programs?scope=bmstu&groupBy=all");
  await page.locator('[data-program-code="01.03.02-01"] a').first().click();
  await visible(page.getByRole("heading", { name: "Содержание программы" }));
  const detail = await page.locator("main").innerText();
  assert.match(detail, /Русский язык\s+от 46\s+Математика\s+от 46/);
  assert.match(detail, /Один вариант на выбор\s+Физика\s+от 46\s+Информатика и ИКТ\s+от 46/);
  assert.match(detail, /Числовой проходной в карточке не указан/);
  finish();
  await profile();
}

async function recheckAfterDisconnect() {
  step = "offline-recheck";
  const displayed = page.locator("[data-release]");
  const release = await displayed.getAttribute("data-release");
  assert.ok(release);
  const focus = () => page.evaluate(() => { window.dispatchEvent(new Event("focus")); });
  await context.setOffline(true);
  try {
    await focus();
    await visible(page.getByRole("alert").filter({ hasText: "Не удалось получить подтверждённые данные" }));
    assert.equal(await displayed.count(), 0);
    assert.equal(await page.getByRole("heading", { name: "Условия поступления" }).count(), 0);
  } finally {
    await context.setOffline(false);
  }
  await focus();
  await expect(displayed).toHaveAttribute("data-release", release);
  finish();
}

// A matching card can already be visible in the previous list when a select
// changes. Wait for the new URL, its API response and that exact ordered list.
// A temporary loading state must never count as a successful negative check.
async function setCatalogFilter(field, value, organization, year = null, q = null, apply = null) {
  const match = url => url.searchParams.get("organization") === organization
    && url.searchParams.get("year") === year && url.searchParams.get("q") === q
    && !url.searchParams.has("after") && !url.searchParams.has("expected_release_id");
  const check = { field, value, stage: "response" };
  (evidence.filters ??= []).push(check);
  const [response] = await Promise.all([
    page.waitForResponse(response => {
      const url = new URL(response.url());
      return url.origin === origin && url.pathname === "/api/v2/programs" && match(url);
    }),
    apply ? apply() : page.getByRole("combobox", { name: field === "year" ? "Год набора" : "Вуз", exact: true }).selectOption(value),
  ]);
  assert.equal(response.status(), 200);
  const batch = await response.json();
  check.stage = "payload";
  assert.ok(batch.release_id && batch.manifest_sha256 && batch.items.length);
  assert.equal(response.headers()["x-release-id"], batch.release_id);
  assert.equal(response.headers()["x-source-id"], batch.manifest_sha256);
  assert.ok(batch.items.every(item => item.organization === organization
    && (!year || String(item.cohort) === year) && item.release_id === batch.release_id));
  check.stage = "display";
  await expect(page).toHaveURL(url => url.pathname === "/programs" && match(url));
  const ids = batch.items.map(item => item.id);
  await expect.poll(() => page.locator("[data-cohort]").evaluateAll(rows => rows.map(row => row.dataset.cohort)),
    { timeout: 20000 }).toEqual(ids);
  await expect(page.locator("small code").filter({ hasText: batch.release_id }).first()).toHaveText(batch.release_id);
  check.count = ids.length;
  check.stage = "complete";
}

async function polytechnic() {
  step = "polytechnic-search";
  await page.setViewportSize({ width: 390, height: 844 });
  await go("/programs");
  await visible(page.locator("[data-cohort]").first());
  if (env.DB2_FULL === "1") {
    await page.getByRole("link", { name: "Следующая страница" }).press("Enter");
    await visible(page.getByRole("link", { name: "К началу списка" }));
  }
  await setCatalogFilter("organization", "spb", "spb");
  await expect.poll(() => new URL(page.url()).searchParams.get("organization")).toBe("spb");
  for (const key of ["after", "expected_release_id"]) assert.ok(!new URL(page.url()).searchParams.has(key));
  await visible(cohort("spb-se-2026"));
  await setCatalogFilter("year", "2026", "spb", "2026");
  await visible(cohort("spb-se-2026"));
  await expect(page.locator("[data-cohort]:not([data-cohort^='spb-'])")).toHaveCount(0);
  await expect(page.locator("[data-cohort]:not([data-cohort$='-2026'])")).toHaveCount(0);
  const variants = await page.locator("[data-cohort]").count();
  assert.ok([1, 5].includes(variants));
  if (env.DB2_FULL === "1") assert.equal(variants, 5);
  finish();
  step = "rapid-filters";
  // Deliver both changes in one browser task. This also covers a router
  // transition that has started but hasn't committed the first selection.
  for (const first of ["organization", "year"]) {
    await go("/programs");
    await visible(page.locator("[data-cohort]").first());
    await setCatalogFilter("pair", first, "spb", "2026", null, () =>
      page.evaluate(first => {
        const [organization, year] = document.querySelectorAll("main select");
        const fields = [[organization, "spb"], [year, "2026"]];
        if (first === "year") fields.reverse();
        for (const [select, value] of fields) {
          select.value = value;
          if (select.value !== value) throw Error("Missing filter option");
          select.dispatchEvent(new Event("change", { bubbles: true }));
        }
      }, first));
    await expect(page.getByRole("combobox", { name: "Вуз", exact: true })).toHaveValue("spb");
    await expect(page.getByRole("combobox", { name: "Год набора", exact: true })).toHaveValue("2026");
    await expect(page.locator("[data-cohort]")).toHaveCount(variants);
  }
  finish();
  step = "polytechnic-admission";
  await cohort("spb-se-2026").getByRole("link", { name: "Подробнее" }).click();
  await visible(page.getByText(/Минимум по каждому из этих испытаний — 47 баллов/));
  await visible(page.getByText(/математика, физика или информатика на выбор/));
  const sha = "c8c47a03d0206fc5ca551ce8aadb4cd46cef4f24a8e421cb80de186cd71bbe02";
  await visible(page.getByText(sha, { exact: true }).first());
  assert.ok(evidence.requests.some(r => r.path.endsWith("/spb-se-2026") && r.source === sha));
  assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth));
  finish();
  if (variants === 5) {
    step = "polytechnic-distinct-variants";
    await go("/programs?organization=spb&year=2026&q=09.03.04");
    await visible(cohort("spb-spo-2026"));
    for (const id of ["spb-online-2026", "spb-spo-2026", "spb-vo-2026"]) {
      await cohort(id).getByRole("button", { name: "Добавить в сравнение" }).click();
    }
    await page.getByRole("link", { name: /К сравнению/ }).click();
    await visible(page.getByRole("heading", { name: "Сравнение программ", exact: true }));
    await visible(page.getByText(/профильное СПО, 3 года/));
    await visible(page.getByText(/высшее образование, 2,5 года/));
    await visible(page.getByText(/ускоренная онлайн-программа/));
    await visible(page.getByText(/59–60, строка 3/).first());
    assert.equal(new Set(await page.locator("[data-release]").allTextContents()).size, 1);
    await go(detail("spb-se-2025"));
    await visible(page.getByText(/Набор 2025/));
    assert.equal(await page.getByText(/47 баллов/).count(), 0);
    await visible(page.getByText(/математика 45, физика 40, информатика 45, русский язык 50/));
    finish();
    step = "polytechnic-paid-and-foreign";
    for (const id of ["spb-evening-spo-2025", "spb-evening-vo-2025"]) {
      await go(detail(id));
      await visible(page.getByText(/Отдельный конкурс на платные места. Третьего испытания нет/));
      await visible(page.getByText(/основы непрерывного образования 50, информационные технологии 45/));
      assert.equal(await page.getByText(/09.03.04_03/).count(), 0);
    }
    for (const year of [2025, 2026]) {
      await go(detail("spb-foreign-" + year));
      await visible(page.getByText(/Можно выбрать этот перечень или общий/));
      if (year === 2026) await visible(page.getByText(/Mathematics, Русский язык для иностранных граждан, Computer science/));
    }
    finish();
  }
}

async function verifyExams(card) {
  await page.getByText("Версии и решение о проверке", { exact: true }).click();
  const text = await page.locator("main").innerText();
  for (const id of [card.program_version_id, card.direction_version_id, card.review_decision_id]) {
    assert.ok(id && text.includes(id));
  }
  for (const id of [card.curriculum_release, card.implementation_version_id]) {
    if (id) assert.ok(text.includes(id));
  }
  for (const [index, entry] of card.admission.entries()) {
    const container = page.locator("[data-admission='" + index + "']");
    assert.ok((await container.innerText()).includes(entry.source.sha256));
    if (!entry.exams.length) {
      assert.equal(await container.locator("table").count(), 0);
      continue;
    }
    await container.getByText("Предметы и минимумы", { exact: true }).click();
    const groups = [...new Set(entry.exams.map(exam => exam.basis))];
    const tables = container.getByRole("table");
    await expect(tables).toHaveCount(groups.length);
    for (const [pos, basis] of groups.entries()) {
      const table = tables.nth(pos);
      const caption = [basis, entry.year, entry.source.id].join(" · ");
      await expect(table.locator("caption")).toHaveText(caption);
      const expected = entry.exams.filter(e => e.basis === basis).map(e => [
        String(e.slot ?? "—"), e.subject, e.funding ?? "—",
        e.minimum_state === "not_applicable" ? "Не применяется" : e.minimum_state === "known" ? String(e.minimum) : "Нет сведений",
        e.applicability === "limited" ? "Ограниченный охват" : e.applicability === "conflicting" ? "Противоречие" : "",
      ]);
      const actual = await table.locator("tbody tr").evaluateAll(rows => rows.map(({ cells }) => [
        cells[0].textContent, cells[1].firstChild.textContent, cells[2].textContent, cells[3].textContent,
        cells[1].querySelector("small")?.textContent ?? "",
      ]));
      assert.deepEqual(actual, expected);
      evidence.examRows += actual.length;
    }
  }
}

async function mobileCatalog() {
  evidence.examRows = 0;
  step = "all-organizations";
  const waitPage = after => page.waitForResponse(r => {
    const url = new URL(r.url());
    return url.pathname === "/api/v2/programs" && url.searchParams.get("limit") === "20"
      && url.searchParams.get("after") === after && r.ok();
  });
  const request = waitPage(null);
  await go("/programs");
  let batch = await (await request).json();
  const { facets, release_id: release } = batch;
  assert.equal(batch.items.length, 20);
  assert.ok(batch.next_after);
  const items = [];
  const next = page.getByRole("link", { name: "Следующая страница" });
  const first = page.getByRole("link", { name: "К началу списка" });
  for (;;) {
    assert.equal(batch.release_id, release);
    await visible(cohort(batch.items[0].id));
    await expect(page.locator("[data-cohort]")).toHaveCount(batch.items.length);
    assert.deepEqual(await page.locator("[data-cohort]").evaluateAll(rows => rows.map(row => row.dataset.cohort)),
      batch.items.map(item => item.id));
    items.push(...batch.items);
    assert.equal(new Set(items.map(item => item.id)).size, items.length);
    if (!batch.next_after) break;
    assert.equal(batch.next_after, items.at(-1).id);
    const response = waitPage(batch.next_after);
    await next.press("Enter");
    const result = await response;
    assert.equal(new URL(result.url()).searchParams.get("expected_release_id"), release);
    batch = await result.json();
  }
  await expect(next).toHaveCount(0);
  await visible(first);
  finish();
  step = "catalog-navigation";
  await page.goBack();
  await visible(cohort(items[0].id));
  await page.goForward();
  await visible(cohort(batch.items[0].id));
  await first.press("Enter");
  await visible(cohort(items[0].id));
  await next.click();
  await visible(first);
  await page.getByPlaceholder("Название или код").pressSequentially("09.03.04");
  await expect.poll(() => new URL(page.url()).searchParams.get("q")).toBe("09.03.04");
  for (const key of ["after", "expected_release_id"]) assert.ok(!new URL(page.url()).searchParams.has(key));
  assert.equal(items.length, after ? 39 : 40);
  assert.equal(items.some(item => item.id === revoked), !after);
  assert.deepEqual(new Set(items.map(item => item.organization)), new Set(facets.organizations.map(item => item.organization)));
  assert.ok(facets.organizations.length >= 7);
  finish();
  for (const card of items) {
    step = "mobile-" + card.id;
    await go("/programs?organization=" + encodeURIComponent(card.organization));
    await visible(cohort(card.id));
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth));
    await cohort(card.id).getByRole("link", { name: "Подробнее" }).click();
    await visible(page.getByRole("heading", { name: card.name, level: 1, exact: true }));
    assert.equal(await page.locator("[data-release]").getAttribute("data-release"), release);
    const text = await page.locator("main").innerText();
    assert.ok(text.includes(card.source.sha256));
    assert.ok(text.includes(card.campus ?? "Кампус не подтверждён"));
    assert.ok(text.includes(card.cohort == null ? "Год не указан" : "Набор " + card.cohort));
    if (card.coverage === "parsed") assert.ok(text.includes("Учебный план"));
    if (card.coverage === "outline") assert.ok(text.includes("Опубликована только схема."));
    const route = page.locator("[data-admission-route]");
    if (card.route) {
      const expected = card.route;
      await expect(route).toHaveAttribute("data-admission-route", expected.program);
      await expect(route).toContainText(expected.scope === "direction" ? "по направлению" : "по программе");
      for (const field of [expected.name, expected.code, expected.study_form]) await expect(route).toContainText(field);
      if (expected.delivery_mode === "online") await expect(route).toContainText("онлайн");
      if (expected.duration_months !== null) await expect(route).toContainText(expected.duration_months + " мес.");
      else await expect(route).not.toContainText(" мес.");
    } else await expect(route).toHaveCount(0);
    await verifyExams(card);
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth));
    finish();
  }
  assert.equal(evidence.examRows, 97);
}

async function university() {
  step = "home";
  await go("/");
  await page.locator("main").getByRole("link", { name: /каталог программ/i }).first().click();
  await visible(page.locator("[data-cohort]").first());
  finish();
  step = "search";
  const search = page.getByPlaceholder("Название или код");
  await search.fill("несуществующая-программа-нет-результатов");
  await visible(page.getByText(/Совпадений нет/));
  for (const delay of [0, 180]) {
    const term = delay ? "09.03.04" : "09.03";
    await search.fill("");
    await search.pressSequentially(term, { delay });
    await expect.poll(() => new URL(page.url()).searchParams.get("q")).toBe(term);
    await expect(search).toHaveValue(term);
  }
  await visible(cohort(target));
  await setCatalogFilter("organization", "nn", "nn", null, "09.03.04");
  await visible(cohort(target));
  await setCatalogFilter("year", "2025", "nn", "2025", "09.03.04");
  await visible(cohort(target));
  assert.equal(await cohort(revoked).count(), 0);
  finish();
  step = "year-bookmark";
  await go("/programs?organization=nn&year=02025&q=09.03.04");
  await visible(cohort(target));
  await expect(page.getByLabel("Год набора")).toHaveValue("2025");
  await expect(page.getByRole("option", { name: /набор недоступен/ })).toHaveCount(0);
  await expect(cohort(revoked)).toHaveCount(0);
  finish();
  step = "admission-card";
  await cohort(target).getByRole("button", { name: "Добавить в сравнение" }).click();
  await cohort(target).getByRole("link", { name: "Подробнее" }).click();
  await visible(page.getByRole("heading", { name: "Условия поступления" }));
  await visible(page.getByRole("heading", { name: "Учебный план" }));
  await visible(page.getByText(/информатика 44 или физика 39/));
  await visible(page.getByText(/Приложение 2, с. 4, 09.03.04, СОО/));
  finish();
  step = "exam-alternatives";
  await page.getByText("Предметы и минимумы", { exact: true }).click();
  const exams = page.getByRole("table", { name: /СОО · 2025/ });
  await visible(exams);
  for (const [subject, slot, score] of [["Профильная математика", "1", "40"], ["Информатика", "2", "44"],
    ["Физика", "2", "39"], ["Русский язык", "3", "40"]]) {
    const row = exams.getByRole("row").filter({ hasText: subject });
    await expect(row.getByRole("cell")).toHaveText([slot, "—", score]);
    await visible(row.getByText("Ограниченный охват"));
  }
  finish();
  step = "choices";
  const option = n => page.getByRole("checkbox", { name: new RegExp("План!A" + n + ":CY" + n) });
  const ground = page.locator('[data-ground="' + expectedGround + '"]');
  for (const n of [63, 66, 71]) await option(n).check();
  await visible(page.getByText(/Внутри групп требования выполнены/));
  await visible(ground.first());
  await visible(page.getByText(/B\/01\.5/).first());
  await visible(ground.first().getByText(/Частичное соответствие/));
  await option(71).uncheck();
  await option(72).check();
  await visible(page.getByText(/Внутри групп требования выполнены/));
  await visible(ground.first());
  await option(67).check();
  await visible(page.getByText(/Выбор несовместим/));
  assert.equal(await ground.count(), 0);
  await option(66).uncheck();
  await visible(page.getByText(/Внутри групп требования выполнены/));
  assert.equal(await ground.count(), 0);
  await page.getByLabel("Найти предмет").fill("Java");
  await visible(page.locator("summary").filter({ hasText: /Java/i }).first());
  finish();
  if (after) {
    step = "post-restore";
    await visible(page.getByText(note, { exact: true }));
    await go(detail(revoked));
    await visible(page.getByText("Карточка недоступна в этом выпуске."));
    finish();
  } else {
    step = "comparison";
    await go("/programs?organization=nn");
    await cohort(revoked).getByRole("button", { name: "Добавить в сравнение" }).click();
    await go("/programs");
    await visible(page.locator("[data-cohort]").first());
    const next = page.getByRole("link", { name: "Следующая страница" });
    if (await next.isVisible()) await next.click();
    await cohort("spb-se-2026").getByRole("button", { name: "Добавить в сравнение" }).click();
    await page.getByRole("link", { name: /К сравнению/ }).click();
    await visible(page.getByRole("heading", { name: "Сравнение программ", exact: true }));
    for (const year of [2024, 2025, 2026]) await visible(page.getByText(new RegExp("Набор " + year)));
    const ids = await page.locator("[data-release]").allTextContents();
    assert.equal(ids.length, 3);
    await visible(page.getByText(/Минимум по каждому из этих испытаний — 47 баллов/));
    await visible(page.getByText(/нет подтверждённых условий поступления/));
    assert.equal(new Set(ids).size, 1);
    finish();
    await academic();
    step = "return-to-cohort";
    await go(detail(target));
    await visible(page.locator("[data-release]"));
    finish();
    if (!readOnly) await edit();
  }
}

try {
  if (env.DB2_SPB_ONLY === "1") {
    await polytechnic();
    await recheckAfterDisconnect();
    if (env.DB2_FULL === "1") await mobileCatalog();
  } else if (env.DB2_PROFILE_ONLY === "1") {
    await academic();
  } else {
    await university();
    assert.ok(evidence.requests.some(r => r.path === "/api/v2/programs" && r.status === 200));
  }
  step = "trace";
  assert.equal(evidence.pageErrors + evidence.forbidden, 0);
  for (const r of evidence.requests) {
    assert.ok(r.mode === "db2" && r.request && r.noStore);
    if (r.status < 300) assert.ok(r.release && r.source);
    else if (r.status === 409 && r.path === "/api/v2/programs/" + target + "/evaluate") {
      assert.ok(evidence.checks.includes("other-reader-conflict"));
    }
    else if (r.status === 409 && r.path === "/api/v2/programs/" + target + "/publish") {
      assert.ok(evidence.checks.includes("competing-correction") && evidence.checks.includes("restore-conflict"));
    }
    else if (r.status === 409 && r.path === "/api/v2/programs/" + revoked + "/publish") {
      assert.ok(evidence.checks.includes("other-editor-withdrawal"));
    }
    else if (r.status === 409) {
      assert.equal(r.path, "/api/v2/programs");
      assert.ok(evidence.checks.includes("stale-continuation"));
    }
    else if (r.status === 403) assert.equal(r.path, "/api/v2/programs/" + target + "/publish");
    else {
      assert.equal(r.status, 404);
      assert.equal(r.path, "/api/v2/programs/" + revoked);
    }
  }
  finish();
  evidence.result = "PASS";
} catch {
  // Avoid Playwright call logs, which could contain the temporary credentials.
  evidence.result = "FAIL";
  evidence.failed = step;
  process.exitCode = 1;
} finally {
  evidence.elapsedMs = Math.round(performance.now() - startedAt);
  await browser.close();
  if (env.DB2_WEB_REPORT) await writeFile(env.DB2_WEB_REPORT, JSON.stringify(evidence, null, 2) + "\n");
  console.log(JSON.stringify(evidence));
}
