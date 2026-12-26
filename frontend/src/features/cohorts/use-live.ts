import { useEffect, useState } from "react";
import { message } from "./api";

type Result<T> = { value: T; error?: never } | { error: string; value?: never };

/** No stale reads after URL/selection changes, tab restore or a local publication.
 * Recheck visible documents every 30 seconds. A failed refresh replaces the view. */
export function useLive<T>(load: ((signal: AbortSignal) => Promise<T>) | null, followPortal = true) {
  const [result, setResult] = useState<{ load: typeof load; response: Result<T> }>();
  useEffect(() => {
    if (!load) return;
    const requestData = load;
    let active: AbortController | undefined;
    function refresh() {
      active?.abort();
      const request = new AbortController();
      active = request;
      const signal = AbortSignal.any([request.signal, AbortSignal.timeout(20000)]);
      requestData(signal).then(value => {
        if (!request.signal.aborted) setResult({ load, response: { value } });
      }).catch(error => {
        if (!request.signal.aborted) setResult({ load, response: { error: message(error) } });
      });
    }
    const updates = followPortal && typeof BroadcastChannel === "function" ? new BroadcastChannel("andromeda-catalog") : null;
    if (updates) updates.onmessage = () => {
      setResult(undefined);
      refresh();
    };
    function restored(event: PageTransitionEvent) {
      if (event.persisted) {
        setResult(undefined);
        refresh();
      }
    }
    window.addEventListener("pageshow", restored);
    window.addEventListener("focus", refresh);
    const timer = window.setInterval(() => {
      if (!document.hidden) refresh();
    }, 30000);
    refresh();
    return () => {
      active?.abort();
      updates?.close();
      window.removeEventListener("pageshow", restored);
      window.removeEventListener("focus", refresh);
      window.clearInterval(timer);
    };
  }, [load, followPortal]);
  return result?.load === load ? result.response : undefined;
}
