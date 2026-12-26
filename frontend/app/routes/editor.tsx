import { useCallback, useState, type FormEvent } from "react";
import { Link, useSearchParams } from "react-router";
import { card, change, history, message, type Card, type Receipt } from "@/features/cohorts/api";
import { Admission, details, Evidence, Frame, Identity } from "@/features/cohorts/common";
import { useLive } from "@/features/cohorts/use-live";
import { Choice, Subjects } from "@/features/cohorts/plan";
import ui from "@/features/cohorts/cohorts.module.css";
import styles from "@/features/catalog/programs.module.css";

export default function Editor() {
  const [params] = useSearchParams();
  const [id, setId] = useState(params.get("id") ?? "");
  const [token, setToken] = useState("");
  const [release, setRelease] = useState("");
  const [current, setCurrent] = useState<Card>();
  const [previous, setPrevious] = useState<{ id: string; release: string }>();
  const [receipt, setReceipt] = useState<Receipt>();
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [retry, setRetry] = useState<{ fingerprint: string; command: string }>();
  async function run(work: () => Promise<void>) {
    setBusy(true);
    setError("");
    try { await work(); }
    catch (failure) { setError(message(failure)); }
    finally { setBusy(false); }
  }
  function load(event: FormEvent) {
    event.preventDefault();
    setCurrent(undefined);
    setPrevious(undefined);
    setReceipt(undefined);
    void run(async () => {
      const item = await card(id.trim(), AbortSignal.timeout(15000));
      setCurrent(item);
      setRelease(item.release_id);
    });
  }
  function publish(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!current || !token.trim()) return;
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
      setCurrent(undefined);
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
          setCurrent(undefined);
          setReceipt(undefined);
          setPrevious(undefined);
        }}/></label>
        <button className={ui.button}>Загрузить карточку</button>
      </form>
      <label>Ключ редактора или проверяющего<input type="password" autoComplete="off" value={token} onChange={e => {
        setToken(e.target.value);
        setPrevious(undefined);
      }}/></label>
      {current && <form className={ui.section} key={current.release_id} onSubmit={publish}>
        <Identity item={current}/>
        <Evidence item={current}/>
        <label>Уточнённая координата источника<input name="locator" required maxLength={240}
          defaultValue={current.editorial?.locator ?? current.source.locator}/></label>
        <label>Публичное пояснение<textarea name="note" required maxLength={500} defaultValue={current.editorial?.note}/></label>
        <div className={ui.row}>
          <button className={ui.button} disabled={!token.trim()} value="publish">Опубликовать уточнение</button>
          <button className={ui.danger} disabled={!token.trim()} value="revoke" formNoValidate>Снять с публикации</button>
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
        setPrevious({ id: id.trim(), release: release.trim() });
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
  const result = useLive(load, false);
  const previous = result?.value;
  if (!previous) return result?.error ? <p role="alert">{result.error}</p> : <p role="status">Открываем историю…</p>;
  return <section aria-label="История" className={ui.section}>
      <h2>Исторический выпуск</h2>
      <Identity item={previous}/>
      <Evidence item={previous}/>
      <Admission item={previous}/>
      {previous.plan && <><Subjects plan={previous.plan}/><Choice item={previous} plan={previous.plan} historical={token}/></>}
    </section>;
}
