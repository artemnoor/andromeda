import { useEffect, useReducer, useState } from "react";
import { message, PortalError } from "./api";

type Result<T> = { value: T; error?: never } | { error: string; value?: never };

/** No stale reads after URL/selection changes, tab restore or a local publication.
 * Recheck visible documents every 30 seconds. A failed refresh replaces the view. */
export function useLive<T>(load: ((signal: AbortSignal) => Promise<T>) | null, followPortal = true, invalidateParent?: () => void) {
  const result = useLiveView(load, followPortal, invalidateParent);
  return result?.checking ? undefined : result?.response;
}

/** Stateful views may keep controls mounted while hidden. Never display their
 * previous response during a check, after a failed check or for a different URL. */
export function useLiveView<T>(load: ((signal: AbortSignal) => Promise<T>) | null, followPortal = true, invalidateParent?: () => void) {
  // Invalidate all in-flight reads of this resource, even those that finish
  // after a child request has established a conflict or loss of access.
  const [generation, invalidate] = useReducer((current: number) => current + 1, 0);
  const [result, setResult] = useState<{ generation: number; load: typeof load; response: Result<T>; checking?: boolean }>();
  useEffect(() => {
    if (!load) return;
    const requestData = load;
    let active: AbortController | undefined;
    let checkingThisFocus = false;
    function refresh(blocking = false) {
      active?.abort();
      checkingThisFocus = blocking;
      if (blocking) setResult(previous => previous && { ...previous, checking: true });
      const request = new AbortController();
      active = request;
      const signal = AbortSignal.any([request.signal, AbortSignal.timeout(20000)]);
      requestData(signal).then(value => {
        if (!request.signal.aborted) setResult({ generation, load, response: { value } });
      }).catch(error => {
        if (request.signal.aborted) return;
        // A validation error concerns only the selection. Other failures
        // require a new authoritative read before showing the card again.
        if (invalidateParent && !(error instanceof PortalError && error.status === 422)) {
          invalidateParent();
          return;
        }
        setResult({ generation, load, response: { error: message(error) } });
      }).finally(() => {
        if (active === request) {
          active = undefined;
          checkingThisFocus = false;
        }
      });
    }
    const updates = followPortal && typeof BroadcastChannel === "function" ? new BroadcastChannel("andromeda-catalog") : null;
    if (updates) updates.onmessage = () => refresh(true);
    // visibilitychange and focus can arrive together. A genuine blur between
    // two focus events means the earlier pending request is no longer enough.
    function blur() {
      checkingThisFocus = false;
    }
    function resume() {
      if (!document.hidden && !checkingThisFocus) refresh(true);
    }
    function visibility() {
      if (!document.hidden) {
        refresh(true);
        return;
      }
      active?.abort();
      active = undefined;
      checkingThisFocus = false;
      setResult(previous => previous && { ...previous, checking: true });
    }
    function restored(event: PageTransitionEvent) {
      if (event.persisted) refresh(true);
    }
    window.addEventListener("pageshow", restored);
    window.addEventListener("focus", resume);
    window.addEventListener("blur", blur);
    document.addEventListener("visibilitychange", visibility);
    const timer = window.setInterval(() => {
      if (!document.hidden && !active) refresh();
    }, 30000);
    refresh();
    return () => {
      active?.abort();
      updates?.close();
      window.removeEventListener("pageshow", restored);
      window.removeEventListener("focus", resume);
      window.removeEventListener("blur", blur);
      document.removeEventListener("visibilitychange", visibility);
      window.clearInterval(timer);
    };
  }, [load, followPortal, generation, invalidateParent]);
  return result?.load === load && result.generation === generation ? { ...result, invalidate } : undefined;
}
