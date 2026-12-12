import { createContext, useContext, useEffect, useState, type ReactNode } from "react";
import defaults from "./defaults.json";

const SiteContentContext = createContext(defaults);

export function SiteContentProvider({ children }: { children: ReactNode }) {
  const [content, setContent] = useState(defaults);

  useEffect(() => {
    const controller = new AbortController();
    fetch("/data/site-content.json", { signal: controller.signal, credentials: "omit" })
      .then(async (response) => {
        if (!response.ok || !response.headers.get("content-type")?.includes("application/json")) return;
        const published = await response.json() as typeof defaults | null;
        if (!controller.signal.aborted && published?.version === defaults.version) setContent(published);
      })
      .catch(() => undefined);
    return () => controller.abort();
  }, []);

  return <SiteContentContext.Provider value={content}>{children}</SiteContentContext.Provider>;
}

export function useSiteContent() {
  return useContext(SiteContentContext);
}
