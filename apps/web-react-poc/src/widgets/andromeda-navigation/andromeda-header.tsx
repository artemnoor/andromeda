import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { Link, useLocation } from "react-router";
import { ComparisonIndicator } from "@/shared/ui/comparison-indicator";
import { useSiteContent } from "@/shared/site-content/content";
import styles from "./andromeda-header.module.css";

function isCurrentPath(pathname: string, target: string): boolean {
  return pathname === target || (target === "/" && pathname === "/index.html");
}

export function AndromedaHeader({ onOpenChange }: { onOpenChange?: (open: boolean) => void } = {}) {
  const { menu: links } = useSiteContent();
  const [isOpen, setIsOpen] = useState(false);
  const [isScrolled, setIsScrolled] = useState(false);
  const siteHeaderRef = useRef<HTMLElement>(null);
  const openButtonRef = useRef<HTMLButtonElement>(null);
  const closeButtonRef = useRef<HTMLButtonElement>(null);
  const firstLinkRef = useRef<HTMLAnchorElement>(null);
  const menuPanelRef = useRef<HTMLDivElement>(null);
  const returnFocusRef = useRef(false);
  const location = useLocation();

  useLayoutEffect(() => {
    if (isOpen) firstLinkRef.current?.focus({ preventScroll: true });
    else if (returnFocusRef.current) {
      openButtonRef.current?.focus({ preventScroll: true });
      returnFocusRef.current = false;
    }
  }, [isOpen]);

  useEffect(() => {
    const updateHeaderBackground = () => {
      const headerBottom = siteHeaderRef.current?.getBoundingClientRect().bottom ?? 0;
      const firstScreen = document.querySelector<HTMLElement>("[data-header-background-trigger]");
      const shouldShowBackground = firstScreen
        ? firstScreen.getBoundingClientRect().bottom <= headerBottom
        : window.scrollY >= headerBottom;
      setIsScrolled(shouldShowBackground);
    };

    updateHeaderBackground();
    window.addEventListener("scroll", updateHeaderBackground, { passive: true });
    window.addEventListener("resize", updateHeaderBackground);
    return () => {
      window.removeEventListener("scroll", updateHeaderBackground);
      window.removeEventListener("resize", updateHeaderBackground);
    };
  }, []);

  useEffect(() => {
    if (!isOpen) return;
    const previousOverflow = document.body.style.overflow;
    const background = Array.from(document.querySelectorAll<HTMLElement>("main, #site-footer"), (element) => ({
      element,
      inert: element.inert,
    }));
    document.body.style.overflow = "hidden";
    for (const { element } of background) element.inert = true;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        returnFocusRef.current = true;
        setIsOpen(false);
        onOpenChange?.(false);
        return;
      }
      if (event.key !== "Tab") return;

      const focusable = [
        closeButtonRef.current,
        ...Array.from(menuPanelRef.current?.querySelectorAll<HTMLElement>('a[href]') ?? []),
      ].filter((element): element is HTMLElement => element !== null);
      const first = focusable[0];
      const last = focusable.at(-1);
      if (!first || !last) return;
      const activeIndex = focusable.findIndex((element) => element === document.activeElement);
      if (event.shiftKey && activeIndex <= 0) {
        event.preventDefault();
        last.focus();
      } else if (!event.shiftKey && (activeIndex === -1 || activeIndex === focusable.length - 1)) {
        event.preventDefault();
        first.focus();
      }
    };
    document.addEventListener("keydown", onKeyDown);
    return () => {
      document.body.style.overflow = previousOverflow;
      for (const { element, inert } of background) element.inert = inert;
      document.removeEventListener("keydown", onKeyDown);
    };
  }, [isOpen, onOpenChange]);

  function closeMenu(returnFocus = true) {
    returnFocusRef.current = returnFocus;
    setIsOpen(false);
    onOpenChange?.(false);
  }

  return (
    <div className={`${styles.headerRoot} ${isOpen ? styles.menuOpen : ""} ${isScrolled ? styles.headerScrolled : ""}`}>
      <header ref={siteHeaderRef} className={styles.siteHeader} aria-hidden="true" />
      <Link viewTransition className={styles.brandLockup} to="/" aria-label="Андромеда — главная" inert={isOpen} onClick={() => closeMenu(false)}>
        <img className={styles.andromedaMark} src="/assets/andromeda-symbol.webp" alt="" width="384" height="256" />
      </Link>
      <div className={styles.comparisonControl} inert={isOpen}><ComparisonIndicator /></div>
        <button
          ref={openButtonRef}
          hidden={isOpen}
          style={isOpen ? { display: "none" } : undefined}
          className={styles.menuButton}
          type="button"
          aria-label="Открыть меню"
          aria-expanded="false"
          aria-controls="andromeda-react-menu"
          onClick={() => {
            setIsOpen(true);
            onOpenChange?.(true);
          }}
        >
          <span />
          <span />
        </button>
      <div className={styles.backdrop} aria-hidden="true" onClick={() => closeMenu()} />
      <div
        ref={menuPanelRef}
        className={styles.menuShell}
        id="andromeda-react-menu"
        aria-label="Основная навигация"
        aria-modal="true"
        role="dialog"
        aria-hidden={!isOpen}
        inert={!isOpen}
      >
        {isOpen && (
          <button
            ref={closeButtonRef}
            className={`${styles.menuButton} ${styles.closeButton}`}
            type="button"
            aria-label="Закрыть меню"
            aria-expanded="true"
            aria-controls="andromeda-react-menu"
            onClick={() => closeMenu()}
          >
            <span aria-hidden="true" /><span aria-hidden="true" />
          </button>
        )}
        <aside className={styles.menuPanel}>
          <div className={styles.menuContent}>
            <nav aria-label="Разделы сайта">
              <ul className={styles.menuList}>
                {links.map((item, index) => {
                  const current = isCurrentPath(location.pathname, item.to);
                  const className = styles.menuLink;
                  return (
                    <li className={styles.menuItem} key={item.to}>
                        <Link viewTransition
                          ref={index === 0 ? firstLinkRef : undefined}
                          to={item.to}
                          className={className}
                          aria-current={current ? "page" : undefined}
                          onClick={() => closeMenu(false)}
                        >
                          <span className={styles.menuLabel}>{item.label}</span>
                        </Link>
                    </li>
                  );
                })}
              </ul>
            </nav>
          </div>
        </aside>
      </div>
    </div>
  );
}
