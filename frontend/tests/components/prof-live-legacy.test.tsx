import { act, cleanup, renderHook } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { useProfileCheck } from "@/features/prof-test/use-profile-check";
import type { ProfTestData } from "@/features/prof-test/api";

const { release, resolve } = vi.hoisted(() => ({ release: vi.fn(), resolve: vi.fn() }));
vi.mock("@/shared/api/client", () => ({ getActiveRelease: release }));
vi.mock("@/features/prof-test/result-share", () => ({ resolveProfTestResult: resolve }));

afterEach(() => {
  cleanup();
  vi.useRealTimers();
});

it("keeps the original discovery and one-shot link flow independent of DB2 checks", async () => {
  vi.useFakeTimers();
  const data = { releaseKey: "legacy" } as ProfTestData;
  const snapshot = { releaseKey: "historical" };
  resolve.mockResolvedValue(snapshot);
  const none = { kind: "none" } as const;
  const link = { kind: "token", token: "a".repeat(43) } as const;
  const ordinary = renderHook(() => useProfileCheck(none, data, true, 0));
  expect(ordinary.result.current).toEqual({ status: "ready", snapshot: null });
  const saved = renderHook(() => useProfileCheck(link, null, false, 0));
  await act(async () => {
    document.dispatchEvent(new Event("visibilitychange"));
    window.dispatchEvent(new PageTransitionEvent("pageshow", { persisted: true }));
    window.dispatchEvent(new Event("focus"));
    await vi.advanceTimersByTimeAsync(120_000);
  });
  expect(saved.result.current).toEqual({ status: "ready", snapshot });
  expect(resolve).toHaveBeenCalledOnce();
  expect(release).not.toHaveBeenCalled();
});
