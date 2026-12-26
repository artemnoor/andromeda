import { Link } from "react-router";
import { useSiteContent } from "@/shared/site-content/content";
import styles from "./site-footer.module.css";

export function SiteFooter() {
  const { footer, footerLinks } = useSiteContent();
  return <footer id="site-footer" className={styles.footer} aria-label="Подвал сайта">
    <div className={styles.top}>
      <div className={styles.intro}>
        <Link viewTransition to="/" className={styles.brand} aria-label="Андромеда — на главную">
          <img src="/assets/andromeda-symbol.webp" alt="" width="48" height="48" loading="lazy" />
          <span>Андромеда</span>
        </Link>
        <p>{footer.introFirst}<br /> {footer.introSecond}</p>
        <span className={styles.description}>{import.meta.env.VITE_ANDROMEDA_DB2 === "1" ? "Навигатор образовательных программ университетов" : footer.description}</span>
      </div>
      <nav className={styles.nav} aria-label="Разделы сайта">
        <h2>{footer.navigationTitle}</h2>
        {footerLinks.map(({ to, label }) => (
          <Link key={to} viewTransition to={to}>{label} <span aria-hidden="true">↗</span></Link>
        ))}
      </nav>
      <div className={styles.about}>
        <h2>{footer.aboutTitle}</h2>
        <p>{footer.about}</p>
        <a className={styles.backToTop} href="#top">Вернуться наверх <span aria-hidden="true">↑</span></a>
      </div>
    </div>
    <nav className={styles.socials} aria-label="Соцсети Андромеды">
      <a className={`${styles.socialLink} ${styles.telegram}`} href="https://t.me/proximart" target="_blank" rel="noreferrer" aria-label="Андромеда в Telegram">
        <span className={styles.socialIcon} aria-hidden="true" />
      </a>
      <a className={`${styles.socialLink} ${styles.vk}`} href="https://vk.ru/club236804216" target="_blank" rel="noreferrer" aria-label="Андромеда во ВКонтакте">
        <span className={styles.socialIcon} aria-hidden="true" />
      </a>
    </nav>
    <div className={styles.bottom}>
      <span>© {new Date().getFullYear()} Андромеда</span>
      <span>{footer.closing}</span>
      <span className={styles.palette} aria-hidden="true"><i /><i /><i /><i /></span>
    </div>
  </footer>;
}
