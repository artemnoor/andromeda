import { db2 } from "@/shared/api/mode";

// q alone belongs to the university portal. Pin the academic catalog even
// when a legacy bookmark loses its last code, department or direction filter.
export function academicParams(search: URLSearchParams | string) {
  const params = new URLSearchParams(search);
  if (db2) params.set("scope", "bmstu");
  return params;
}

export function academicCatalog(search = "") {
  const query = db2 ? academicParams(search).toString() : search.replace(/^\?/, "");
  return query ? "/programs?" + query : "/programs";
}
