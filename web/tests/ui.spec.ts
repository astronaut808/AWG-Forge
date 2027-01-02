import { randomBytes } from "node:crypto";
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { expect, test as base, type APIRequestContext, type Locator, type Page } from "@playwright/test";
import { messages, type Messages } from "../src/i18n";
import type { AppState, Client } from "../src/types";
import { profileTitle } from "../src/utils";

type Session = Awaited<ReturnType<APIRequestContext["storageState"]>>;

const test = base.extend<{ m: Messages; noPageErrors: void }, { session: Session }>({
  session: [async ({ playwright }, use, workerInfo) => {
    const baseURL = workerInfo.project.use.baseURL!;
    const request = await playwright.request.newContext({ baseURL });
    try {
      const response = await request.post("/api/login", {
        headers: { Origin: baseURL },
        data: { password: "browser-test-only" },
      });
      expect(response.status()).toBe(200);
      // Reuse a real session in memory, without weakening the login limiter.
      await use(await request.storageState());
    } finally {
      await request.dispose();
    }
  }, { scope: "worker" }],
  m: async ({ locale }, use) => {
    await use(messages[locale?.startsWith("ru") ? "ru" : "en"]);
  },
  noPageErrors: [async ({ page }, use) => {
    const errors: string[] = [];
    const cspErrors: string[] = [];
    page.on("console", (message) => {
      if (message.type() === "error" && /Content Security Policy|violates.*directive/i.test(message.text())) cspErrors.push(message.text());
    });
    page.on("pageerror", (error) => errors.push(error.message));
    await use();
    expect(errors).toEqual([]);
    expect(cspErrors).toEqual([]);
  }, { auto: true }],
});

async function expectActionLabels(page: Page) {
  const defects = await page.locator(".button").evaluateAll((buttons) => buttons.filter((button) => button.getBoundingClientRect().width > 0).flatMap((button) => {
    const lines = new Set<number>();
    const walker = document.createTreeWalker(button, NodeFilter.SHOW_TEXT);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      if (!node.textContent?.trim()) continue;
      const range = document.createRange(); range.selectNodeContents(node);
      for (const rect of Array.from(range.getClientRects())) if (rect.width > 0) lines.add(Math.round(rect.top));
    }
    return lines.size > 1 || button.scrollWidth > button.clientWidth + 1 ? [button.textContent?.trim()] : [];
  }));
  expect(defects).toEqual([]);
}

async function login(page: Page, m: Messages) {
  await page.goto("/");
  await expect(page.getByLabel(m.ui.username, { exact: true })).toHaveValue("");
  await page.getByLabel(m.ui.username, { exact: true }).fill("admin");
  await page.getByLabel(m.login.password, { exact: true }).fill("browser-test-only");
  await page.getByRole("button", { name: m.login.logIn, exact: true }).click();
  await expect(page.getByRole("button", { name: m.common.logOut, exact: true })).toBeVisible();
  await expect(page.getByRole("button", { name: m.ui.interfaceSettings, exact: true })).toBeVisible();
}

async function openDashboard(page: Page, m: Messages, session: Session) {
  await page.context().addCookies(session.cookies);
  await page.goto("/");
  await expect(page.getByRole("button", { name: m.common.logOut, exact: true })).toBeVisible();
  await expectActionLabels(page);
}

async function chooseOption(control: Locator, value: string) {
  await control.click();
  await control.page().locator(`[role="option"][value=${JSON.stringify(value)}]:visible`).click();
  await expect(control).toHaveAttribute("aria-expanded", "false");
}

async function openServerName(page: Page, m: Messages) {
  const identity = page.locator(".server-scope");
  if (await identity.isVisible()) {
    await identity.click();
  } else {
    await page.getByRole("button", { name: m.ui.interfaceSettings, exact: true }).click();
    await page.locator(".server-name-action").click();
  }
  await expect(page.getByRole("dialog", { name: m.serverName.title, exact: true })).toBeVisible();
}

test("server identity can be named, renamed and cleared without changing tunnel configuration", async ({ page, m, session }) => {
  await openDashboard(page, m, session);
  const before = await (await page.request.get("/api/state")).json() as AppState;
  try {
    for (const name of ["Moscow02", "Office7", ""]) {
      await openServerName(page, m);
      const dialog = page.getByRole("dialog");
      await dialog.getByLabel(m.serverName.name, { exact: true }).fill(name);
      await dialog.getByRole("button", { name: m.common.save, exact: true }).click();
      await expect(dialog).not.toBeVisible();
      await expect(page.locator(".server-scope strong")).toHaveText(name || m.ui.server);
      await expect(page.locator(".server-scope span")).toHaveText(new URL(page.url()).host);
      await page.reload();
      await openServerName(page, m);
      await expect(page.getByLabel(m.serverName.name, { exact: true })).toHaveValue(name);
      await page.keyboard.press("Escape");
      const after = await (await page.request.get("/api/state")).json() as AppState;
      expect(after.server_host).toBe(before.server_host);
      expect(after.tunnels).toEqual(before.tunnels);
    }
    await openServerName(page, m);
    const input = page.getByLabel(m.serverName.name, { exact: true });
    await input.fill("invalid-name");
    await page.getByRole("dialog").getByRole("button", { name: m.common.save, exact: true }).click();
    await expect(input).toBeFocused();
    expect(await input.evaluate((element: HTMLInputElement) => element.validity.patternMismatch)).toBe(true);
    await page.keyboard.press("Escape");
  } finally {
    const response = await page.request.patch("/api/server-name", { headers: { Origin: new URL(page.url()).origin }, data: { name: before.server_name || "" } });
    expect(response.ok()).toBe(true);
  }
});

async function selectTunnel(page: Page, m: Messages, name: string) {
  const picker = page.getByRole("combobox", { name: m.ui.selectedTunnel, exact: true });
  if (page.viewportSize()!.width <= 760) {
    await expect(picker).toBeVisible();
    await picker.click();
    await page.getByRole("option").filter({ hasText: `${name} ·` }).click();
  } else {
    await page.locator(".tunnel-choice").filter({ hasText: name }).click();
  }
}

async function openTunnelTools(page: Page, m: Messages) {
  const toggle = page.getByRole("button", { name: m.ui.searchAndFilter, exact: true });
  if (await toggle.isVisible() && await toggle.getAttribute("aria-expanded") === "false") await toggle.click();
}

async function createTunnel(page: Page, m: Messages, profile: string) {
  const name = `ui-${randomBytes(4).toString("hex")}`;
  const suggestion = page.waitForResponse((response) => {
    const url = new URL(response.url());
    return url.pathname === "/api/tunnels/suggestion" && url.searchParams.get("profile") === profile;
  });
  await page.getByRole("button", { name: m.common.createTunnel, exact: true }).click();
  const dialog = page.getByRole("dialog");
  await expect(dialog.getByRole("heading", { name: m.forms.createTunnelTitle, exact: true })).toHaveCount(1);
  await chooseOption(dialog.getByLabel(m.forms.protocol, { exact: true }), profile);
  const response = await suggestion;
  expect(response.status()).toBe(200);
  const defaults = await response.json();
  await expect(dialog.getByLabel(m.forms.listenPort, { exact: true })).toHaveValue(String(defaults.suggestion.port));
  if (page.viewportSize()!.width > 760) {
    const expectAlignedFields = async () => {
      for (const [left, right] of [[m.forms.protocol, m.forms.nameInterface], [m.forms.portSelection, m.forms.listenPort], [m.forms.ipv4Subnet, m.forms.egress]]) {
        const a = (await dialog.getByLabel(left, { exact: true }).boundingBox())!;
        const b = (await dialog.getByLabel(right, { exact: true }).boundingBox())!;
        expect(Math.abs(a.y - b.y)).toBeLessThanOrEqual(1);
        expect(a.x).toBeLessThan(b.x);
      }
    };
    await expectAlignedFields();
    await chooseOption(dialog.getByLabel(m.forms.portSelection, { exact: true }), "manual");
    await expectAlignedFields();
    await chooseOption(dialog.getByLabel(m.forms.portSelection, { exact: true }), "automatic");
  }
  await dialog.getByLabel(m.forms.nameInterface, { exact: true }).fill(name);
  await dialog.getByRole("button", { name: m.common.createTunnel, exact: true }).click();
  await expect(dialog).not.toBeVisible();
  const tunnel = page.getByRole("article").filter({ has: page.getByRole("heading", { name, exact: true }) });
  await expect(tunnel).toBeVisible();
  return tunnel;
}

async function createClient(page: Page, tunnel: Locator, m: Messages, name = "UI test client") {
  await tunnel.getByRole("button", { name: m.common.createClient, exact: true }).click();
  const dialog = page.getByRole("dialog");
  await dialog.getByLabel(m.forms.clientName, { exact: true }).fill(name);
  await dialog.getByRole("button", { name: m.common.createClient, exact: true }).click();
  await expect(dialog).not.toBeVisible();
  const client = tunnel.locator(".client-row").filter({ hasText: name });
  await expect(client).toBeVisible();
  await client.getByRole("button", { name: m.ui.clientActions, exact: true }).click();
  await expectActionLabels(page);
  await expect(client.getByRole("button", { name: m.ui.connectClient, exact: true })).toHaveCount(1);
  await expect(client.locator(".client-expansion button")).toHaveCount(4);
  await expect(client.getByRole("button", { name: /QR Amnezia|vpn:\/\/|^\.conf$/ })).toHaveCount(0);
  return client;
}

async function deleteTunnel(page: Page, tunnel: Locator, m: Messages) {
  const name = await tunnel.locator(".tunnel-head").getByRole("heading", { level: 2 }).innerText();
  await tunnel.getByRole("button", { name: m.ui.connection, exact: true }).click();
  await tunnel.getByRole("button", { name: m.common.delete, exact: true }).click();
  await page.getByRole("dialog").getByRole("button", { name: m.common.delete, exact: true }).click();
  await expect(page.locator(".tunnel-choice").filter({ hasText: name })).toHaveCount(0);
  const response = await page.request.get("/api/state");
  const state = await response.json();
  expect(state.tunnels.some((item: { name: string }) => item.name === name)).toBe(false);
}

async function expectContained(page: Page, container: Locator) {
  expect(await container.evaluate((element) => element.scrollWidth <= element.clientWidth + 1)).toBe(true);
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth + 1)).toBe(true);
}

async function expectLoginAlignment(page: Page) {
  const geometry = await page.locator(".login-stack").evaluate((stack) => {
    const card = stack.querySelector(".login-card")!.getBoundingClientRect();
    const footer = stack.querySelector(".app-footer")!;
    const items = Array.from(footer.children).map((item) => item.getBoundingClientRect());
    const left = Math.min(...items.map((rect) => rect.left));
    const right = Math.max(...items.map((rect) => rect.right));
    const centers = items.map((rect) => rect.top + rect.height / 2);
    const requiredMarkers = Array.from(stack.querySelectorAll(".mantine-InputWrapper-required")).map((marker) => {
      const label = marker.parentElement!.getBoundingClientRect();
      const rect = marker.getBoundingClientRect();
      return rect.top >= label.top && rect.bottom <= label.bottom + 1;
    });
    const controls = Array.from(stack.querySelectorAll(".mantine-InputWrapper-root"));
    const heights = controls.map((control) => control.querySelector(".mantine-Input-input")!.getBoundingClientRect().height);
    const labelSizes = controls.map((control) => Number.parseFloat(getComputedStyle(control.querySelector("label")!).fontSize));
    return { centerOffset: Math.abs((left + right - card.left - card.right) / 2), rowOffset: Math.max(...centers) - Math.min(...centers), requiredMarkers, heightDelta: Math.max(...heights) - Math.min(...heights), labelSizeDelta: Math.max(...labelSizes) - Math.min(...labelSizes) };
  });
  expect(geometry.centerOffset).toBeLessThanOrEqual(1);
  expect(geometry.rowOffset).toBeLessThanOrEqual(1);
  expect(geometry.requiredMarkers).toEqual([true, true]);
  expect(geometry.heightDelta).toBeLessThanOrEqual(1);
  expect(geometry.labelSizeDelta).toBe(0);
}

async function expectDecodedImage(image: Locator) {
  await expect(image).toBeVisible();
  await expect.poll(() => image.evaluate((element: HTMLImageElement) => element.complete && element.naturalWidth > 0)).toBe(true);
}

test("responsive sections and dialogs contain long labels without page overflow", async ({ page, m, session }, testInfo) => {
  test.setTimeout(60_000);
  await page.context().addCookies(session.cookies);
  const fixture = await (await page.request.get("/api/state")).json() as AppState;
  fixture.server_host = "vpn-administration-long-hostname.example.test";
  fixture.server_name = "AdministrationServer123456789012";
  const tunnel = fixture.tunnels[0];
  tunnel.name = "office-eu-west";
  const client: Client = {
    id: "layout-client", tunnel_id: tunnel.id, name: "Personal-workstation-with-a-long-name-for-layout-verification", notes: "Disposable layout fixture", enabled: true, active: false, expired: false,
    address: "10.20.0.2", revision: 1, needs_new_config: true, ever_connected: true,
    last_seen_at: "2026-11-01T12:00:00Z", expires_at: "2027-12-01T12:00:00Z", created_at: "2026-11-01T12:00:00Z", updated_at: "2026-11-01T12:00:00Z",
    runtime: { present: true, latest_handshake: 0, last_seen_at: "2026-11-01T12:00:00Z", rx_bytes: 123456789123, tx_bytes: 987654321987 },
    traffic: { enabled: true, rx_total: 123456789123, tx_total: 987654321987, limit_bytes: 2000000000000, limit_period: "rolling_30d", limit_usage_bytes: 1111111111110, exceeded: false },
  };
  tunnel.clients = [client, { ...client, id: "layout-client-2", name: "Phone", address: "10.20.0.3", needs_new_config: false }];
  await page.route("**/api/state", (route) => route.fulfill({ json: fixture }));
  await page.route("**/api/events", (route) => route.fulfill({ status: 204 }));
  await page.route("**/api/traffic-summary", (route) => route.fulfill({ json: { enabled: true, rows: [{ tunnel_id: tunnel.id, client_id: client.id, rx_total: 123456789123, tx_total: 987654321987, rx_today: 123456789, tx_today: 234567890, rx_7d: 1234567890, tx_7d: 2345678901, rx_30d: 12345678912, tx_30d: 23456789012, limit_bytes: 2000000000000 }] } }));
  await page.goto("/");
  await expect(page.locator(".app-shell")).toBeVisible();
  const widths = testInfo.project.name.startsWith("desktop") ? [1440, 1024, 768] : [390, 320];
  const defects: string[] = [];
  const evidenceDirectory = process.env.AWG_UI_EVIDENCE_DIR;
  if (evidenceDirectory) mkdirSync(evidenceDirectory, { recursive: true, mode: 0o700 });
  const capture = async (name: string, width: number) => {
    const overflow = await page.evaluate(() => ({ viewport: innerWidth, page: document.documentElement.scrollWidth }));
    if (overflow.page > overflow.viewport + 1) defects.push(`${width}/${name}: page width ${overflow.page} exceeds ${overflow.viewport}`);
    if (evidenceDirectory) await page.screenshot({ path: join(evidenceDirectory, `${testInfo.project.name}-${width}-${name}.png`), fullPage: !await page.getByRole("dialog").isVisible(), animations: "disabled" });
  };
  for (const width of widths) {
    await page.setViewportSize({ width, height: 900 });
    const headerHeights: number[] = [];
    for (const [id, label] of [["overview", m.ui.overview], ["tunnels", m.dashboard.tunnels], ["clients", m.tunnel.clients], ["traffic", m.maintenance.tabs.traffic], ["maintenance", m.common.maintenance]]) {
      await page.locator(".main-nav").getByRole("button", { name: label, exact: true }).click();
      if (id === "traffic") await expect(page.getByRole("button", { name: m.maintenance.refreshTraffic, exact: true })).toBeEnabled();
      if (id === "maintenance") await page.locator(".subtabs").getByRole("button", { name: m.maintenance.tabs.overview, exact: true }).click();
      headerHeights.push(await page.locator(".sidebar").evaluate((element) => element.getBoundingClientRect().height));
      if (width > 540 && (id === "overview" || id === "clients" || id === "tunnels")) {
        const aligned = await page.locator(".client-table:visible").evaluate((table) => {
          const edges = (row: Element) => Array.from(row.children, (cell) => {
            const { left, right } = cell.getBoundingClientRect();
            return [left, right];
          });
          const headers = edges(table.querySelector(".client-table-head")!);
          return Array.from(table.querySelectorAll(".client-summary")).every((row) =>
            edges(row).every((cell, column) => cell.every((edge, side) => Math.abs(edge - headers[column][side]) <= 1)));
        });
        if (!aligned) defects.push(`${width}/${id}: client table headers and rows have different column edges`);
      }
      if (width <= 540 && (id === "overview" || id === "clients" || id === "tunnels")) {
        const rows = await page.locator(".client-row:visible").evaluateAll((elements) => elements.map((element) => {
          const rx = element.querySelector(".rx")!.getBoundingClientRect(), tx = element.querySelector(".tx")!.getBoundingClientRect();
          const name = element.querySelector(".client-identity")!.getBoundingClientRect();
          return { overlap: rx.left < tx.right && tx.left < rx.right && rx.top < tx.bottom && tx.top < rx.bottom, nameWidth: name.width };
        }));
        if (rows.some((row) => row.overlap || row.nameWidth < 100)) defects.push(`${width}/${id}: client identity or counters overlap`);
      }
      await capture(id, width);
    }
    if (Math.max(...headerHeights) - Math.min(...headerHeights) > 1) defects.push(`${width}: sidebar height changes across sections`);
    await page.locator(".main-nav").getByRole("button", { name: m.dashboard.tunnels, exact: true }).click();
    const table = page.locator(".tunnel-card .client-table");
    if (width > 540) {
      await table.evaluate((element) => { element.scrollLeft = element.scrollWidth; });
      const withinTable = await table.getByRole("button", { name: m.ui.clientActions, exact: true }).first().evaluate((element) => {
        const bounds = element.closest(".client-table")!.getBoundingClientRect(), button = element.getBoundingClientRect();
        return button.left >= bounds.left && button.right <= bounds.right;
      });
      if (!withinTable) defects.push(`${width}: client actions cannot be reached by table scrolling`);
      await table.evaluate((element) => { element.scrollLeft = 0; });
    }
    await page.locator(".tunnel-tabs").getByRole("button", { name: m.ui.connection, exact: true }).click();
    await capture("connection", width);
    await page.locator(".tunnel-tabs").getByRole("button", { name: m.tunnel.clients, exact: true }).click();
    await page.getByRole("button", { name: m.common.createTunnel, exact: true }).click();
    await expect(page.getByRole("dialog")).toBeVisible();
    await capture("create-tunnel", width);
    const protocol = page.getByRole("dialog").getByRole("combobox", { name: m.forms.protocol, exact: true });
    await protocol.click();
    const menu = page.locator(".select-menu:visible");
    await expect(menu).toBeVisible();
    const bounds = await menu.boundingBox(), trigger = await protocol.boundingBox();
    if (!bounds || !trigger || Math.abs(bounds.x - trigger.x) > 1 || Math.abs(bounds.width - trigger.width) > 1 || bounds.x < 0 || bounds.x + bounds.width > width + 1 || bounds.y < 0 || bounds.y + bounds.height > 901) defects.push(`${width}: select menu detaches from its field or viewport`);
    await capture("protocol-open", width);
    await page.keyboard.press("Escape");
    await expect(menu).not.toBeVisible();
    await expect(page.getByRole("dialog")).toBeVisible();
    await expect(protocol).toBeFocused();
    await page.keyboard.press("Escape");
    await expect(page.getByRole("dialog")).not.toBeVisible();
    await expect(page.getByRole("button", { name: m.common.createTunnel, exact: true })).toBeFocused();
    const preferences = page.getByRole("button", { name: m.ui.interfaceSettings, exact: true });
    await preferences.click();
    await expect(page.getByRole("dialog").getByRole("group", { name: m.ui.theme, exact: true })).toBeVisible();
    const settings = page.getByRole("dialog");
    const inset = await settings.evaluate((dialog) => {
      const body = dialog.querySelector(".dialog-body")!.getBoundingClientRect();
      const fields = dialog.querySelector(".interface-settings")!.getBoundingClientRect();
      return Math.abs((fields.left - body.left) - (body.right - fields.right));
    });
    if (inset > 1) defects.push(`${width}: settings has unequal horizontal insets`);
    const settingsOverflow = await settings.locator(".interface-settings").evaluate((element) => element.scrollWidth > element.clientWidth + 1);
    if (settingsOverflow) defects.push(`${width}: interface settings contents are clipped`);
    await capture("interface-settings", width);
    await page.keyboard.press("Escape");
    await expect(preferences).toBeFocused();
    await openServerName(page, m);
    await capture("server-name", width);
    await page.keyboard.press("Escape");
    await page.locator(".main-nav").getByRole("button", { name: m.tunnel.clients, exact: true }).click();
    const firstClient = page.locator(".all-clients .client-row").first();
    const actions = firstClient.getByRole("button", { name: m.ui.clientActions, exact: true });
    if (await actions.getAttribute("aria-expanded") === "false") await actions.click();
    await firstClient.getByRole("button", { name: m.common.edit, exact: true }).click();
    await capture("client-settings", width);
    const expiration = page.getByRole("dialog").getByRole("combobox", { name: m.forms.expiration, exact: true });
    await expiration.click();
    const expirationMenu = page.locator(".select-menu:visible");
    await expect(expirationMenu).toBeVisible();
    const expirationBounds = await expirationMenu.boundingBox();
    if (!expirationBounds || expirationBounds.y < 0 || expirationBounds.y + expirationBounds.height > 901) defects.push(`${width}: expiration menu escapes viewport`);
    await capture("expiration-open", width);
    await page.keyboard.press("Escape");
    await expect(page.getByRole("dialog")).toBeVisible();
    await page.keyboard.press("Escape");
    await page.locator(".main-nav").getByRole("button", { name: m.common.maintenance, exact: true }).click();
    await page.locator(".subtabs").getByRole("button", { name: m.maintenance.tabs.backup, exact: true }).click();
    await capture("backup", width);
  }
  if (testInfo.project.name.startsWith("desktop")) {
    await page.setViewportSize({ width: 1440, height: 600 });
    const nav = page.locator(".main-nav");
    await nav.getByRole("button", { name: m.tunnel.clients, exact: true }).click();
    await page.evaluate(() => scrollTo(0, 0));
    await nav.getByRole("button", { name: m.dashboard.tunnels, exact: true }).click();
    await page.evaluate(() => scrollTo(0, 120));
    await expect.poll(() => page.evaluate(() => scrollY)).toBe(120);
    await nav.getByRole("button", { name: m.tunnel.clients, exact: true }).click();
    await expect.poll(() => page.evaluate(() => scrollY)).toBe(0);
    await nav.getByRole("button", { name: m.dashboard.tunnels, exact: true }).click();
    await expect.poll(() => page.evaluate(() => scrollY)).toBe(120);
  }
  expect(defects).toEqual([]);
});

test("long dropdown lists stay usable and preferences support keyboard selection", async ({ page, m, session }) => {
  await page.context().addCookies(session.cookies);
  const fixture = await (await page.request.get("/api/state")).json() as AppState;
  const extra = Array.from({ length: 24 }, (_, i) => ({ ...fixture.tunnels[0], id: `long-${i}`, name: `Office-workstation-private-network-with-long-name-${i}`, clients: [] }));
  fixture.tunnels.push(...extra);
  await page.route("**/api/state", (route) => route.fulfill({ json: fixture }));
  await page.route("**/api/events", (route) => route.fulfill({ status: 204 }));
  await page.setViewportSize({ width: 320, height: 640 });
  await page.goto("/#/tunnels");
  const picker = page.getByRole("combobox", { name: m.ui.selectedTunnel, exact: true });
  await picker.click();
  const menu = page.locator(".select-menu:visible");
  const bounds = (await menu.boundingBox())!;
  expect(bounds.x).toBeGreaterThanOrEqual(0);
  expect(bounds.x + bounds.width).toBeLessThanOrEqual(321);
  expect(bounds.y + bounds.height).toBeLessThanOrEqual(641);
  expect(await menu.evaluate((element) => element.scrollHeight > element.clientHeight)).toBe(true);
  await page.getByRole("option", { name: extra.at(-1)!.name + " · " + profileTitle(extra.at(-1)!.profile), exact: true }).click();
  await expect(picker).toHaveValue(extra.at(-1)!.name + " · " + profileTitle(extra.at(-1)!.profile));
  await page.getByRole("button", { name: m.ui.interfaceSettings, exact: true }).click();
  const group = page.getByRole("group", { name: m.ui.theme, exact: true });
  const light = group.getByRole("radio", { name: m.ui.lightTheme, exact: true });
  await light.check();
  await light.focus();
  await page.keyboard.press("ArrowRight");
  await expect(group.getByRole("radio", { name: m.ui.darkTheme, exact: true })).toBeChecked();
  await expect(page.locator("html")).toHaveAttribute("data-theme", "dark");
  await page.keyboard.press("Escape");
  await expect(page.getByRole("button", { name: m.ui.interfaceSettings, exact: true })).toBeFocused();
});

test("section navigation keeps the authenticated shell without a loading flash", async ({ page, m, session }) => {
  await openDashboard(page, m, session);
  const shell = await page.locator(".app-shell").elementHandle();
  const sidebar = await page.locator(".sidebar").elementHandle();
  let documentRequests = 0;
  let stateRequests = 0;
  page.on("request", (request) => {
    if (request.isNavigationRequest() && request.frame() === page.mainFrame()) documentRequests++;
    if (new URL(request.url()).pathname === "/api/state") stateRequests++;
  });
  await page.evaluate(() => {
    document.body.dataset.navigationFlash = "false";
    const observer = new MutationObserver((records) => {
      if (records.some((record) => Array.from(record.addedNodes).some((node) => node instanceof Element && (node.matches(".login-shell") || node.querySelector(".login-shell"))))) {
        document.body.dataset.navigationFlash = "true";
      }
    });
    observer.observe(document.getElementById("app")!, { childList: true, subtree: true });
  });
  for (const [id, label] of [
    ["tunnels", m.dashboard.tunnels], ["clients", m.tunnel.clients],
    ["traffic", m.maintenance.tabs.traffic], ["maintenance", m.common.maintenance],
    ["overview", m.ui.overview], ["clients", m.tunnel.clients], ["tunnels", m.dashboard.tunnels],
  ]) {
    const button = page.locator(".main-nav").getByRole("button", { name: label, exact: true });
    await button.click();
    await expect(button).toHaveAttribute("aria-current", "page");
    await expect(page).toHaveURL(new RegExp(`#/${id}$`));
    expect(await shell!.evaluate((element) => element.isConnected)).toBe(true);
    expect(await sidebar!.evaluate((element) => element.isConnected)).toBe(true);
    await expect(page.locator("body")).toHaveAttribute("data-navigation-flash", "false");
  }
  expect(documentRequests).toBe(0);
  expect(stateRequests).toBe(0);
  await page.goBack();
  await expect(page.locator(".main-nav button[aria-current=page]")).toHaveText(m.tunnel.clients);
  await page.goForward();
  await expect(page.locator(".main-nav button[aria-current=page]")).toHaveText(m.dashboard.tunnels);
});

test("returning to a section preserves search and data during a slow refresh", async ({ page, m, session }) => {
  let slow = false;
  let releaseRefresh: () => void = () => {};
  const refresh = new Promise<void>((resolve) => { releaseRefresh = resolve; });
  await page.route("**/api/traffic-summary", async (route) => {
    if (slow) await refresh;
    await route.fulfill({ json: { enabled: true, rows: [] } });
  });
  try {
    await openDashboard(page, m, session);
    await expect(page.locator(".overview-traffic")).toContainText(m.maintenance.noTrafficData);
    const overview = await page.locator(".overview").elementHandle();
    const nav = page.locator(".main-nav");
    await nav.getByRole("button", { name: m.tunnel.clients, exact: true }).click();
    const search = page.locator(".all-clients").getByRole("searchbox");
    await search.fill("Remember this search");
    const searchElement = await search.elementHandle();
    await nav.getByRole("button", { name: m.maintenance.tabs.traffic, exact: true }).click();
    await expect(page.locator(".content-page:visible")).toContainText(m.maintenance.noTrafficData);
    slow = true;
    await nav.getByRole("button", { name: m.tunnel.clients, exact: true }).click();
    await expect(search).toHaveValue("Remember this search");
    expect(await searchElement!.evaluate((element) => element.isConnected)).toBe(true);
    await nav.getByRole("button", { name: m.ui.overview, exact: true }).click();
    expect(await overview!.evaluate((element) => element.isConnected)).toBe(true);
    await expect(page.locator(".overview-traffic")).toContainText(m.maintenance.noTrafficData);
    await expect(page.locator(".overview-traffic")).not.toContainText(m.common.loading);
    await nav.getByRole("button", { name: m.maintenance.tabs.traffic, exact: true }).click();
    await expect(page.locator(".content-page:visible")).toContainText(m.maintenance.noTrafficData);
    await expect(page.locator(".content-page:visible")).not.toContainText(/Loading|Загрузка/);
  } finally {
    releaseRefresh();
  }
});

test("overview tunnel selection wins over a background addition while tunnels are hidden", async ({ page, m, session }) => {
  await openDashboard(page, m, session);
  const nav = page.locator(".main-nav");
  await nav.getByRole("button", { name: m.dashboard.tunnels, exact: true }).click();
  const originalName = await page.getByRole("article").getByRole("heading", { level: 2 }).innerText();
  await nav.getByRole("button", { name: m.ui.overview, exact: true }).click();
  const { suggestion } = await (await page.request.get("/api/tunnels/suggestion?profile=awg_2_0")).json();
  const backgroundName = `bg-${randomBytes(4).toString("hex")}`;
  const response = await page.request.post("/api/tunnels", {
    headers: { Origin: new URL(page.url()).origin },
    data: { profile: "awg_2_0", name: backgroundName, port: suggestion.port, automatic_port: true, subnet: suggestion.subnet, egress_mode: "wan" },
  });
  await expect(response).toBeOK();
  // Wait for the real SSE update while the tunnel Activity's effects are stopped.
  await expect(page.locator(".overview-card").filter({ hasText: backgroundName })).toBeVisible();
  await page.locator(".overview-card").filter({ hasText: originalName }).click();
  await expect(page.getByRole("article").getByRole("heading", { level: 2 })).toHaveText(originalName);
  await openTunnelTools(page, m);
  await page.getByRole("searchbox", { name: m.ui.searchTunnels, exact: true }).fill(backgroundName);
  await expect(page.getByRole("article").getByRole("heading", { level: 2 })).toHaveText(backgroundName);
  await nav.getByRole("button", { name: m.ui.overview, exact: true }).click();
  await page.locator(".overview-card").filter({ hasText: originalName }).click();
  await expect(page.getByRole("article").getByRole("heading", { level: 2 })).toHaveText(originalName);
  await selectTunnel(page, m, backgroundName);
  await deleteTunnel(page, page.getByRole("article"), m);
});

test("background tunnel addition preserves the active settings draft", async ({ page, m, session }) => {
  await openDashboard(page, m, session);
  await page.locator(".main-nav").getByRole("button", { name: m.dashboard.tunnels, exact: true }).click();
  const target = page.getByRole("article");
  const targetName = await target.getByRole("heading", { level: 2 }).innerText();
  await target.getByRole("button", { name: m.ui.connection, exact: true }).click();
  const name = target.getByLabel(m.forms.nameInterface, { exact: true });
  const draft = `${targetName}-draft`;
  await name.fill(draft);
  await openTunnelTools(page, m);
  const { suggestion } = await (await page.request.get("/api/tunnels/suggestion?profile=awg_2_0")).json();
  const backgroundName = `bg-draft-${randomBytes(4).toString("hex")}`;
  const response = await page.request.post("/api/tunnels", {
    headers: { Origin: new URL(page.url()).origin },
    data: { profile: "awg_2_0", name: backgroundName, port: suggestion.port, automatic_port: true, subnet: suggestion.subnet, egress_mode: "wan" },
  });
  await expect(response).toBeOK();
  await expect(page.locator(".tunnel-choice").filter({ hasText: backgroundName })).toBeVisible();
  await expect(target.getByRole("heading", { level: 2, name: targetName, exact: true })).toBeVisible();
  await expect(name).toHaveValue(draft);
  await selectTunnel(page, m, backgroundName);
  await deleteTunnel(page, page.getByRole("article"), m);
});

test("explicit overview selection cancels a delayed created-tunnel selection", async ({ page, m, session }) => {
  await page.route("**/api/events", (route) => route.fulfill({ status: 204 }));
  let waiting = false;
  let blocked = 0;
  let release!: () => void;
  const hold = new Promise<void>((resolve) => { release = resolve; });
  await page.route("**/api/state", async (route) => {
    if (waiting) { blocked++; await hold; }
    await route.continue();
  });
  await openDashboard(page, m, session);
  const originalName = await page.locator(".overview-card").first().locator("strong").innerText();
  const createdName = `delayed-${randomBytes(4).toString("hex")}`;
  try {
    await page.getByRole("button", { name: m.common.createTunnel, exact: true }).click();
    const dialog = page.getByRole("dialog");
    await dialog.getByLabel(m.forms.nameInterface, { exact: true }).fill(createdName);
    await expect(dialog.getByLabel(m.forms.listenPort, { exact: true })).not.toHaveValue("");
    waiting = true;
    const created = page.waitForResponse((response) => new URL(response.url()).pathname === "/api/tunnels" && response.request().method() === "POST");
    await dialog.getByRole("button", { name: m.common.createTunnel, exact: true }).click();
    expect((await created).status()).toBe(201);
    await expect(dialog).not.toBeVisible();
    await expect.poll(() => blocked).toBeGreaterThan(0);
    await page.locator(".main-nav").getByRole("button", { name: m.ui.overview, exact: true }).click();
    await page.locator(".overview-card").filter({ hasText: originalName }).click();
    const active = page.locator(".tunnel-card");
    await active.getByRole("button", { name: m.ui.connection, exact: true }).click();
    await active.locator('input[name="server_host"]').fill("draft.example");
    await openTunnelTools(page, m);
    waiting = false;
    release();
    await expect(page.locator(".tunnel-choice").filter({ hasText: createdName })).toBeVisible();
    await expect(active.locator("h2").first()).toHaveText(originalName);
    await expect(active.locator('input[name="server_host"]')).toHaveValue("draft.example");
    await selectTunnel(page, m, createdName);
    await deleteTunnel(page, page.getByRole("article"), m);
  } finally {
    release();
  }
});

test("delayed tunnel creation does not close a newer client draft", async ({ page, m, session }) => {
  await page.route("**/api/events", (route) => route.fulfill({ status: 204 }));
  let committed = false;
  let release!: () => void;
  const hold = new Promise<void>((resolve) => { release = resolve; });
  await page.route("**/api/tunnels", async (route) => {
    if (route.request().method() !== "POST") return route.continue();
    const response = await route.fetch();
    committed = response.status() === 201;
    await hold;
    await route.fulfill({ response });
  });
  await openDashboard(page, m, session);
  const originalName = await page.locator(".overview-card").first().locator("strong").innerText();
  const createdName = `delayed-dialog-${randomBytes(4).toString("hex")}`;
  try {
    await page.getByRole("button", { name: m.common.createTunnel, exact: true }).click();
    const dialog = page.getByRole("dialog");
    await dialog.getByLabel(m.forms.nameInterface, { exact: true }).fill(createdName);
    await expect(dialog.getByLabel(m.forms.listenPort, { exact: true })).not.toHaveValue("");
    await dialog.getByRole("button", { name: m.common.createTunnel, exact: true }).click();
    await expect.poll(() => committed).toBe(true);
    await page.keyboard.press("Escape");
    await expect(dialog).not.toBeVisible();
    await page.locator(".overview-card").filter({ hasText: originalName }).click();
    const active = page.locator(".tunnel-card");
    await active.getByRole("button", { name: m.common.createClient, exact: true }).click();
    const draft = dialog.getByLabel(m.forms.clientName, { exact: true });
    await draft.fill("delayed dialog draft");
    const completed = page.waitForResponse((response) => new URL(response.url()).pathname === "/api/tunnels" && response.request().method() === "POST");
    release();
    expect((await completed).status()).toBe(201);
    await expect(page.getByText(m.forms.tunnelCreated, { exact: true })).toBeVisible();
    await expect(active.locator("h2").first()).toHaveText(originalName);
    await expect(draft).toHaveValue("delayed dialog draft");
    await page.keyboard.press("Escape");
    await selectTunnel(page, m, createdName);
    await deleteTunnel(page, page.getByRole("article"), m);
  } finally {
    release();
  }
});

test("support shows effective tunnel hosts", async ({ page, m, session }) => {
  await page.context().addCookies(session.cookies);
  const state = await (await page.request.get("/api/state")).json() as AppState;
  const tunnel = { ...state.tunnels[0], server_host: "vpn.example.test" };
  state.server_host = "default.example.test";
  state.tunnels = [tunnel, { ...tunnel, id: "other-tunnel" }];
  await page.route("**/api/state", (route) => route.fulfill({ json: state }));
  await page.route("**/api/events", (route) => route.fulfill({ status: 204 }));

  const hosts = page.locator(".fact").filter({ has: page.getByText(m.maintenance.tunnelHosts, { exact: true }) }).locator("strong");
  await page.goto("/#/maintenance");
  await page.getByRole("button", { name: m.maintenance.tabs.support, exact: true }).click();
  await expect(hosts).toHaveText("vpn.example.test");

  state.tunnels[1].server_host = "";
  await page.reload();
  await page.getByRole("button", { name: m.maintenance.tabs.support, exact: true }).click();
  await expect(hosts).toHaveText("vpn.example.test, default.example.test");
});

test("authentication, maintenance, saved preferences and logout", async ({ page, m, colorScheme }) => {
  await page.goto("/");
  await expectLoginAlignment(page);
  expect((await page.request.get("/api/state")).status()).toBe(401);
  const username = page.getByLabel(m.ui.username, { exact: true });
  await expect(username).toHaveValue("");
  await expect(username).toHaveAttribute("autocomplete", "username");
  await expect(page.locator(".login-card .help")).toHaveCount(0);
  await page.getByLabel(m.login.password, { exact: true }).fill("incorrect-test-password");
  await page.getByRole("button", { name: m.login.logIn, exact: true }).click();
  await expect(username).toBeFocused();
  expect(await username.evaluate((element: HTMLInputElement) => element.validity.valueMissing)).toBe(true);
  await username.fill("admin");
  const rejected = page.waitForResponse((response) => response.url().endsWith("/api/login"));
  await page.getByRole("button", { name: m.login.logIn, exact: true }).click();
  expect((await rejected).status()).toBe(401);
  await expect(page.getByRole("button", { name: m.login.logIn, exact: true })).toBeEnabled();
  await expect(page.getByRole("button", { name: m.common.logOut, exact: true })).not.toBeVisible();
  await login(page, m);

  await page.getByRole("button", { name: m.common.maintenance, exact: true }).click();
  const maintenance = page.locator(".content-page:visible");
  await maintenance.getByRole("button", { name: m.maintenance.tabs.support, exact: true }).click();
  await expect(maintenance.getByRole("button", { name: m.maintenance.downloadSupport, exact: true })).toBeVisible();
  await expect(maintenance.getByRole("region", { name: m.maintenance.tlsStatus, exact: true })).toBeVisible();
  await expect(maintenance).not.toContainText("awg show");
  await expectContained(page, maintenance);
  const traffic = page.waitForResponse((response) => new URL(response.url()).pathname === "/api/traffic-summary");
  await page.locator(".main-nav").getByRole("button", { name: m.maintenance.tabs.traffic, exact: true }).click();
  expect((await traffic).status()).toBe(200);
  await expect(page.getByText(m.maintenance.trafficDisabled, { exact: true })).not.toBeVisible();
  await expect(page.getByRole("heading", { name: m.maintenance.traffic, exact: true })).toBeVisible();

  await expect(page.locator("html")).toHaveAttribute("data-theme", colorScheme || "light");
  await page.getByRole("button", { name: m.ui.interfaceSettings, exact: true }).click();
  await page.getByRole("group", { name: m.ui.theme, exact: true }).getByRole("radio", { name: colorScheme === "dark" ? m.ui.lightTheme : m.ui.darkTheme, exact: true }).check();
  await page.getByRole("group", { name: m.ui.language, exact: true }).getByRole("radio", { name: m === messages.en ? "Русский" : "English", exact: true }).check();
  const switched = m === messages.en ? messages.ru : messages.en;
  await expect(page.locator("html")).toHaveAttribute("lang", m === messages.en ? "ru" : "en");
  await page.keyboard.press("Escape");
  await expect(page.getByRole("button", { name: switched.ui.interfaceSettings, exact: true })).toBeFocused();
  await page.reload();
  await expect(page.locator("html")).toHaveAttribute("lang", m === messages.en ? "ru" : "en");
  await expect(page.locator("html")).toHaveAttribute("data-theme", colorScheme === "dark" ? "light" : "dark");
  await page.getByRole("button", { name: switched.common.logOut, exact: true }).click();
  await expect(page.getByLabel(switched.login.password, { exact: true })).toBeVisible();
  await expect(page.getByLabel(switched.ui.username, { exact: true })).toHaveValue("");
  await expect(page.locator(".all-clients, .overview, .app-shell")).toHaveCount(0);
  await expectLoginAlignment(page);
  expect((await page.request.get("/api/state")).status()).toBe(401);
});

test("AWG1.5 protocol layout preserves its actual parameter set at desktop and mobile widths", async ({ page, m, session }) => {
  await openDashboard(page, m, session);
  const tunnel = await createTunnel(page, m, "awg_1_5");
  await tunnel.getByRole("button", { name: m.ui.protocolParameters, exact: true }).click();
  const viewport = page.viewportSize()!;
  const state = await (await page.request.get("/api/state")).json();
  const name = await tunnel.locator(".tunnel-head h2").innerText();
  const expected = state.tunnels.find((item: { name: string }) => item.name === name).params.map((param: { key: string }) => param.key).sort();
  for (const width of [2534, 900, 390]) {
    await page.setViewportSize({ width, height: 1000 });
    if (width === 390) await expect(page.getByRole("combobox", { name: m.ui.selectedTunnel, exact: true })).toBeVisible();
    else await expect(tunnel.locator(".tunnel-facts")).toHaveAttribute("open", "");
    const { column, signatures } = await tunnel.locator(".protocol-layout").evaluate((element) => ({ column: element.querySelector(".protocol-column")!.getBoundingClientRect().toJSON(), signatures: element.querySelector(":scope>.protocol-group")!.getBoundingClientRect().toJSON() }));
    if (width === 2534) {
      expect(Math.abs(column.y - signatures.y)).toBeLessThanOrEqual(1);
      expect(signatures.x - column.x - column.width).toBeCloseTo(16, 0);
    } else {
      expect(signatures.y - column.y - column.height).toBeCloseTo(16, 0);
    }
    expect(await tunnel.locator(".protocol-group [name]").evaluateAll((fields) => fields.map((field) => field.getAttribute("name")).sort())).toEqual(expected);
    await expectContained(page, tunnel);
  }
  await page.setViewportSize(viewport);
  await deleteTunnel(page, tunnel, m);
});

test("AWG3 forms preserve input on error and support client and tunnel edits", async ({ page, m, session }) => {
  await openDashboard(page, m, session);
  const tunnel = await createTunnel(page, m, "awg_3");
  const client = await createClient(page, tunnel, m);
  await expect(client).toHaveClass(/client-status-enabled/);
  await client.getByRole("button", { name: m.common.disable, exact: true }).click();
  await expect(client).toHaveClass(/client-status-disabled/);
  await client.getByRole("button", { name: m.common.enable, exact: true }).click();
  await expect(client).toHaveClass(/client-status-enabled/);

  await client.getByRole("button", { name: m.common.edit, exact: true }).click();
  const dialog = page.getByRole("dialog");
  const note = '<img src=x onerror="alert(1)">';
  await dialog.getByLabel(m.forms.notes, { exact: true }).fill(note);
  await dialog.getByRole("button", { name: m.common.save, exact: true }).click();
  await expect(dialog).not.toBeVisible();
  await expect(client.getByText(note, { exact: true })).toBeVisible();
  await expect(client.locator("img")).toHaveCount(0);

  await tunnel.getByRole("button", { name: m.ui.connection, exact: true }).click();
  const port = tunnel.getByLabel(m.forms.listenPort, { exact: true });
  const originalPort = await port.inputValue();
  await port.fill("65536");
  await tunnel.getByLabel("DNS", { exact: true }).fill("9.9.9.9");
  await tunnel.getByRole("button", { name: m.common.save, exact: true }).click();
  const error = tunnel.getByRole("alert");
  await expect(error).toBeVisible();
  await expect(port).toHaveValue("65536");
  await expect(tunnel.getByLabel("DNS", { exact: true })).toHaveValue("9.9.9.9");
  await error.scrollIntoViewIfNeeded();
  expect(await error.evaluate((element) => {
    const rect = element.getBoundingClientRect();
    const top = document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2);
    return top !== null && element.contains(top);
  })).toBe(true);
  await expectContained(page, tunnel);
  await port.fill(originalPort);
  await chooseOption(tunnel.getByLabel("MTU", { exact: true }), "custom");
  await tunnel.getByLabel(m.forms.customMTU, { exact: true }).fill("1360");
  await tunnel.getByLabel(m.common.enabled, { exact: true }).uncheck();
  await tunnel.getByRole("button", { name: m.common.save, exact: true }).click();
  await expect(error).not.toBeVisible();
  // Visit another pane and return to confirm the saved server values.
  await tunnel.getByRole("button", { name: m.tunnel.clients, exact: true }).click();
  await tunnel.getByRole("button", { name: m.ui.connection, exact: true }).click();
  await expect(tunnel.getByLabel("DNS", { exact: true })).toHaveValue("9.9.9.9");
  await expect(tunnel.getByLabel(m.forms.customMTU, { exact: true })).toHaveValue("1360");
  await expect(tunnel.getByLabel(m.common.enabled, { exact: true })).not.toBeChecked();
  await tunnel.getByLabel(m.common.enabled, { exact: true }).check();
  await tunnel.getByRole("button", { name: m.common.save, exact: true }).click();
  await tunnel.getByRole("button", { name: m.ui.protocolParameters, exact: true }).click();
  await expect(tunnel.getByText(m.forms.awg3Warning, { exact: true })).toBeVisible();
  await tunnel.getByLabel("Jmin", { exact: true }).fill("9999");
  await tunnel.getByRole("button", { name: m.forms.saveProtocol, exact: true }).click();
  await expect(tunnel.getByRole("alert")).toBeVisible();
  await tunnel.getByLabel("Jmin", { exact: true }).fill("10");
  await tunnel.getByRole("button", { name: m.forms.saveProtocol, exact: true }).click();
  await expect(tunnel.getByRole("alert")).not.toBeVisible();
  // The workspace grows on wide displays, while groups retain contiguous spacing.
  const viewport = page.viewportSize()!;
  await page.setViewportSize({ width: 2534, height: 1320 });
  const workspace = (await page.locator(".tunnel-workspace").boundingBox())!;
  const main = (await page.locator(".workspace-main").boundingBox())!;
  expect(workspace.width).toBeGreaterThan(2000);
  expect(Math.abs(main.x + main.width - workspace.x - workspace.width - 32)).toBeLessThanOrEqual(1);
  await expectContained(page, tunnel);
  await expect.poll(() => tunnel.locator(".protocol-column").evaluate((column) =>
    Array.from(column.children).slice(1).map((group) => group.getBoundingClientRect().top - group.previousElementSibling!.getBoundingClientRect().bottom),
  )).toEqual([16, 16]);
  const state = await (await page.request.get("/api/state")).json();
  const tunnelName = await tunnel.locator(".tunnel-head h2").innerText();
  const currentTunnel = state.tunnels.find((item: { name: string }) => item.name === tunnelName);
  const renderedKeys = await tunnel.locator(".protocol-group [name]").evaluateAll((fields) => fields.map((field) => field.getAttribute("name")).sort());
  expect(renderedKeys).toEqual(currentTunnel.params.map((param: { key: string }) => param.key).sort());
  expect(renderedKeys).toHaveLength(25);
  // At tablet width, wrapped protocol labels must preserve each row's input baseline.
  await page.setViewportSize({ width: 900, height: 1000 });
  const rowOffsets = await tunnel.locator(".protocol-fields").evaluateAll((groups) => groups.flatMap((group) => {
    const rows = new Map<number, number[]>();
    for (const wrapper of Array.from(group.children)) {
      if (wrapper instanceof HTMLInputElement && wrapper.type === "hidden") continue;
      const top = Math.round(wrapper.getBoundingClientRect().top);
      const input = wrapper.querySelector(".mantine-Input-input")!;
      rows.set(top, [...(rows.get(top) || []), input.getBoundingClientRect().top]);
    }
    return Array.from(rows.values(), (tops) => Math.max(...tops) - Math.min(...tops));
  }));
  expect(Math.max(...rowOffsets)).toBeLessThanOrEqual(1);
  await page.setViewportSize(viewport);
  // Protocol-form confirmation retains context and supports an inline API failure/retry.
  await page.route("**/api/tunnels/*/regenerate", (route) => route.fulfill({ status: 503, contentType: "application/json", body: JSON.stringify({ error: "request failed" }) }), { times: 1 });
  await tunnel.locator(".regenerate-section").getByRole("button", { name: m.forms.regenerate, exact: true }).click();
  const confirmation = page.getByRole("dialog");
  await expect(confirmation).toContainText(await tunnel.locator(".tunnel-head h2").innerText());
  await confirmation.getByRole("button", { name: m.forms.regenerate, exact: true }).click();
  await expect(confirmation.getByRole("alert")).toBeVisible();
  await expect(tunnel.getByLabel("Jmin", { exact: true })).toHaveValue("10");
  const regenerated = page.waitForResponse((response) => response.url().endsWith("/regenerate"));
  await confirmation.getByRole("button", { name: m.forms.regenerate, exact: true }).click();
  expect((await regenerated).status()).toBe(200);
  await expect(confirmation).not.toBeVisible();
  // Show a single regeneration entry per pane; the header shortcut remains elsewhere.
  await expect(tunnel.getByRole("button", { name: m.forms.regenerate, exact: true })).toHaveCount(1);
  await expect(tunnel.locator(".header-actions").getByRole("button", { name: m.forms.regenerate, exact: true })).toHaveCount(0);
  await tunnel.getByRole("button", { name: m.tunnel.clients, exact: true }).click();
  await tunnel.locator(".header-actions").getByRole("button", { name: m.forms.regenerate, exact: true }).click();
  await page.keyboard.press("Escape");
  await expect(page.getByRole("dialog")).toHaveCount(0);
  await deleteTunnel(page, tunnel, m);
});

for (const profile of ["awg_2_0", "awg_3"]) {
  test(`${profile} config exports and QR switching do not show stale images`, async ({ page, m, session }) => {
    await openDashboard(page, m, session);
    const tunnel = await createTunnel(page, m, profile);
    const client = await createClient(page, tunnel, m);
    let vpnRequests = 0;
    let rawRequests = 0;
    page.on("request", (request) => {
      const path = new URL(request.url()).pathname;
      if (path.endsWith("/amnezia-vpn-qr")) vpnRequests++;
      if (path.endsWith("/qr")) rawRequests++;
    });
    let releaseRaw = () => {};
    const rawGate = new Promise<void>((resolve) => { releaseRaw = resolve; });
    await page.route("**/api/clients/*/qr", async (route) => {
      await rawGate;
      await route.continue();
    });
    await client.getByRole("button", { name: m.ui.connectClient, exact: true }).click();
    const dialog = page.locator('[role="dialog"].dialog');
    const image = dialog.locator(".qr-image");
    await expectDecodedImage(image);
    const vpnSource = await image.getAttribute("src");
    await expect(image).toHaveAttribute("alt", m.clientConfig.amneziaVPNAlt("UI test client"));
    const rawRequest = page.waitForRequest("**/api/clients/*/qr");
    try {
      await dialog.getByRole("tab", { name: "AmneziaWG", exact: true }).click();
      await rawRequest;
      await expect(image).toHaveCount(0);
      await expect(dialog.locator(".qr-image-loading")).toBeVisible();
    } finally {
      releaseRaw();
    }
    await expectDecodedImage(image);
    const rawSource = await image.getAttribute("src");
    expect(rawSource !== vpnSource).toBe(true);
    await expect(image).toHaveAttribute("alt", m.clientConfig.amneziaWGAlt("UI test client"));
    await expectContained(page, dialog);
    for (let i = 0; i < 3; i++) {
      await dialog.getByRole("tab", { name: "AmneziaVPN", exact: true }).click();
      await expect(image).toHaveAttribute("src", vpnSource!);
      await dialog.getByRole("tab", { name: "AmneziaWG", exact: true }).click();
      await expect(image).toHaveAttribute("src", rawSource!);
    }
    expect({ vpnRequests, rawRequests }).toEqual({ vpnRequests: 1, rawRequests: 1 });
    // Enlarged QR is a nested dialog: Escape closes only that layer and restores focus.
    const enlarge = dialog.getByRole("button", { name: m.clientConfig.openLarger(m.clientConfig.amneziaWGQR), exact: true });
    await enlarge.click();
    await expect(page.getByRole("dialog")).toHaveCount(2);
    await page.keyboard.press("Escape");
    await expect(page.getByRole("dialog")).toHaveCount(1);
    await expect(enlarge).toBeFocused();

    const downloadEvent = page.waitForEvent("download");
    await dialog.getByRole("button", { name: m.clientConfig.downloadConf, exact: true }).click();
    const download = await downloadEvent;
    expect(download.suggestedFilename().endsWith(".conf")).toBe(true);
    const stream = await download.createReadStream();
    const chunks: Buffer[] = [];
    for await (const chunk of stream) chunks.push(Buffer.from(chunk));
    const config = Buffer.concat(chunks).toString("utf8");
    expect(config.includes("[Interface]") && config.includes("[Peer]")).toBe(true);
    expect(config.includes("HeaderProtectionKey = ")).toBe(profile === "awg_3");
    await dialog.getByRole("button", { name: m.clientConfig.copyVpnKey, exact: true }).click();
    const link = dialog.getByLabel(m.clientConfig.vpnImportLink, { exact: true });
    await expect(link).toBeVisible();
    // Keep secret-bearing values out of assertion output and CI logs.
    expect((await link.inputValue()).startsWith("vpn://")).toBe(true);
    await expectContained(page, dialog);
    await dialog.getByRole("button", { name: m.common.close, exact: true }).click();
    await expect(dialog).not.toBeVisible();

    // Cache is dialog-local: reopening must fetch fresh config, with a retry on failure.
    await page.route("**/api/clients/*/amnezia-vpn-qr?*", (route) => route.fulfill({ status: 503, body: "unavailable" }), { times: 1 });
    await client.getByRole("button", { name: m.ui.connectClient, exact: true }).click();
    await expect(dialog.getByRole("alert")).toBeVisible();
    await expect(image).toHaveCount(0);
    await dialog.getByRole("button", { name: m.common.retry, exact: true }).click();
    await expectDecodedImage(image);
    await dialog.getByRole("button", { name: m.common.close, exact: true }).click();
    await deleteTunnel(page, tunnel, m);
  });
}


test("UDP relay installation, client assignment, configuration export, and confirmed removal", async ({ page, m, session }, testInfo) => {
  await openDashboard(page, m, session);
  await page.locator(".main-nav").getByRole("button", { name: m.dashboard.tunnels, exact: true }).click();
  const tunnel = await createTunnel(page, m, "awg_2_0");
  const tunnelName = await tunnel.locator(".tunnel-head h2").innerText();
  const tabs = tunnel.locator(".tunnel-tabs");
  const dialog = page.getByRole("dialog");
  const host = "edge.example.com";
  const relayRow = tunnel.getByRole("listitem").filter({ has: page.getByRole("heading", { name: host, exact: true }) });
  const target = "exit.example.test";
  const publicPort = 40123;
  const state = async () => (await (await page.request.get("/api/state")).json() as AppState).tunnels.find((item) => item.name === tunnelName)!;
  await page.route("**/api/tunnels/*/relays/health", async (route) => {
    const current = await state();
    await route.fulfill({ json: { health: Object.fromEntries((current?.relays ?? []).map(({ id }) => [id, { status: "reachable", succeeded_at: "2026-11-13T10:00:00Z" }])) } });
  });
  const relayTab = tabs.getByRole("button", { name: m.relays.title, exact: true });
  const openRelays = () => relayTab.click();
  const openClients = () => tabs.getByRole("button", { name: m.tunnel.clients, exact: true }).click();
  const openConnection = () => tabs.getByRole("button", { name: m.ui.connection, exact: true }).click();

  await expect(relayTab).toHaveText(m.relays.title);
  await openConnection();
  await tunnel.getByLabel(m.forms.serverHost, { exact: true }).fill("192.0.2.19");
  await tunnel.getByRole("button", { name: m.common.save, exact: true }).click();
  await expect.poll(async () => (await state()).server_host).toBe("192.0.2.19");
  const listenPort = (await state()).listen_port;
  await openRelays();
  await tunnel.getByRole("button", { name: m.relays.add, exact: true }).click();
  await expect(dialog.getByRole("spinbutton", { name: m.relays.port, exact: true })).toHaveValue(String(listenPort));
  await expect(dialog.getByRole("textbox", { name: m.relays.target, exact: true })).toHaveValue("192.0.2.19");
  await dialog.getByRole("textbox", { name: m.relays.host, exact: true }).fill(host);
  await dialog.getByRole("spinbutton", { name: m.relays.port, exact: true }).fill(String(publicPort));
  await dialog.getByRole("textbox", { name: m.relays.target, exact: true }).fill(target);
  await dialog.getByRole("button", { name: m.common.save, exact: true }).click();
  await expect(relayRow).toContainText(`${host}:${publicPort}`);
  await expect(relayRow).toContainText(m.relays.health.reachable);
  const configured = await state();
  const relayID = configured.relays![0].id;
  const command = dialog.getByLabel(m.relays.installCommand, { exact: true });
  await expect(command).toHaveValue(new RegExp(`--id ${relayID} --listen-port ${publicPort} --target ${target}:${configured.listen_port}$`));
  await expect(dialog.getByLabel(m.relays.removeCommand, { exact: true })).toHaveValue(`sudo bash ./awg-forge-install.sh relay remove --id ${relayID}`);
  await page.context().grantPermissions(["clipboard-read", "clipboard-write"]);
  await dialog.getByRole("button", { name: m.relays.copy, exact: true }).first().click();
  await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toBe(await command.inputValue());
  await expectContained(page, dialog);
  await page.keyboard.press("Escape");
  await expect(dialog).not.toBeVisible();
  await expect(relayTab).toHaveText(`${m.relays.title} · 1`);
  await expect(relayTab).toHaveAccessibleDescription(m.relays.configuredCount(1));
  await expectContained(page, tabs);
  await expectContained(page, tunnel);

  await openConnection();
  await expect(tunnel.getByLabel(m.forms.listenPort, { exact: true })).toHaveAttribute("readonly", "");
  await expect(tunnel.getByRole("button", { name: m.common.delete, exact: true })).toBeDisabled();

  await openClients();
  const direct = await createClient(page, tunnel, m, "Direct client");
  await tunnel.getByRole("button", { name: m.common.createClient, exact: true }).click();
  const route = dialog.getByLabel(m.forms.clientConnectionRoute, { exact: true });
  await expect(route).toHaveValue(m.forms.clientDirectConnection);
  await chooseOption(route, relayID);
  await dialog.getByLabel(m.forms.clientName, { exact: true }).fill("Relayed client");
  await dialog.getByRole("button", { name: m.common.createClient, exact: true }).click();
  await expect(dialog).not.toBeVisible();
  const client = tunnel.locator(".client-row").filter({ hasText: "Relayed client" });
  await expect(client).toBeVisible();
  await expect(client.getByText(m.relays.clientBadge, { exact: true })).toBeVisible();
  await expect(direct.getByText(m.relays.clientBadge, { exact: true })).toHaveCount(0);
  const assigned = (await state()).clients.find((item) => item.name === "Relayed client")!;
  expect(assigned.relay_id).toBe(relayID);
  await expect(client.locator(".client-identity .mono")).toHaveText(assigned.address);
  await expect.poll(() => client.locator(".client-identity").evaluate((identity) => {
    const address = identity.querySelector(".mono") as HTMLElement;
    const relayLabel = identity.querySelector(".client-relay-label")!;
    return address.scrollWidth <= address.clientWidth + 1 &&
      relayLabel.getBoundingClientRect().top >= address.getBoundingClientRect().bottom - 1;
  })).toBe(true);
  await client.getByRole("button", { name: m.ui.clientActions, exact: true }).click();
  await expect(client.getByText(m.relays.clientAssignment(host), { exact: true })).toBeVisible();
  await client.getByRole("button", { name: m.ui.connectClient, exact: true }).click();
  const downloading = page.waitForEvent("download");
  await dialog.getByRole("button", { name: m.clientConfig.downloadConf, exact: true }).click();
  const config = await (await downloading).createReadStream();
  const chunks = [];
  for await (const chunk of config!) chunks.push(chunk);
  expect(Buffer.concat(chunks).toString().split("\n").find((line) => line.startsWith("Endpoint = "))).toBe(`Endpoint = ${host}:${publicPort}`);
  await page.keyboard.press("Escape");
  await expect(dialog).not.toBeVisible();

  await openRelays();
  await expect(relayRow.getByRole("button", { name: m.common.delete, exact: true })).toBeDisabled();
  const newTarget = "new-exit.example.test";
  await relayRow.getByRole("button", { name: m.common.edit, exact: true }).click();
  await dialog.getByRole("textbox", { name: m.relays.target, exact: true }).fill(newTarget);
  await dialog.getByRole("button", { name: m.common.save, exact: true }).click();
  await expect(dialog).not.toBeVisible();
  const afterTargetEdit = await state();
  expect(afterTargetEdit.relays?.find((relay) => relay.id === relayID)?.target_host).toBe(newTarget);
  expect(afterTargetEdit.clients.find((item) => item.id === assigned.id)?.needs_new_config).toBe(false);
  await openClients();
  await expect(client.getByText(m.common.stale, { exact: true })).toHaveCount(0);

  await openRelays();
  await relayRow.getByRole("button", { name: m.common.edit, exact: true }).click();
  await dialog.getByRole("spinbutton", { name: m.relays.port, exact: true }).fill(String(publicPort + 1));
  await dialog.getByRole("button", { name: m.common.save, exact: true }).click();
  await expect(relayRow).toContainText(`${host}:${publicPort + 1}`);
  await expect(dialog).not.toBeVisible();
  await relayRow.getByRole("button", { name: m.relays.installation, exact: true }).click();
  await expect(command).toHaveValue(new RegExp(`--id ${relayID} --listen-port ${publicPort + 1} --target ${newTarget}:${configured.listen_port}$`));
  await page.keyboard.press("Escape");
  await expect(dialog).not.toBeVisible();
  await openClients();
  await expect(client.getByText(m.common.stale, { exact: true })).toBeVisible();
  await expect(direct.getByText(m.common.stale, { exact: true })).toHaveCount(0);
  expect((await page.request.get(`/api/clients/${assigned.id}/amnezia-vpn-qr-series`)).ok()).toBe(true);
  expect((await state()).clients.find((item) => item.id === assigned.id)?.needs_new_config).toBe(true);
  await client.getByRole("button", { name: m.ui.clientActions, exact: true }).click();
  await client.getByRole("button", { name: m.common.edit, exact: true }).click();
  await chooseOption(route, "direct");
  await dialog.getByRole("button", { name: m.common.save, exact: true }).click();
  await expect(dialog).not.toBeVisible();
  expect((await state()).clients.find((item) => item.id === assigned.id)?.relay_id).toBeUndefined();
  await expect(client.getByText(m.relays.clientBadge, { exact: true })).toHaveCount(0);

  await openRelays();
  const openRemoval = relayRow.getByRole("button", { name: m.common.delete, exact: true });
  const remove = dialog.getByRole("button", { name: m.common.delete, exact: true });
  const removed = dialog.getByRole("radio", { name: m.relays.deleteRemoved, exact: true });
  const removalOutput = dialog.getByRole("textbox", { name: m.relays.deleteOutput, exact: true });
  const exitZero = dialog.getByRole("checkbox", { name: m.relays.deleteExitZero, exact: true });
  await openRemoval.click();
  await expect(remove).toBeDisabled();
  await expect(removed).toBeFocused();
  await page.keyboard.press("Space");
  await page.keyboard.press("Tab");
  await expect(removalOutput).toBeFocused();
  const offlineResult = `RELAY_REMOVED id=${relayID} cleanup=verified mode=offline`;
  await removalOutput.fill(offlineResult);
  await expect(remove).toBeDisabled();
  await exitZero.check();
  await removalOutput.fill(`RELAY_REMOVED id=${relayID} cleanup=verified mode=online`);
  await expect(remove).toBeEnabled();
  for (const failedOutput of [
    `RELAY_UNKNOWN id=${relayID}`,
    `RECOVERY_REQUIRED id=${relayID}`,
    `RELAY_REMOVED id=${relayID}`,
    `RELAY_REMOVED id=${relayID} cleanup=failed mode=offline`,
    `RELAY_REMOVED id=0123456789abcdef cleanup=verified mode=offline`,
    `RELAY_REMOVED id=${relayID}0 cleanup=verified mode=offline`,
  ]) {
    await removalOutput.fill(failedOutput);
    await removalOutput.press("Enter");
    await expect(remove).toBeDisabled();
    await expect(dialog.getByText(m.relays.deleteInvalidOutput, { exact: true })).toBeVisible();
  }
  expect((await state()).relays?.some(({ id }) => id === relayID)).toBe(true);
  const evidenceDirectory = process.env.AWG_UI_EVIDENCE_DIR;
  if (evidenceDirectory) {
    await dialog.screenshot({ path: join(evidenceDirectory, `${testInfo.project.name}-relay-removal-invalid.png`), animations: "disabled" });
  }
  await page.keyboard.press("Escape");
  await expect(openRemoval).toBeFocused();
  await openRemoval.click();
  await expect(removed).not.toBeChecked();
  await expect(remove).toBeDisabled();
  await removed.check();
  await expect(exitZero).not.toBeChecked();
  await expect(removalOutput).toHaveValue("");
  await removalOutput.fill(offlineResult);
  await exitZero.check();
  await expect(remove).toBeEnabled();
  if (evidenceDirectory) {
    await dialog.screenshot({ path: join(evidenceDirectory, `${testInfo.project.name}-relay-removal-offline.png`), animations: "disabled" });
  }
  await remove.click();
  await expect(relayRow).toHaveCount(0);
  await expect(relayTab).toHaveText(m.relays.title);
  const addRelay = tunnel.getByRole("button", { name: m.relays.add, exact: true });
  await expect(addRelay).toBeFocused();

  await addRelay.click();
  await dialog.getByRole("textbox", { name: m.relays.host, exact: true }).fill("never-installed.example.com");
  await dialog.getByRole("button", { name: m.common.save, exact: true }).click();
  await expect(dialog.getByLabel(m.relays.installCommand, { exact: true })).toBeVisible();
  await page.keyboard.press("Escape");
  const neverInstalled = tunnel.getByRole("listitem").filter({ hasText: "never-installed.example.com" });
  await neverInstalled.getByRole("button", { name: m.common.delete, exact: true }).click();
  await dialog.getByRole("radio", { name: m.relays.deleteNeverInstalled, exact: true }).check();
  await expect(removalOutput).toHaveCount(0);
  await remove.click();
  await expect(neverInstalled).toHaveCount(0);
  await deleteTunnel(page, tunnel, m);
});

test("navigation, client search, quota editing and unified connection preserve tunnel context", async ({ page, m, session }, testInfo) => {
  await openDashboard(page, m, session);
  const tunnel = await createTunnel(page, m, "awg_2_0");
  const tunnelName = await tunnel.locator(".tunnel-head").getByRole("heading", { level: 2 }).innerText();
  for (const name of ["MacBook", "Work laptop", "Tablet", "Home computer", "Search target"]) await createClient(page, tunnel, m, name);
  const target = tunnel.locator(".client-row").filter({ hasText: "Search target" });
  await target.getByRole("button", { name: m.common.edit, exact: true }).click();
  const dialog = page.locator('[role="dialog"].dialog');
  await chooseOption(dialog.getByLabel(m.forms.trafficLimit, { exact: true }), "limit");
  await dialog.getByLabel(m.forms.trafficLimitValue, { exact: true }).fill("2");
  await chooseOption(dialog.getByLabel(m.forms.trafficLimitUnit, { exact: true }), "gib");
  await chooseOption(dialog.getByLabel(m.forms.trafficLimitPeriod, { exact: true }), "rolling_30d");
  await chooseOption(dialog.getByLabel(m.forms.expiration, { exact: true }), "7d");
  await dialog.getByRole("button", { name: m.common.save, exact: true }).click();
  await expect(dialog).not.toBeVisible();
  await expect(target).toContainText("2.00 GiB");
  const search = tunnel.getByRole("searchbox", { name: m.ui.searchClients, exact: true });
  await search.fill("Search target");
  await expect(tunnel.locator(".client-row")).toHaveCount(1);
  await target.getByRole("button", { name: m.common.delete, exact: true }).click();
  await expect(page.getByRole("dialog")).toContainText(tunnelName);
  await expect(page.getByRole("dialog")).toContainText(await target.locator(".client-identity .mono").innerText());
  await page.getByRole("dialog").getByRole("button", { name: m.common.delete, exact: true }).click();
  await expect(search).toBeVisible();
  await search.fill("");
  await expect(tunnel.locator(".client-row")).toHaveCount(4);
  const firstClient = tunnel.locator(".client-row").filter({ hasText: "MacBook" });
  await firstClient.getByRole("button", { name: m.ui.clientActions, exact: true }).click();
  const evidenceDirectory = process.env.AWG_UI_EVIDENCE_DIR;
  if (evidenceDirectory) {
    mkdirSync(evidenceDirectory, { recursive: true, mode: 0o700 });
    if (testInfo.project.name.startsWith("desktop")) await page.setViewportSize({ width: 1586, height: 992 });
    await page.screenshot({ path: join(evidenceDirectory, `${testInfo.project.name}.png`), fullPage: true });
  }
  await firstClient.getByRole("button", { name: m.ui.connectClient, exact: true }).click();
  await expect(dialog.getByRole("tab", { name: "AmneziaVPN", exact: true })).toHaveAttribute("aria-selected", "true");
  await dialog.getByRole("tab", { name: "AmneziaWG", exact: true }).click();
  await expect(dialog.getByRole("tab", { name: "AmneziaWG", exact: true })).toHaveAttribute("aria-selected", "true");
  await expectDecodedImage(dialog.locator(".qr-image"));
  await dialog.getByRole("button", { name: m.common.close, exact: true }).click();
  // Explicit overview selection must override a previously active protocol filter.
  const other = await createTunnel(page, m, "awg_3");
  const otherName = await other.getByRole("heading", { level: 2 }).innerText();
  await openTunnelTools(page, m);
  await chooseOption(page.getByRole("combobox", { name: m.aria.tunnelFilters, exact: true }), "awg_2_0");
  await page.locator(".main-nav").getByRole("button", { name: m.ui.overview, exact: true }).click();
  await page.locator(".overview-card").filter({ hasText: otherName }).click();
  await expect(page.getByRole("article").getByRole("heading", { name: otherName, exact: true })).toBeVisible();
  await page.locator(".main-nav").getByRole("button", { name: m.tunnel.clients, exact: true }).click();
  await page.getByRole("searchbox", { name: m.ui.searchClients, exact: true }).fill("Work laptop");
  await expect(page.locator(".all-clients .client-row")).toHaveCount(1);
  await expect(page.locator(".all-clients .client-row")).toContainText("Work laptop");
  await page.locator(".main-nav").getByRole("button", { name: m.dashboard.tunnels, exact: true }).click();
  await deleteTunnel(page, page.getByRole("article"), m);
  await selectTunnel(page, m, tunnelName);
  await deleteTunnel(page, page.getByRole("article"), m);
});


test("global client creation requires a choice and preserves editable tunnel context", async ({ page, m, session }) => {
  await openDashboard(page, m, session);
  const first = await createTunnel(page, m, "awg_2_0");
  const firstName = await first.locator(".tunnel-head h2").innerText();
  const second = await createTunnel(page, m, "awg_3");
  const secondName = await second.locator(".tunnel-head h2").innerText();
  const before = await (await page.request.get("/api/state")).json();
  const firstID = before.tunnels.find((item: { name: string }) => item.name === firstName).id;
  const secondID = before.tunnels.find((item: { name: string }) => item.name === secondName).id;
  await page.locator(".main-nav").getByRole("button", { name: m.tunnel.clients, exact: true }).click();
  await page.locator(".all-clients").getByRole("button", { name: m.common.createClient, exact: true }).click();
  const dialog = page.getByRole("dialog");
  const picker = dialog.getByRole("combobox", { name: m.ui.clientTunnel, exact: true });
  await expect(picker).toHaveValue("");
  const firstClose = dialog.getByRole("button", { name: m.common.close, exact: true }).first();
  await firstClose.focus();
  await page.keyboard.press("Shift+Tab");
  await expect(dialog.getByRole("button", { name: m.common.createClient, exact: true })).toBeFocused();
  await page.keyboard.press("Tab");
  await expect(firstClose).toBeFocused();
  await page.keyboard.press("Tab");
  await expect(picker).toBeFocused();
  await expect.poll(() => picker.evaluate((input) => { const style = getComputedStyle(input); return style.outlineStyle !== "none" || style.boxShadow !== "none"; })).toBe(true);
  await dialog.getByLabel(m.forms.clientName, { exact: true }).fill("Chosen tunnel client");
  let requests = 0;
  page.on("request", (request) => { if (new URL(request.url()).pathname === "/api/clients" && request.method() === "POST") requests++; });
  await dialog.getByRole("button", { name: m.common.createClient, exact: true }).click();
  await expect(picker).toBeFocused();
  expect(requests).toBe(0);
  await chooseOption(picker, firstID);
  await chooseOption(dialog.getByLabel(m.forms.expiration, { exact: true }), "7d");
  await page.route("**/api/clients", (route) => route.fulfill({ status: 503, contentType: "application/json", body: JSON.stringify({ error: "request failed" }) }), { times: 1 });
  await dialog.getByRole("button", { name: m.common.createClient, exact: true }).click();
  await expect(dialog.getByRole("alert")).toBeVisible();
  await chooseOption(picker, secondID);
  await expect(dialog.getByLabel(m.forms.clientName, { exact: true })).toHaveValue("Chosen tunnel client");
  await expect(dialog.getByLabel(m.forms.expiration, { exact: true })).toHaveValue(m.forms.sevenDays);
  await dialog.getByRole("button", { name: m.common.createClient, exact: true }).click();
  await expect(dialog).not.toBeVisible();
  const after = await (await page.request.get("/api/state")).json();
  expect(after.tunnels.find((item: { id: string }) => item.id === secondID).clients.some((client: { name: string }) => client.name === "Chosen tunnel client")).toBe(true);
  expect(after.tunnels.find((item: { id: string }) => item.id === firstID).clients.some((client: { name: string }) => client.name === "Chosen tunnel client")).toBe(false);
  // A deliberate filter is a default, never a locked destination.
  await chooseOption(page.getByRole("combobox", { name: m.aria.tunnelFilters, exact: true }), firstID);
  await page.locator(".all-clients").getByRole("button", { name: m.common.createClient, exact: true }).click();
  await expect(picker).toHaveValue(firstName);
  await chooseOption(picker, secondID);
  await dialog.getByLabel(m.forms.clientName, { exact: true }).fill("Moved from filtered context");
  await dialog.getByRole("button", { name: m.common.createClient, exact: true }).click();
  await expect(dialog).not.toBeVisible();
  await expect(page.getByRole("combobox", { name: m.aria.tunnelFilters, exact: true })).toHaveValue(secondName);
  await expect(page.locator(".all-clients .client-row").filter({ hasText: "Moved from filtered context" })).toBeVisible();
  await page.locator(".main-nav").getByRole("button", { name: m.dashboard.tunnels, exact: true }).click();
  await selectTunnel(page, m, firstName);
  await page.getByRole("article").getByRole("button", { name: m.common.createClient, exact: true }).click();
  await expect(picker).toHaveValue(firstName);
  await chooseOption(picker, secondID);
  await page.keyboard.press("Escape");
  await deleteTunnel(page, page.getByRole("article"), m);
  await selectTunnel(page, m, secondName);
  await deleteTunnel(page, page.getByRole("article"), m);
});

test("backup file picker supports upload, password retry and dry-run verification", async ({ page, m, session }) => {
  await openDashboard(page, m, session);
  await page.locator(".main-nav").getByRole("button", { name: m.common.maintenance, exact: true }).click();
  await page.getByRole("button", { name: m.maintenance.tabs.backup, exact: true }).click();
  const backup = page.locator(".maintenance-section").first();
  const restore = page.locator(".maintenance-section").nth(1);
  await restore.getByRole("button", { name: m.backup.verify, exact: true }).click();
  await expect(restore.getByRole("alert")).toHaveText(m.backup.fileRequired);
  await backup.getByLabel(m.backup.password, { exact: true }).fill("disposable-backup-passphrase");
  const downloaded = page.waitForEvent("download");
  await backup.getByRole("button", { name: m.backup.create, exact: true }).click();
  const download = await downloaded;
  const stream = await download.createReadStream();
  const chunks: Buffer[] = [];
  for await (const chunk of stream) chunks.push(Buffer.from(chunk));

  const before = await (await page.request.get("/api/state")).json() as AppState;
  const nameAfterBackup = `Backup${randomBytes(4).toString("hex")}`;
  const headers = { Origin: new URL(page.url()).origin };
  const renamed = await page.request.patch("/api/server-name", { headers, data: { name: nameAfterBackup } });
  expect(renamed.ok()).toBe(true);
  try {
    await restore.locator('input[type="file"]').setInputFiles({ name: "validation.afbackup", mimeType: "application/octet-stream", buffer: Buffer.concat(chunks) });
    await restore.getByLabel(m.backup.password, { exact: true }).fill("incorrect-disposable-passphrase");
    await restore.getByRole("button", { name: m.backup.verify, exact: true }).click();
    await expect(restore.getByRole("alert")).toHaveText(m.backup.verifyFailed);
    await expect(restore).toContainText("validation.afbackup");
    await restore.getByLabel(m.backup.password, { exact: true }).fill("disposable-backup-passphrase");
    const verified = page.waitForResponse((response) => new URL(response.url()).pathname === "/api/restore/verify");
    await restore.getByRole("button", { name: m.backup.verify, exact: true }).click();
    const response = await verified;
    expect(response.status()).toBe(200);
    const result = await response.json();
    await expect(restore.locator(".fact").filter({ has: page.getByText(m.backup.schema, { exact: true }) }).locator("strong")).toHaveText(String(result.report.schema_version));
    await expect(restore.getByRole("alert")).not.toBeVisible();
    await expect(restore.locator(".metric-grid")).toBeVisible();
    await expectContained(page, restore);
    const after = await (await page.request.get("/api/state")).json() as AppState;
    expect(after.server_name).toBe(nameAfterBackup);
  } finally {
    const restoredName = await page.request.patch("/api/server-name", { headers, data: { name: before.server_name || "" } });
    expect(restoredName.ok()).toBe(true);
  }
});


test("client creation without tunnels explains the prerequisite", async ({ page, m, session }) => {
  await page.context().addCookies(session.cookies);
  const current = await (await page.request.get("/api/state")).json();
  await page.route("**/api/state", (route) => route.fulfill({ json: { ...current, tunnels: [] } }));
  await page.route("**/api/events", (route) => route.abort());
  await page.goto("/#/clients");
  await expect(page.getByRole("button", { name: m.common.createClient, exact: true })).toBeDisabled();
  await expect(page.getByText(m.dashboard.noTunnelsYet, { exact: true })).toBeVisible();
  await page.getByRole("button", { name: m.common.createTunnel, exact: true }).click();
  await expect(page.getByRole("dialog").getByLabel(m.forms.protocol, { exact: true })).toBeVisible();
  await page.keyboard.press("Escape");
});

test("review regressions preserve runtime meaning, compact selection and readable errors", async ({ page, m, session }) => {
  await page.context().addCookies(session.cookies);
  const fixture = await (await page.request.get("/api/state")).json();
  fixture.tunnels[0].enabled = true;
  fixture.tunnels[0].status.up = false;
  const primaryID = fixture.tunnels[0].id;
  const unknown = { ...fixture.tunnels[0], id: "review-unknown", name: "Unknown runtime", clients: [], status: null };
  fixture.tunnels.push(unknown, ...Array.from({ length: 4 }, (_, index) => ({ ...unknown, id: `spare-${index}`, name: `Spare ${index}` })));
  await page.route("**/api/events", (route) => route.fulfill({ status: 204 }));
  await page.route("**/api/state", (route) => route.fulfill({ contentType: "application/json", body: JSON.stringify(fixture) }));
  await openDashboard(page, m, session);
  await expect(page.locator(".metric-lead")).toContainText(m.ui.noRuntimeData);
  if (m === messages.ru) await expect(page.locator(".metric-lead")).not.toContainText("выключены");
  await page.setViewportSize({ width: 1280, height: 900 });
  expect(await page.locator(".overview-table").evaluate((element) => element.scrollWidth <= element.clientWidth + 1)).toBe(true);
  await page.locator(".main-nav").getByRole("button", { name: m.dashboard.tunnels, exact: true }).click();
  await selectTunnel(page, m, fixture.tunnels[0].name);
  await expect(page.locator(".tunnel-title")).toContainText(m.status.down);
  await page.locator(".tunnel-tabs").getByRole("button", { name: m.ui.connection, exact: true }).click();
  await expect(page.getByLabel(m.common.enabled, { exact: true })).toBeChecked();
  const toggleOffset = await page.locator(".toggle-row").evaluate((element) => Math.abs(element.querySelector(".mantine-Switch-track")!.getBoundingClientRect().top - element.querySelector(".mantine-Switch-label")!.getBoundingClientRect().top));
  expect(toggleOffset).toBeLessThanOrEqual(5);
  await expect(page.locator(".tunnel-facts")).toHaveAttribute("open", "");
  await selectTunnel(page, m, unknown.name);
  await expect(page.locator(".tunnel-title")).toContainText(m.ui.runtimeUnknown);
  await page.setViewportSize({ width: 390, height: 844 });
  const picker = page.getByRole("combobox", { name: m.ui.selectedTunnel, exact: true });
  await expect(picker).toBeVisible();
  await expect(page.locator(".tunnel-nav")).toHaveCount(0);
  await chooseOption(picker, primaryID);
  await expect(page.locator(".tunnel-facts")).not.toHaveAttribute("open", "");
  expect((await page.locator(".tunnel-title").boundingBox())!.y).toBeLessThan(744);
  await page.locator(".tunnel-facts>summary").click();
  await expect(page.locator(".tunnel-facts")).toHaveAttribute("open", "");
  await expectContained(page, page.locator(".tunnel-workspace"));
  await page.locator(".main-nav").getByRole("button", { name: m.common.maintenance, exact: true }).click();
  const backupTab = page.locator(".subtabs").getByRole("button", { name: m.maintenance.tabs.backup, exact: true });
  await backupTab.click();
  await expect(backupTab).toHaveAttribute("aria-current", "page");
  await page.locator(".maintenance-section").nth(1).getByRole("button", { name: m.backup.verify, exact: true }).click();
  const ratio = await page.getByRole("alert").evaluate((element) => {
    const style = getComputedStyle(element);
    const luminance = (value: string) => value.match(/[\d.]+/g)!.slice(0, 3).map(Number).map((channel) => channel / 255).map((channel) => channel <= .04045 ? channel / 12.92 : ((channel + .055) / 1.055) ** 2.4).reduce((sum, channel, index) => sum + channel * [.2126, .7152, .0722][index], 0);
    const foreground = luminance(style.color), background = luminance(style.backgroundColor);
    return (Math.max(foreground, background) + .05) / (Math.min(foreground, background) + .05);
  });
  expect(ratio).toBeGreaterThanOrEqual(4.5);
});

test("unified connection keeps import keys explicit and enlarged multipart QR retries in place", async ({ page, m, session }) => {
  await openDashboard(page, m, session);
  const tunnel = await createTunnel(page, m, "awg_2_0");
  const client = await createClient(page, tunnel, m);
  let qrRequests = 0, importRequests = 0, nextAttempts = 0;
  page.on("request", (request) => {
    if (/\/(qr|amnezia-vpn-qr|amnezia-vpn-qr-series)(\?|$)/.test(request.url())) qrRequests++;
    if (request.url().endsWith("/import-key")) importRequests++;
  });
  await page.route("**/api/clients/*/import-key", (route) => route.fulfill({ contentType: "application/json", body: JSON.stringify({ import_key: "vpn://BROWSER-TEST-FIXTURE", warning: "" }) }));
  await client.getByRole("button", { name: m.ui.connectClient, exact: true }).click();
  const linkDialog = page.getByRole("dialog");
  await expect(linkDialog.getByRole("button", { name: m.clientConfig.copyVpnKey, exact: true })).toBeVisible();
  await expectDecodedImage(linkDialog.locator(".qr-image"));
  expect(qrRequests).toBeGreaterThan(0);
  expect(importRequests).toBe(0);
  await expect(linkDialog.locator(".qr-config-option")).toHaveCount(1);
  await linkDialog.getByRole("button", { name: m.clientConfig.copyVpnKey, exact: true }).click();
  await expect(linkDialog.getByLabel(m.clientConfig.vpnImportLink, { exact: true })).toBeVisible();
  expect(importRequests).toBe(1);
  await page.keyboard.press("Escape");
  await page.route("**/api/clients/*/amnezia-vpn-qr-series", (route) => route.fulfill({ contentType: "application/json", body: JSON.stringify({ chunks: 2 }) }));
  const png = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=", "base64");
  await page.route("**/api/clients/*/amnezia-vpn-qr?*", (route) => {
    if (new URL(route.request().url()).searchParams.get("chunk") === "1" && ++nextAttempts === 1) return route.fulfill({ status: 503, body: "unavailable" });
    return route.fulfill({ contentType: "image/png", body: png });
  });
  await client.getByRole("button", { name: m.ui.connectClient, exact: true }).click();
  const parent = page.getByRole("dialog");
  await expectDecodedImage(parent.locator(".qr-image"));
  await parent.getByRole("button", { name: m.clientConfig.openLarger(m.clientConfig.amneziaVPNQR), exact: true }).click();
  const enlarged = page.getByRole("dialog").last();
  await enlarged.getByRole("button", { name: m.clientConfig.next, exact: true }).click();
  await expect(enlarged.getByRole("alert")).toBeVisible();
  await expect(enlarged.locator("img")).toHaveCount(0);
  await enlarged.getByRole("button", { name: m.common.retry, exact: true }).click();
  await expectDecodedImage(enlarged.locator(".qr-lightbox-image"));
  expect(nextAttempts).toBe(2);
  const enlargedClose = enlarged.getByRole("button", { name: m.clientConfig.closePreview, exact: true });
  await enlargedClose.focus();
  await page.keyboard.press("Shift+Tab");
  await expect(enlarged.getByRole("link", { name: m.clientConfig.downloadQR, exact: true })).toBeFocused();
  await page.keyboard.press("Tab");
  await expect(enlargedClose).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(page.getByRole("dialog")).toHaveCount(1);
  await expect(page.getByRole("dialog").getByRole("button", { name: m.clientConfig.openLarger(m.clientConfig.amneziaVPNQR), exact: true })).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(page.getByRole("dialog")).toHaveCount(0);
  await deleteTunnel(page, tunnel, m);
});

test("Legacy retains all nine fields in a full-width protocol layout", async ({ page, m, session }) => {
  await openDashboard(page, m, session);
  const tunnel = await createTunnel(page, m, "awg_legacy_1_0");
  await tunnel.getByRole("button", { name: m.ui.protocolParameters, exact: true }).click();
  const names = await tunnel.locator(".protocol-group [name]").evaluateAll((fields) => fields.map((field) => field.getAttribute("name")));
  expect([...names].sort()).toEqual(["Jc", "Jmin", "Jmax", "S1", "S2", "H1", "H2", "H3", "H4"].sort());
  expect(names.slice(0, 3)).toEqual(["Jc", "Jmin", "Jmax"]);
  const viewport = page.viewportSize()!;
  await page.setViewportSize({ width: 2534, height: 1000 });
  const widths = await tunnel.locator(".protocol-basic").evaluate((element) => ({ layout: element.clientWidth, column: element.querySelector(".protocol-column")!.clientWidth }));
  expect(widths.layout).toBe(widths.column);
  await page.setViewportSize(viewport);
  await deleteTunnel(page, tunnel, m);
});


test("empty tunnels expose one create action and filtered emptiness offers recovery", async ({ page, m, session }) => {
  await openDashboard(page, m, session);
  await page.locator(".main-nav").getByRole("button", { name: m.dashboard.tunnels, exact: true }).click();
  await openTunnelTools(page, m);
  await page.getByRole("searchbox", { name: m.ui.searchTunnels, exact: true }).fill("no-such-tunnel-ui-test");
  await expect(page.getByRole("button", { name: m.common.createTunnel, exact: true })).toHaveCount(1);
  await expect(page.getByRole("button", { name: m.ui.clearTunnelFilters, exact: true })).toHaveCount(1);
  await page.getByRole("button", { name: m.ui.clearTunnelFilters, exact: true }).click();
  await expect(page.getByRole("article")).toBeVisible();
  await page.route("**/api/state", async (route) => {
    const response = await route.fetch();
    const state = await response.json();
    await route.fulfill({ response, json: { ...state, tunnels: [] } });
  });
  await page.reload();
  await expect(page.getByRole("button", { name: m.common.createTunnel, exact: true })).toHaveCount(1);
  await page.getByRole("button", { name: m.common.createTunnel, exact: true }).click();
  await expect(page.getByRole("dialog").getByLabel(m.forms.protocol, { exact: true })).toBeVisible();
  await page.keyboard.press("Escape");
});
