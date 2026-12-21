import { pickLanguage, type Language } from "./install-text";

/** Elige el idioma de la página: `?lang=` exacto (es, en o pt) manda sobre `Accept-Language`. */
export function requestLanguage(url: URL, acceptLanguage: string | null): Language {
  const requested = url.searchParams.get("lang");
  if (requested === "es" || requested === "en" || requested === "pt") return requested;
  return pickLanguage(acceptLanguage);
}
