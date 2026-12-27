import { AcademicGuard } from "@/features/cohorts/common";
import { useLoaderData, type ClientLoaderFunctionArgs } from "react-router";
import ProgramDetail, { clientLoader as academicLoader } from "./program-detail";

// Keep the real BMSTU card and browser refresh, without a prerendered snapshot.
export { ErrorBoundary } from "./program-detail";

export function clientLoader(args: ClientLoaderFunctionArgs) {
  return academicLoader(args);
}

export default function LiveDetail() {
  const loaderData = useLoaderData<typeof clientLoader>();
  return <AcademicGuard><ProgramDetail loaderData={loaderData}/></AcademicGuard>;
}
