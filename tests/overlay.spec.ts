import { test, expect } from "@playwright/test";

test.use({
  viewport: { width: 400, height: 120 },
  colorScheme: "light",
});

test.describe("recording overlay", () => {
  test("renders the live card as opaque monochrome glass", async ({
    page,
  }, testInfo) => {
    await page.goto("/src/overlay/index.html");
    await page.evaluate(() => {
      document.body.style.background =
        "linear-gradient(120deg, #d7d7d2 0 35%, #777 35% 65%, #f4f4f0 65%)";
      const root = document.getElementById("root");
      if (!root) throw new Error("overlay root is missing");
      root.innerHTML = `
        <div class="ov-stage">
          <div class="scard open">
            <div class="stext"><div class="stext-clip"><div class="stext-cap">
              <p><span class="committed">La trascrizione compare mentre parli</span><span class="scaret"></span></p>
            </div></div></div>
            <div class="sbase">
              <div class="sbase-l"><span class="sdot"></span></div>
              <div class="swave"><i style="height:5px"></i><i style="height:11px"></i><i style="height:17px"></i><i style="height:9px"></i><i style="height:14px"></i></div>
              <div class="sbase-r"><span class="stimer" style="opacity:1">0:08</span><button class="sx" aria-label="cancel">×</button></div>
            </div>
          </div>
        </div>`;
    });

    const card = page.locator(".scard");
    await expect(card).toBeVisible();
    expect(
      await card.evaluate((node) => getComputedStyle(node).backdropFilter),
    ).toContain("blur");
    await page.screenshot({ path: testInfo.outputPath("overlay-light.png") });

    await page.emulateMedia({ colorScheme: "dark" });
    expect(
      await card.evaluate((node) => getComputedStyle(node).backgroundColor),
    ).toContain("22, 22, 22");
    await page.screenshot({ path: testInfo.outputPath("overlay-dark.png") });
  });
});
