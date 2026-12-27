import { useCallback, useMemo, useState, type FormEvent } from "react";
import { Link, useSearchParams } from "react-router";
import { card, change, history, message, PortalError, type Receipt } from "@/features/cohorts/api";
import { Admission, CheckedView, details, Evidence, Frame, Identity } from "@/features/cohorts/common";
import { useLive, useLiveView } from "@/features/cohorts/use-live";
import { deleteConflict, readConflict, saveConflict, type Edit } from "@/features/cohorts/conflict";
import { Choice, Subjects } from "@/features/cohorts/plan";
import ui from "@/features/cohorts/cohorts.module.css";
import styles from "@/features/catalog/programs.module.css";

export default function Editor() {
  const [params] = useSearchParams();
  const [id, setId] = useState(params.get("id") ?? "");
  const [token, setToken] = useState("");
  const [manualRelease, setRelease] = useState<string>();
  const [query, setQuery] = useState<{ id: string }>();
  const read = useMemo(() => query && ((signal: AbortSignal) => card(query.id, signal)), [query]);
  const result = useLive(read ?? null);
  const current = result?.value;
  const release = manualRelease ?? current?.release_id ?? "";
  // Only edits survive a refresh. Untouched fields always come from the live card.
  const [draft, setDraft] = useState<Edit>();
  const [saved, setSaved] = useState<Edit>();
  const [restored, setRestored] = useState(false);
  const [usingCopy, setUsingCopy] = useState(false);
  const [notice, setNotice] = useState("");
  const stale = draft && (restored || draft.base !== current?.release_id);
  function forget() {
    if (!saved) return;
    if (!deleteConflict(id.trim())) {
      setNotice("Не удалось удалить копию черновика из этой вкладки.");
      return;
    }
    setSaved(undefined);
    setUsingCopy(false);
    setNotice("");
  }
  function keep(edit: Edit) {
    const key = token.trim();
    if (key && (edit.note?.includes(key) || edit.locator?.includes(key))) {
      setNotice("Уберите ключ доступа из публичных полей.");
      return;
    }
    if (!saveConflict(id.trim(), edit)) {
      setNotice("Не удалось сохранить черновик. Оставьте вкладку открытой.");
      return;
    }
    setSaved(edit);
    setUsingCopy(true);
    setNotice("");
  }
  const [previous, setPrevious] = useState<{ id: string; release: string }>();
  const [receipt, setReceipt] = useState<Receipt>();
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [retry, setRetry] = useState<{ fingerprint: string; command: string }>();
  async function run(work: () => Promise<void>) {
    setBusy(true);
    setError("");
    try { await work(); }
    catch (failure) {
      if (failure instanceof PortalError && (failure.status === 409 || failure.status === 404)) {
        setQuery({ id: id.trim() });
        setError("Изменения не сохранены. Проверьте текущий выпуск карточки.");
      } else {
        setError(message(failure));
      }
    }
    finally { setBusy(false); }
  }
  function load(event: FormEvent) {
    event.preventDefault();
    setError("");
    setPrevious(undefined);
    setReceipt(undefined);
    setRelease(undefined);
    setSaved(readConflict(id.trim()));
    setNotice("");
    setQuery({ id: id.trim() });
  }
  function publish(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!current || stale || !token.trim()) return;
    const form = new FormData(event.currentTarget);
    const revoke = (event.nativeEvent as SubmitEvent).submitter?.getAttribute("value") === "revoke";
    if (revoke && !window.confirm("Снять карточку с публикации? Она останется доступна только в истории.")) return;
    const correction = revoke ? null : {
      note: String(form.get("note")).trim(), locator: String(form.get("locator")).trim(), source_sha256: current.source.sha256,
    };
    const fingerprint = JSON.stringify([current.id, current.release_id, correction]);
    const command = retry?.fingerprint === fingerprint ? retry.command : crypto.randomUUID();
    setRetry({ fingerprint, command });
    void run(async () => {
      const result = await change(current, token, command, correction);
      setReceipt(result);
      setRelease(release);
      setQuery(undefined);
      if (usingCopy) forget();
      setRestored(false);
      setDraft(undefined);
      setRetry(undefined);
      if (typeof BroadcastChannel === "function") {
        const channel = new BroadcastChannel("andromeda-catalog");
        channel.postMessage(result.release_id);
        channel.close();
      }
    });
  }
  return <Frame>
    <h1 className={styles.sectionTitle}>Редактура и история</h1>
    <fieldset disabled={busy} className={ui.editor}>
      <legend>Карточка программы</legend>
      <form className={ui.filters} onSubmit={load}>
        <label>Идентификатор программы<input required value={id} onChange={e => {
          setId(e.target.value);
          setQuery(undefined);
          setRelease(undefined);
          setDraft(undefined);
          setSaved(undefined);
          setUsingCopy(false);
          setRestored(false);
          setNotice("");
          setError("");
          setReceipt(undefined);
          setPrevious(undefined);
        }}/></label>
        <button className={ui.button}>Загрузить карточку</button>
      </form>
      <label>Ключ редактора или проверяющего<input type="password" autoComplete="off" value={token} onChange={e => {
        setToken(e.target.value);
        setPrevious(undefined);
      }}/></label>
      {query && !result && <p role="status">Проверяем текущую карточку…</p>}
      {result?.error && <p role="alert">{result.error}</p>}
      {notice && <p role="status">{notice}</p>}
      {draft && !saved && ((current && stale) || result?.error) && <div>
        <p>Можно сохранить введённые публичные поля и номер исходного выпуска на случай перезагрузки страницы.</p>
        <button type="button" className={ui.button} onClick={() => keep(draft)}>Сохранить в этой вкладке</button>
      </div>}
      {saved && <div>
        <p>В этой вкладке сохранена копия правки. После закрытия вкладки она может исчезнуть.</p>
        {current && !draft && <button type="button" className={ui.button} onClick={() => {
          setDraft(saved);
          setUsingCopy(true);
          setRestored(true);
        }}>Вернуть черновик</button>}
        <button type="button" className={ui.button} onClick={forget}>Удалить копию</button>
      </div>}
      {current && <form className={ui.section} key={current.release_id} onSubmit={publish}>
        <Identity item={current}/>
        <Evidence item={current}/>
        {stale && <div role="alert">
          <p>Черновик устарел. Сверьте правки с текущей карточкой перед публикацией.</p>
          <button type="button" className={ui.button} onClick={() => {
            setError("");
            setRestored(false);
            setDraft({ ...draft, base: current.release_id });
          }}>Правки сверены с новым выпуском</button>
          <button type="button" className={ui.button} onClick={() => {
            setError("");
            if (usingCopy) forget();
            setRestored(false);
            setDraft(undefined);
          }}>Сбросить правки</button>
        </div>}
        <label>Уточнённая координата источника<input name="locator" required maxLength={240}
          value={draft?.locator ?? current.editorial?.locator ?? current.source.locator}
          onChange={event => setDraft({ base: current.release_id, ...draft, locator: event.target.value })}/></label>
        <label>Публичное пояснение<textarea name="note" required maxLength={500} value={draft?.note ?? current.editorial?.note ?? ""}
          onChange={event => setDraft({ base: current.release_id, ...draft, note: event.target.value })}/></label>
        <div className={ui.row}>
          <button className={ui.button} disabled={!token.trim() || stale} value="publish">Опубликовать уточнение</button>
          <button className={ui.danger} disabled={!token.trim() || stale} value="revoke" formNoValidate>Снять с публикации</button>
        </div>
      </form>}
      {receipt && <div role="status" className={ui.section}>
        <strong>{receipt.action === "publish" ? "Уточнение опубликовано" : "Карточка снята с публикации"}</strong>
        <code data-receipt={receipt.release_id}>{receipt.release_id}</code>
        {receipt.replayed && <p>Повтор ранее выполненной команды.</p>}
        {receipt.action === "publish" && <Link className={ui.button} to={details(receipt.id)}>Открыть текущую карточку</Link>}
      </div>}
      <form className={ui.filters} onSubmit={event => {
        event.preventDefault();
        setError("");
        // The live default becomes a fixed historical query on submission.
        const requestedRelease = release.trim();
        setRelease(requestedRelease);
        setPrevious({ id: id.trim(), release: requestedRelease });
      }}>
        <label>Идентификатор выпуска<input required value={release} onChange={e => {
          setRelease(e.target.value);
          setPrevious(undefined);
        }}/></label>
        <button className={ui.button} disabled={!id.trim() || !token.trim()}>Открыть историю</button>
      </form>
    </fieldset>
    {busy && <p role="status">Выполняем запрос…</p>}
    {error && <p role="alert">{error}</p>}
    {previous && <HistoryPanel query={previous} token={token}/>}
  </Frame>;
}

function HistoryPanel({ query, token }: { query: { id: string; release: string }; token: string }) {
  const load = useCallback((signal: AbortSignal) => history(query.id, query.release, token, signal), [query, token]);
  const result = useLiveView(load, false);
  const previous = result?.response.value;
  if (!previous) return result?.response.error ? <p role="alert">{result.response.error}</p> : <p role="status">Открываем историю…</p>;
  return <CheckedView checking={!!result?.checking}><section aria-label="История" className={ui.section}>
      <h2>Исторический выпуск</h2>
      <Identity item={previous}/>
      <Evidence item={previous}/>
      <Admission item={previous}/>
      {previous.plan && <><Subjects plan={previous.plan}/><Choice item={previous} plan={previous.plan} historical={token} invalidate={result.invalidate}/></>}
    </section></CheckedView>;
}
