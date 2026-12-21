/** `wrangler dev` sirve por http en el propio equipo; nada más puede usar http. */
export function isLoopbackHost(hostname: string): boolean {
  return hostname === "localhost" || hostname === "127.0.0.1" || hostname === "[::1]";
}

/**
 * El origen que se publica en páginas y scripts: siempre https, aunque la
 * petición llegara por http, salvo en el propio equipo.
 */
export function publicOrigin(url: URL): string {
  return url.protocol === "http:" && isLoopbackHost(url.hostname)
    ? url.origin
    : `https://${url.host}`;
}
