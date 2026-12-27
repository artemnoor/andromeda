import { AcademicGuard } from "@/features/cohorts/common";
import { ProfTestPage } from "../../src/features/prof-test/prof-test-page";
import { pageMeta } from "@/shared/seo";

export function meta() {
  return pageMeta("/discover");
}

export default function DiscoverRoute() {
  return import.meta.env.VITE_ANDROMEDA_DB2 === "1" ? <AcademicGuard><ProfTestPage/></AcademicGuard> : <ProfTestPage />;
}
