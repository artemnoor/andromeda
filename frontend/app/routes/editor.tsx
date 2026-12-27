import { useCallback, useMemo, useState, type FormEvent } from "react";
import { Link, useSearchParams } from "react-router";
import { card, change, history, withdrawal, message, PortalError, type Receipt } from "@/features/cohorts/api";
import { Admission, CheckedView, details, Evidence, Frame, Identity } from "@/features/cohorts/common";
import { useLive, useLiveView } from "@/features/cohorts/use-live";
import { deleteConflict, readConflict, saveConflict, type Edit } from "@/features/cohorts/conflict";
import { Choice, Subjects } from "@/features/cohorts/plan";
import ui from "@/features/cohorts/cohorts.module.css";
import styles from "@/features/catalog/programs.module.css";

type Pending = {
  card: Parameters<typeof change>[0];
  command: string;
  action: Parameters<typeof change>[3];
  historyRelease: string;
};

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
  const sameCopy = saved && draft && saved.base === draft.base && saved.note === draft.note && saved.locator === draft.locator;
  const [reason, setReason] = useState<{ base: string; text: string }>();
  const trimmed = reason?.text.trim() ?? "";
  const reasonStale = !!reason && reason.base !== current?.release_id;
  const validReason = !!trimmed && !trimmed.includes("\0") && Array.from(trimmed).length <= 500 && trimmed.toLowerCase() !== "portal revoke";
  const [notice, setNotice] = useState("");
  const stale = draft && (restored || draft.base !== current?.release_id);
  function forget() {
    if (!saved) return;
    if (!deleteConflict(id.trim())) {
      setNotice("Не удалось удалить копию черновика из этой вкладки.");
      return;
    }
    setSaved(undefined);
    setNotice("");
  }
  function keep(edit: Edit) {
    const key = token.trim();
    if (key && (edit.note?.includes(key) || edit.locator?.includes(key))) {
      setNotice("Уберите ключ доступа из публичных полей.");
      return;
    }
    if (saved && !window.confirm("Заменить сохранённую копию текущими правками? Предыдущая копия будет удалена.")) return;
    if (!saveConflict(id.trim(), edit)) {
      setNotice("Не удалось сохранить черновик. Оставьте вкладку открытой.");
      return;
    }
    setSaved(edit);
    setNotice("");
  }
  const [previous, setPrevious] = useState<{ id: string; release: string; withdrawn: boolean }>();
  const [receipt, setReceipt] = useState<Receipt>();
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const [retry, setRetry] = useState<Pending>();
  async function send(request: Pending) {
    setBusy(true);
    setError("");
    let result: Receipt;
    try {
      result = await change(request.card, token, request.command, request.action);
    } catch (failure) {
      if (!(failure instanceof PortalError) || failure.status >= 500 || failure.status === 408) {
        setRetry(request);
        return;
      }
      setRetry(undefined);
      if (failure.status === 409 || failure.status === 404) {
        setQuery({ id: id.trim() });
        setError("Изменения не сохранены. Проверьте текущий выпуск карточки.");
      } else {
        setError(message(failure));
      }
      return;
    } finally { setBusy(false); }
    setReceipt(result);
    setRelease(request.historyRelease);
    setPrevious(undefined);
    setQuery(undefined);
    if (result.action === "publish" && sameCopy) forget();
    setReason(undefined);
    setRestored(false);
    setDraft(undefined);
    setRetry(undefined);
    if (typeof BroadcastChannel === "function") {
      const channel = new BroadcastChannel("andromeda-catalog");
      channel.postMessage(result.release_id);
      channel.close();
    }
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
  function submitChange(event: FormEvent<HTMLFormElement>, revoke: boolean) {
    event.preventDefault();
    if (busy || retry || !current || stale || !token.trim()) return;
    const form = new FormData(event.currentTarget);
    if (revoke && (reasonStale || !validReason)) return;
    if (revoke && !window.confirm("Снять карточку с публикации? Она останется доступна только в истории.")) return;
    const action = revoke ? { reason: trimmed } : {
      note: String(form.get("note")).trim(), locator: String(form.get("locator")).trim(), source_sha256: current.source.sha256,
    };
    void send({ card: current, command: crypto.randomUUID(), action, historyRelease: release });
  }
  return <Frame>
    <h1 className={styles.sectionTitle}>Редактура и история</h1>
    <fieldset disabled={busy} className={ui.editor}>
      <legend>Карточка программы</legend>
      <form className={ui.filters} onSubmit={load}>
        <label>Идентификатор программы<input required value={id} onChange={e => {
          setId(e.target.value);
          setReason(undefined);
          setRetry(undefined);
          setQuery(undefined);
          setRelease(undefined);
          setDraft(undefined);
          setSaved(undefined);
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
        setRetry(undefined);
        setReason(undefined);
        setPrevious(undefined);
      }}/></label>
      {query && !result && <p role="status">Проверяем текущую карточку…</p>}
      {result?.error && <p role="alert">{result.error}</p>}
      {retry && current && current.release_id !== retry.card.release_id && <Identity item={current}/>}
      {retry && <section className={ui.section}>
        <p role="alert">Подтверждение не получено. Команда могла выполниться. Повтор доступен до ухода со страницы, смены ключа или программы.</p>
        <p>{"reason" in retry.action ? "Снятие с публикации" : "Публикация уточнения"} · {retry.card.id} · выпуск {retry.card.release_id}</p>
        <div className={ui.row}>
          <button type="button" className={ui.button} onClick={() => void send(retry)}>Повторить ту же команду</button>
          <button type="button" className={ui.button} onClick={() => setRetry(undefined)}>Отказаться от повтора</button>
        </div>
      </section>}
      {notice && <p role="status">{notice}</p>}
      {!retry && draft && !sameCopy && ((current && stale) || result?.error) && <div>
        <p>Можно сохранить введённые публичные поля и номер исходного выпуска на случай перезагрузки страницы.</p>
        <button type="button" className={ui.button} onClick={() => keep(draft)}>{saved ? "Заменить сохранённую копию" : "Сохранить в этой вкладке"}</button>
      </div>}
      {!retry && saved && <div>
        <p>В этой вкладке сохранена копия правки. После закрытия вкладки она может исчезнуть.</p>
        {current && !draft && <button type="button" className={ui.button} onClick={() => {
          setDraft(saved);
          setRestored(true);
        }}>Вернуть черновик</button>}
        <button type="button" className={ui.button} onClick={forget}>Удалить копию</button>
      </div>}
      {current && !retry && <form className={ui.section} key={current.release_id} onSubmit={event => submitChange(event, false)}>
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
            if (sameCopy) forget();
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
        </div>
      </form>}
      {current && !retry && <form className={ui.section} onSubmit={event => submitChange(event, true)}>
        <label>Причина снятия с публикации<textarea required value={reason?.text ?? ""} aria-describedby="reason-help"
          onChange={event => setReason(event.target.value ? { base: reason?.base ?? current.release_id, text: event.target.value } : undefined)}/></label>
        <p id="reason-help">Укажите причину своими словами (от 1 до 500 символов). Её увидит проверяющий.</p>
        {reason && !validReason && <p role="alert">Введите от 1 до 500 символов без пробелов по краям. Шаблон «Portal revoke» не подходит.</p>}
        {reasonStale && <div role="alert">
          <p>Выпуск изменился. Проверьте причину снятия с публикации.</p>
          <button type="button" className={ui.button} onClick={() => setReason({ base: current.release_id, text: trimmed })}>
            Причина сверена с новым выпуском
          </button>
        </div>}
        <div className={ui.row}>
          <button className={ui.danger} disabled={!token.trim() || stale || reasonStale || !validReason} value="revoke">Снять с публикации</button>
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
        const withdrawn = (event.nativeEvent as SubmitEvent).submitter?.getAttribute("value") === "withdrawal";
        setPrevious({ id: id.trim(), release: requestedRelease, withdrawn });
      }}>
        <label>Идентификатор выпуска<input required value={release} onChange={e => {
          setRelease(e.target.value);
          setPrevious(undefined);
        }}/></label>
        <button className={ui.button} disabled={!id.trim() || !token.trim()}>Открыть историю</button>
        <button className={ui.button} disabled={!id.trim() || !token.trim()} value="withdrawal">Проверить снятие с публикации</button>
      </form>
    </fieldset>
    {busy && <p role="status">Выполняем запрос…</p>}
    {error && <p role="alert">{error}</p>}
    {previous?.withdrawn ? <WithdrawalPanel query={previous} token={token}/> : previous && <HistoryPanel query={previous} token={token}/>}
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

function WithdrawalPanel({ query, token }: { query: { id: string; release: string }; token: string }) {
  const load = useCallback((signal: AbortSignal) => withdrawal(query.id, query.release, token, signal), [query, token]);
  const result = useLiveView(load, false);
  const record = result?.response.value;
  if (!record) return result?.response.error ? <p role="alert">{result.response.error}</p> : <p role="status">Проверяем снятие…</p>;
  return <CheckedView checking={!!result?.checking}><section aria-label="Снятие с публикации" className={ui.section}>
    <h2>Снятие с публикации</h2>
    <p>{record.reason_status === "recorded" ? record.reason : "В старой записи причина неизвестна."}</p>
    <dl>
      <dt>Программа</dt><dd>{record.id}</dd>
      <dt>Выпуск снятия</dt><dd>{record.release_id}</dd>
      <dt>Предыдущий выпуск</dt><dd>{record.previous_release_id}</dd>
      <dt>Решение</dt><dd>{record.decision_id}</dd>
      <dt>Время записи</dt><dd><time dateTime={record.recorded_at}>{record.recorded_at}</time></dd>
      <dt>SHA-256 источника</dt><dd><code>{record.source_sha256}</code></dd>
    </dl>
  </section></CheckedView>;
}
