/** Build flag is authoritative. The DB2 UI must not accept legacy responses. */
export const db2 = import.meta.env.VITE_ANDROMEDA_DB2 === "1";

type AcademicRelease = { release_key: string; source_bundle_sha256: string };

// The v1 catalog and its profile endpoints share one immutable release within
// a document. Portal releases are independent and are validated in cohorts/api.
export function academicProof() {
  let expected: AcademicRelease | undefined;
  function verify({ release_key, source_bundle_sha256 }: AcademicRelease) {
    if (!release_key || !/^[0-9a-f]{64}$/.test(source_bundle_sha256)
      || (expected && (expected.release_key !== release_key || expected.source_bundle_sha256 !== source_bundle_sha256))) {
      throw new Error("Не удалось подтвердить единый выпуск данных МГТУ. Обновите страницу.");
    }
    expected ??= { release_key, source_bundle_sha256 };
  }
  return {
    verify,
    headers(response: Response) {
      verify({
        release_key: response.headers.get("X-Release-Id") ?? "",
        source_bundle_sha256: response.headers.get("X-Source-Id") ?? "",
      });
    },
  };
}

export const academic = academicProof();

export function requireDB2(response: Response) {
  if (db2 && response.ok && response.headers.get("X-DB-Mode") !== "db2") {
    throw new Error("Сервер не подтвердил подключение DB 2.0.");
  }
  if (db2 && response.ok) academic.headers(response);
  return response;
}
