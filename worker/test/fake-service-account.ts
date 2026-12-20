/**
 * Cuenta de servicio inventada para las pruebas. El par RSA se genera en cada
 * corrida: así no hay ninguna clave privada en el repositorio, ni falsa.
 */
const keyPair = (await crypto.subtle.generateKey(
  {
    name: "RSASSA-PKCS1-v1_5",
    modulusLength: 2048,
    publicExponent: new Uint8Array([1, 0, 1]),
    hash: "SHA-256",
  },
  true,
  ["sign", "verify"],
)) as CryptoKeyPair;

async function toPem(format: "pkcs8" | "spki", key: CryptoKey, label: string): Promise<string> {
  const der = new Uint8Array((await crypto.subtle.exportKey(format, key)) as ArrayBuffer);
  const body = btoa(String.fromCharCode(...der)).replace(/.{64}(?=.)/g, "$&\n");
  return `-----BEGIN ${label}-----\n${body}\n-----END ${label}-----`;
}

export const FAKE_PRIVATE_KEY = await toPem("pkcs8", keyPair.privateKey, "PRIVATE KEY");
export const FAKE_PUBLIC_KEY = await toPem("spki", keyPair.publicKey, "PUBLIC KEY");

export const FAKE_PROJECT_ID = "proyecto-falso";
export const FAKE_CLIENT_EMAIL = "falso@proyecto-falso.iam.gserviceaccount.com";
export const FAKE_TOKEN_URI = "https://oauth2.example.test/token";

export function fakeServiceAccount(): string {
  return JSON.stringify({
    type: "service_account",
    project_id: FAKE_PROJECT_ID,
    client_email: FAKE_CLIENT_EMAIL,
    private_key: FAKE_PRIVATE_KEY,
    token_uri: FAKE_TOKEN_URI,
  });
}
