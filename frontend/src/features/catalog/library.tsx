import { useEffect, useState, useSyncExternalStore } from "react";
import { Link } from "react-router";
import { Bookmark } from "lucide-react";
import { comparisonSelection, favoritesSelection, useComparisonSelection } from "@/shared/browser-state/hooks";
import { getFavoritesSnapshot, storageKey, subscribe } from "@/shared/browser-state/storage";
import type { CatalogProgram } from "./model";

const recentKey = storageKey("andromeda.recent.v1");
export function recentPrograms(): string[] {
  try {
    const list: unknown = JSON.parse(localStorage.getItem(recentKey) || "[]");
    return Array.isArray(list) ? list.filter((key): key is string => typeof key === "string").slice(0,12) : [];
  } catch { return []; }
}

export function recordVisit(key: string) {
  try { localStorage.setItem(recentKey, JSON.stringify([key, ...recentPrograms().filter(id => id !== key)].slice(0,12))); }
  catch { /* Private browsing can disable storage. */ }
}

export function Favorite({ id, report }: { id: string; report: (message: string) => void }) {
  const saved = useSyncExternalStore(subscribe, () => getFavoritesSnapshot().includes(id), () => false);
  const title = saved ? "Убрать из избранного" : "В избранное";
  return <button type="button" className="ux-bookmark" aria-label={title} title={title} aria-pressed={saved}
    onClick={() => report(favoritesSelection.toggle(id,!saved) === "unavailable" ? "Не удалось сохранить избранное в браузере." : "")}>
    <Bookmark size={18} fill={saved ? "currentColor" : "none"} aria-hidden />
  </button>;
}

export function CompareDock({ programs, report }: { programs: readonly CatalogProgram[]; report: (message: string) => void }) {
  const keys = useComparisonSelection();
  const [compact, setCompact] = useState(false);
  const [removed, setRemoved] = useState<{before:readonly string[];after:string} | null>(null);
  useEffect(()=>{
    if (!removed) return;
    const timeout=setTimeout(()=>setRemoved(null),7000);
    return ()=>clearTimeout(timeout);
  },[removed]);
  function remove(key: string) {
    if (comparisonSelection.toggle(key,false)==="unavailable") return report("Не удалось изменить сравнение.");
    setRemoved({before:keys,after:JSON.stringify(keys.filter(id=>id!==key))});
  }
  useEffect(() => {
    if (keys.length < 2) return;
    let last = window.scrollY;
    function scroll() {
      if (Math.abs(window.scrollY-last) < 36) return;
      setCompact(window.scrollY > last && window.scrollY > 200);
      last = window.scrollY;
    }
    window.addEventListener("scroll",scroll,{passive:true});
    return () => window.removeEventListener("scroll",scroll);
  },[keys.length]);
  const undo = removed?.after===JSON.stringify(keys) ? removed : null;
  if (keys.length < 2 && !undo) return null;
  return <aside className="ux-dock" aria-label="Быстрое сравнение">
    {undo ? <button style={{maxWidth:"none"}} type="button" onClick={()=>{
      if (comparisonSelection.set(undo.before)==="available") setRemoved(null);
      else report("Не удалось восстановить выбор.");
    }}>Отменить удаление</button> : compact ? <button type="button" onClick={()=>setCompact(false)} aria-label="Показать выбранные программы">•••</button> :
      keys.map(key => {
        const item = programs.find(p => p.external_key === key || p.code === key);
        const title = item?.name || key;
        return <button key={key} type="button" title={title} aria-label={"Исключить из сравнения " + title}
          onClick={()=>remove(key)}>
          <span>{item?.code || key}</span> ×</button>;
      })}
    {keys.length>=2 && <Link to="/compare" viewTransition>Сравнить {keys.length}/3 →</Link>}
  </aside>;
}
