import { Link } from "react-router";
import { catalog } from "./api";
import { Identity, State } from "./common";
import { useLive } from "./use-live";
import ui from "./cohorts.module.css";

const preview = (signal: AbortSignal) => catalog(new URLSearchParams(), signal, 10);

export default function Preview() {
  const data = useLive(preview);
  if (!data?.value) return <State error={data?.error}/>;
  const items = data.value.items;
  const first = items[0];
  const second = items.find(item => item.organization !== first?.organization) ?? items[1];
  return <div className={ui.preview}>
    <div className={ui.columns}>
      {first && <article className={ui.section}><Identity item={first}/></article>}
      {second && <article className={ui.section}><Identity item={second}/></article>}
    </div>
    <Link className={ui.button} to="/programs">Сравнить программы по вузу и году →</Link>
  </div>;
}
