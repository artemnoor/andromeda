import type { AdmissionCampaignDto } from "@/shared/api/client";
import { db2 } from "@/shared/api/mode";

/** The compatibility API has no program-to-campaign selector. Do not resolve
 * ties by response order or silently substitute a previous year's campaign. */
export function admissionCampaign(items: readonly AdmissionCampaignDto[], profile = false) {
  const admissions = items.filter(item => item.campaign_kind === "admission");
  if (!db2 && profile) {
    const previous = admissions.find(item => item.year === 2026);
    if (previous) return { campaign: previous, issue: null };
  }
  const year = admissions.reduce((latest, item) => Math.max(latest, item.year), -Infinity);
  const latest = admissions.filter(item => item.year === year);
  if (db2 && latest.length > 1) {
    return { campaign: undefined, issue: `Найдено несколько кампаний за ${year} год. Для сверки нужно уточнить кампанию.` };
  }
  return { campaign: latest[0], issue: latest.length ? null : "В выпуске нет приёмной кампании." };
}
