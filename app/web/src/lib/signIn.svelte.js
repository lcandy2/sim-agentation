import { flashStatus } from "./app.svelte.js";

export const signIn = $state({ session: null, awaitingReview: 0 });

async function request(path, options) {
  const response = await fetch(path, { cache: "no-store", ...options }).catch(
    () => null,
  );
  if (response?.status === 401) location.reload();
  return response?.ok ? response.json().catch(() => null) : null;
}

async function loadSession() {
  signIn.session = await request("/api/session");
}

async function refresh() {
  const restored = await request("/api/annotations/restored");
  if (restored) signIn.awaitingReview = restored.awaiting;
}

export function watchSignIn() {
  loadSession();
  refresh();
  const timer = setInterval(refresh, 3000);
  return () => clearInterval(timer);
}

export async function sendRestoredToAgent() {
  const result = await request("/api/annotations/restored", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: "{}",
  });
  if (!result?.ok)
    return flashStatus("Couldn't send the annotations to your agent");
  refresh();
}

export async function signOut() {
  const result = await request("/api/session", { method: "DELETE" });
  if (!result?.ok) return flashStatus("Couldn't sign out");
  location.reload();
}
