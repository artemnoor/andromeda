import { useEffect, useMemo, useState } from "react";
import { AcademicReleaseMismatchError, getActiveRelease } from "@/shared/api/client";
import { db2 } from "@/shared/api/mode";
import type { ProfTestData } from "./api";
import { resolveProfTestResult, ResultShareError, type ResultFragment, type ResultSnapshot } from "./result-share";

type Check = { status: "loading" } | { status: "error"; error: unknown }
  | { status: "ready"; snapshot: ResultSnapshot | null };

// A visible document renews its confirmation every 30 s. A stalled request
// gets at most another 15 s. Stop polling on failure (including rate limits).
const PERIOD = 30_000;
const TIMEOUT = 15_000;

export function useProfileCheck(fragment: ResultFragment | null, data: ProfTestData | null,
  results: boolean, retry: number, onMissing?: () => void): Check {
  // A transition into results must not reuse a successful questionnaire check.
  const source = useMemo(() => {
    if (fragment?.kind === "token") return { token: fragment.token, data: null, retry };
    if (db2 && fragment?.kind === "none" && data) return { token: null, data, results, retry };
    return null;
  }, [fragment, data, results, retry]);
  const [last, setLast] = useState<{ source: typeof source; check: Check }>();

  useEffect(() => {
    if (!source) return;
    const { token, data: catalog } = source;
    let active: AbortController | undefined;
    let deadline: number | undefined;
    let poll: number | undefined;
    let restoring = false;
    const publish = (check: Check) => setLast({ source, check });
    function stop() {
      window.clearTimeout(deadline);
      window.clearInterval(poll);
      active?.abort();
      active = undefined;
      restoring = false;
    }
    function hold() {
      stop();
      publish({ status: "loading" });
    }
    async function check() {
      const controller = new AbortController();
      active = controller;
      const { signal } = controller;
      if (db2) deadline = window.setTimeout(() => {
        stop();
        publish({ status: "error", error: new Error("Profile verification timed out") });
      }, TIMEOUT);
      try {
        const snapshot = token ? await resolveProfTestResult(token, db2 ? signal : undefined) : null;
        if (signal.aborted) return;
        if (db2) {
          const expected = snapshot?.releaseKey ?? catalog?.releaseKey;
          const release = await getActiveRelease(signal);
          if (!expected || expected !== release.release_key) {
            throw new AcademicReleaseMismatchError(expected ?? "", release.release_key);
          }
        }
        if (!signal.aborted) publish({ status: "ready", snapshot });
      } catch (error) {
        if (signal.aborted) return;
        stop();
        publish({ status: "error", error });
        if (onMissing && error instanceof ResultShareError && error.code === "result_not_found") onMissing();
      } finally {
        if (active === controller) {
          window.clearTimeout(deadline);
          active = undefined;
          restoring = false;
        }
      }
    }
    if (!db2) {
      void check();
      return stop;
    }

    const hidden = () => document.hidden || document.visibilityState === "hidden";
    function blur() {
      restoring = false;
    }
    function resume() {
      if (hidden()) return hold();
      // A single tab restore can emit pageshow, visibilitychange and focus.
      // Supersede background work, but share a pending restore until blur.
      if (restoring) return;
      hold();
      restoring = true;
      poll = window.setInterval(() => {
        if (hidden()) hold();
        else if (!active) void check();
      }, PERIOD);
      void check();
    }
    function restored(event: PageTransitionEvent) {
      if (event.persisted) resume();
    }
    document.addEventListener("visibilitychange", resume);
    window.addEventListener("focus", resume);
    window.addEventListener("blur", blur);
    window.addEventListener("pagehide", hold);
    window.addEventListener("pageshow", restored);
    resume();
    return () => {
      stop();
      document.removeEventListener("visibilitychange", resume);
      window.removeEventListener("focus", resume);
      window.removeEventListener("blur", blur);
      window.removeEventListener("pagehide", hold);
      window.removeEventListener("pageshow", restored);
    };
  }, [source, onMissing]);

  if (!source) return { status: "ready", snapshot: null };
  return last?.source === source ? last.check : { status: "loading" };
}
