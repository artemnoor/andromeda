import { expect, test } from "@playwright/test";

test("mobile catalog keeps favorites separate and replaces exactly one selection", async ({ page }) => {
  test.setTimeout(60_000);
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto("/programs?groupBy=all");
  const cards = page.locator("article[data-program-key]");
  await expect(cards.nth(12)).toBeVisible();
  await page.evaluate(() => document.fonts.ready.then(() => true));
  const first = cards.first();
  await first.getByRole("button", { name: "В избранное" }).click();
  await expect(page.locator("select[name=view] option[value=favorites]")).toHaveText("Избранное · 1");
  for (let i=0; i<4; i++) {
    const action = cards.nth(i).getByRole("button", { name: "Добавить в сравнение" });
    await action.evaluate(button => button.scrollIntoView({block:"center",behavior:"instant"}));
    await action.click();
    if (i < 3) await expect(cards.nth(i)).toHaveAttribute("data-selected", "true");
  }
  await expect(page.getByText("Какую программу заменить?")).toBeVisible();
  await expect(cards.nth(3)).toHaveAttribute("data-selected", "false");
  await page.locator(".ux-replace").first().click();
  await expect(cards.nth(3)).toHaveAttribute("data-selected", "true");
  await expect(first).toHaveAttribute("data-selected", "false");
  await expect(page.getByRole("link", { name: /Сравнить 3\/3/ })).toBeVisible();
  await expect(page.locator(".ux-dock a")).toHaveCSS("background-color","rgba(0, 0, 0, 0)");
  const dock = page.getByRole("complementary", { name: "Быстрое сравнение" });
  // Scroll deliberately so the dock finishes expanding before selecting a program.
  await page.evaluate(() => window.scrollTo({top:0,behavior:"instant"}));
  await dock.getByRole("button", { name: /Исключить из сравнения/ }).first().click();
  await dock.getByRole("button", { name: "Отменить удаление" }).click();
  await expect(cards.nth(3)).toHaveAttribute("data-selected", "true");
  await page.getByRole("combobox", { name: "Вид каталога" }).selectOption("favorites");
  await expect(cards).toHaveCount(1);
  await expect(first.getByRole("button", { name: "Убрать из избранного" })).toBeVisible();
  expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390);
});

test("clearing a search can be undone without losing the query", async ({ page }) => {
  await page.emulateMedia({ reducedMotion: "reduce" });
  await page.goto("/programs?groupBy=all");
  await expect(page.locator("article[data-program-key]").nth(12)).toBeVisible();
  const search = page.getByRole("searchbox", { name: "Поиск по каталогу" });
  await search.fill("математика");
  await page.getByRole("button", { name: "Сбросить фильтры" }).click();
  await expect(search).toHaveValue("");
  await page.getByRole("button", { name: "Отменить сброс" }).click();
  await expect(search).toHaveValue("математика");
  await expect(page.locator("article mark").first()).toBeVisible();
});

test("catalog keeps the published controls and compact card grid", async ({ page }) => {
  await page.goto("/programs");
  const view = page.getByLabel("Вид каталога");
  await expect(view).toHaveValue("direction");
  await expect(page.getByRole("heading",{name:"Направления подготовки",exact:true})).toBeVisible();
  const group = page.getByRole("link",{name:/Смотреть программы/}).first();
  await expect(group).toBeVisible();
  await expect(group.getByRole("heading")).toHaveCSS("font-family", /Manrope/);
  await expect(page.locator("main#main-content")).toBeVisible();
  await group.click();
  await expect(page.locator("article[data-program-key]").first()).toBeVisible();
  await view.selectOption("");
  await expect(page).toHaveURL(/groupBy=all/);
  await page.reload();
  await expect(view).toHaveValue("");
  await expect(page.locator("article[data-program-key]").nth(12)).toBeVisible();
  const search = page.getByRole("search", { name: "Поиск программ" });
  await expect(search.locator("select")).toHaveCount(3);
  await expect(search.getByRole("searchbox")).toHaveCSS("font-family", /Golos Text/);
  const card = page.locator("article[data-program-key]").first();
  for (const [width, columns, size] of [[390,1,"20.8px"],[1600,2,"24px"]] as const) {
    await page.setViewportSize({width,height:900});
    await expect.poll(()=>card.getByRole("heading").evaluate(el=>parseFloat(getComputedStyle(el).fontSize))).toBeCloseTo(parseFloat(size),1);
    await expect.poll(()=>card.evaluate(el=>getComputedStyle(el.parentElement!).gridTemplateColumns.split(" ").length)).toBe(columns);
    await expect(card.getByRole("link",{name:"Подробнее",exact:true})).toBeVisible();
  }
  await card.hover();
  await expect(card).toHaveCSS("translate","none");
  await expect(card).toHaveCSS("transform","none");
  await search.getByLabel("Вид каталога").selectOption("department");
  await expect(page.locator("article[data-program-key]")).toHaveCount(0);
  await expect(page.getByText("Смотреть программы").first()).toBeVisible();
  await expect(page.locator("#site-footer")).toHaveCount(1);
});
