import { index, route } from "@react-router/dev/routes";
import type { RouteConfig } from "@react-router/dev/routes";

const db2 = process.env.VITE_ANDROMEDA_DB2 === "1";

export default [
  index("routes/home.tsx"),
  route("discover", "routes/discover.tsx"),
  route("programs", db2 ? "routes/live-programs.tsx" : "routes/programs.tsx"),
  route("programs/:slug", db2 ? "routes/live-detail.tsx" : "routes/program-detail.tsx"),
  route("compare", db2 ? "routes/live-compare.tsx" : "routes/compare.tsx"),
  ...(db2 ? [
    route("programs/cohort/:id", "routes/cohort.tsx"),
    route("editor", "routes/editor.tsx"),
  ] : []),
  route("feedback", "routes/feedback.tsx"),
  route("*", "routes/not-found.tsx"),
] satisfies RouteConfig;
