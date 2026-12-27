import { createContext, useContext, useEffect, useState, type ReactNode } from "react";
import original from "./defaults.json";
import { db2Defaults } from "./db2-defaults";

const db2 = import.meta.env.VITE_ANDROMEDA_DB2 === "1";
const defaults = db2 ? db2Defaults : original;

const SiteContentContext = createContext(defaults);

export function SiteContentProvider({ children }: { children: ReactNode }) {
  const [content, setContent] = useState(defaults);

  useEffect(() => {
    const controller = new AbortController();
    fetch("/data/site-content.json", { signal: controller.signal, credentials: "omit" })
      .then(async (response) => {
        if (!response.ok || !response.headers.get("content-type")?.includes("application/json")) return;
        if (db2 && response.headers.get("x-site-content") !== "studio-db2") return;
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
