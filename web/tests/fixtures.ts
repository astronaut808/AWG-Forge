import { expect, test as base, type APIRequestContext } from "@playwright/test";
import { messages, type Messages } from "../src/i18n";

export type Session = Awaited<ReturnType<APIRequestContext["storageState"]>>;

export const test = base.extend<{ m: Messages; noPageErrors: void }, { session: Session }>({
  session: [async ({ playwright }, use, workerInfo) => {
    const baseURL = workerInfo.project.use.baseURL!;
    const request = await playwright.request.newContext({ baseURL });
    try {
      const response = await request.post("/api/login", {
        headers: { Origin: baseURL },
        data: { password: "browser-test-only" },
      });
      expect(response.status()).toBe(200);
      // Share a real session across test files in each worker to preserve the login limiter.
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
