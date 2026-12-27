import { useEffect, useLayoutEffect, useRef, useState } from "react";
import QRCode from "qrcode";
import { db2 } from "@/shared/api/mode";
import { resolveProfTestResult } from "./result-share";
import type { PdfReport } from "@/shared/sharing/report-model";
import styles from "./result-share.module.css";

export type ResultShareStatus =
  | { readonly status: "idle" | "checking" | "unconfirmed" }
  | { readonly status: "saving" }
  | { readonly status: "ready"; readonly link: string; readonly owner: { token: string; expiresAt: number } | null }
  | { readonly status: "error"; readonly message: string; readonly retryable: boolean };

export function ResultSharePanel({
  state,
  onCreate,
  onRetry,
  getReport,
}: {
  readonly state: ResultShareStatus;
  readonly onCreate: () => void;
  readonly onRetry: () => void;
  readonly getReport: () => Promise<PdfReport>;
}) {
  const [qrSource, setQrSource] = useState("");
  const [qrFailed, setQrFailed] = useState(false);
  const [notice, setNotice] = useState<string | { link: string; text: string }>("");
  const [pdfBusy, setPdfBusy] = useState(false);
  const [firstDeadline, setFirstDeadline] = useState<number>();
  const [retryExpired, setRetryExpired] = useState(false);
  // An idempotent retry may return a copy committed before the response was
  // lost. Check at the earliest possible expiry, even between normal polls.
  useEffect(() => {
    if (!firstDeadline) return;
    const timer = window.setTimeout(() => {
      setFirstDeadline(undefined);
      setRetryExpired(true);
      if (state.status === "ready" && state.owner && firstDeadline < state.owner.expiresAt) onRetry();
    }, Math.max(0, firstDeadline - Date.now()));
    return () => window.clearTimeout(timer);
  }, [firstDeadline, state, onRetry]);
  const fieldRef = useRef<HTMLInputElement>(null);
  const link = state.status === "ready" && !retryExpired ? state.link : "";
  const message = typeof notice === "string" ? notice : notice.link === link ? notice.text : "";
  const activeLink = useRef("");
  useLayoutEffect(() => {
    activeLink.current = link;
    return () => { activeLink.current = ""; };
  }, [link]);

  useEffect(() => {
    let cancelled = false;
    void (async () => {
      if (!link) {
        if (!cancelled) {
          setQrSource("");
          setQrFailed(false);
        }
        return;
      }
      try {
        const svg = await QRCode.toString(link, {
          type: "svg",
          errorCorrectionLevel: "M",
          margin: 1,
          width: 220,
          color: { dark: "#171717", light: "#ffffff" },
        });
        if (!cancelled) {
          setQrSource(`data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`);
          setQrFailed(false);
        }
      } catch {
        if (!cancelled) setQrFailed(true);
      }
    })();
    return () => { cancelled = true; };
  }, [link]);

  async function confirmLink() {
    if (!db2 || state.status !== "ready" || !state.owner) return true;
    if (!link || activeLink.current !== link) return false;
    try {
      if (Date.now() < state.owner.expiresAt) {
        await resolveProfTestResult(state.owner.token);
        if (Date.now() < state.owner.expiresAt && activeLink.current === link) return true;
      }
    } catch { /* Recheck through the page's normal missing/temporary error UI. */ }
    if (activeLink.current === link) onRetry();
    return false;
  }

  async function copyLink() {
    if (!link || (db2 && !(await confirmLink()))) return;
    let copied = false;
    try {
      await navigator.clipboard.writeText(link);
      copied = true;
    } catch { /* HTTP pages and browsers without Clipboard API fall back to selection. */ }
    if (activeLink.current !== link) return;
    if (!copied) {
      const field = fieldRef.current;
      if (field) {
        const focused = document.activeElement instanceof HTMLElement ? document.activeElement : null;
        field.focus();
        field.select();
        try { copied = document.execCommand("copy"); } catch { copied = false; }
        focused?.focus({ preventScroll: true });
      }
    }
    setNotice({ link, text: copied
      ? "Ссылка скопирована. Открой её на другом устройстве."
      : "Ссылка выделена — скопируй её вручную." });
  }

  async function downloadPdf() {
    if (pdfBusy) return;
    setPdfBusy(true);
    setNotice("Готовим PDF…");
    try {
      const { downloadReport } = await import("@/shared/sharing/download-report");
      const report = await getReport();
      // The report and its fonts load asynchronously. Check again when the
      // PDF renderer actually reads the URL, even if the panel was unmounted.
      if (db2 && state.status === "ready" && state.owner) {
        const { expiresAt } = state.owner;
        if (!(await confirmLink())) await downloadReport({ ...report, link: "" });
        else await downloadReport({ ...report, get link() {
          return activeLink.current === link && Date.now() < expiresAt ? link : "";
        } }, confirmLink);
      } else {
        await downloadReport(report);
      }
      setNotice("PDF готов. Файл передан браузеру для скачивания.");
    } catch {
      setNotice("Не получилось создать PDF. Попробуй ещё раз.");
    } finally {
      setPdfBusy(false);
    }
  }

  return (
    <section className={styles.panel} aria-labelledby="result-share-title" data-qa="result-share">
      <header className={styles.head}>
        <p className={styles.kicker}>{db2 ? "PDF И ССЫЛКА" : "ССЫЛКА НА РЕЗУЛЬТАТ"}</p>
        <h2 className={styles.heading} id="result-share-title">Сохранить результат</h2>
        <p className={styles.description}>
          {db2 ? link
            ? "Ссылка действует один час с момента создания. Ответы и рекомендации видны всем, у кого она есть."
            : "PDF можно скачать без ссылки. Если создать ссылку, на сервере сохранятся ответы, предпочтения и рекомендации. Ссылка будет действовать один час. Результат увидит любой, у кого она есть."
            : "Короткая ссылка откроет сохранённые рекомендации на другом устройстве без входа в аккаунт. Имя, email и баллы не сохраняются."}
        </p>
      </header>

      {state.status === "checking" && <p role="status">Проверяем ссылку…</p>}
      {state.status === "unconfirmed" && <div role="status">
        <p>Не удалось проверить ссылку. PDF можно скачать без неё.</p>
        <button className={styles.button} type="button" onClick={onRetry}>Проверить ссылку</button>
      </div>}
      {state.status === "saving" ? (
        <p className={styles.status} role="status" aria-live="polite">Сохраняем результат и готовим ссылку…</p>
      ) : null}

      {state.status === "error" ? (
        <div className={styles.errorBox} role="status">
          <p>{state.message}</p>
          {retryExpired ? <p className={styles.errorHint}>С первой попытки прошёл час. Сохрани PDF и обнови страницу, чтобы создать новую ссылку.</p> : <>
            <p className={styles.errorHint}>Результаты ниже доступны полностью. Ссылку можно попробовать сохранить ещё раз.</p>
            {state.retryable ? <button className={styles.button} type="button" onClick={onRetry}>Повторить сохранение</button> : null}
          </>}
        </div>
      ) : null}

      {state.status === "ready" && retryExpired &&
        <p role="status">С первой попытки прошёл час. Ссылка скрыта. PDF можно скачать без неё.</p>}
      {state.status === "ready" && link ? (
        <div className={styles.readyGrid}>
          <div className={styles.qrColumn}>
            {qrSource && !qrFailed ? (
              <img className={styles.qrImage} src={qrSource} width={220} height={220} alt="QR-код со ссылкой на сохранённый результат" />
            ) : (
              <p className={styles.qrFallback} role="status">
                {qrFailed ? "QR-код не удалось построить. Используй ссылку ниже." : "Готовим QR-код…"}
              </p>
            )}
            <p className={styles.qrCaption}>QR-код содержит ту же ссылку. Результат увидит любой, у кого есть ссылка.</p>
          </div>
          <div className={styles.linkColumn}>
            <label className={styles.label} htmlFor="result-share-link">Ссылка на сохранённый результат</label>
            <div className={styles.linkRow}>
              <input
                ref={fieldRef}
                className={styles.link}
                id="result-share-link"
                readOnly
                value={link}
                onFocus={(event) => event.currentTarget.select()}
              />
              <button className={styles.buttonPrimary} type="button" onClick={() => void copyLink()}>Скопировать ссылку</button>
            </div>
            <p className={styles.caption}>
              Снимок привязан к выпуску учебных планов, по которому пройден тест. При новом выпуске
              рекомендации не пересчитываются.
            </p>
          </div>
        </div>
      ) : null}

      <div className={styles.actions}>
        {db2 && state.status === "idle" &&
          <button className={styles.buttonPrimary} type="button" onClick={() => {
            setFirstDeadline(Date.now() + 3_600_000);
            setRetryExpired(false);
            onCreate();
          }}>Создать ссылку на час</button>}
        <button className={styles.button} type="button" onClick={() => void downloadPdf()} disabled={pdfBusy} aria-busy={pdfBusy}>
          {pdfBusy ? "Готовим PDF…" : "Скачать PDF"}
        </button>
      </div>
      {message ? <p className={styles.status} role="status" aria-live="polite">{message}</p> : null}
    </section>
  );
}
