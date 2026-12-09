import {
  collection,
  doc,
  arrayUnion,
  onSnapshot,
  setDoc,
  serverTimestamp,
} from "firebase/firestore";

import { db } from "../../firebase";
import { runtimeApiUrl, fetchGuarded } from "../../apiBase";

// Guild-action status/history lives in Firestore by default. When the runtime backend is
// Supabase it is written through game-api and read by polling (no Firestore calls at all).
const POLL_MS = 2000;

export type GuildActionType =
  | "WAITING"
  | "ATTACK"
  | "HEAL";

export async function submitGuildAction(params: {
  sessionId: string;
  homeroom: string;
  guild: string;
  action: GuildActionType;
  round: number;
  event?: { amount: number; requestId: string; targets?: Array<{ studentId: string; studentName: string; amount: number }> };
}) {
  const apiUrl = runtimeApiUrl();
  if (apiUrl) {
    const res = await fetchGuarded(`${apiUrl}?action=guildaction`, {
      method: "POST",
      headers: { "Content-Type": "text/plain;charset=UTF-8" },
      body: JSON.stringify({ ...params, guildAction: params.action }),
    }, { retry: !!params.event?.requestId });
    const json = await res.json().catch(() => ({}));
    if (!res.ok || json?.ok === false) throw new Error(json?.error || "Guild action was not saved.");
    return;
  }
  const id = [
    params.sessionId,
    params.round,
    params.homeroom,
    params.guild,
  ].join("_");

  await setDoc(
    doc(db, "guildActions", id),
    {
      sessionId: params.sessionId,
      homeroom: params.homeroom,
      guild: params.guild,
      action: params.action,
      round: params.round,
      updatedAt: serverTimestamp(),
      ...(params.event ? { history: arrayUnion({ action: params.action, round: params.round, amount: params.event.amount, requestId: params.event.requestId, targets: params.event.targets || [], at: Date.now() }) } : {}),
    },
    { merge: true }
  );
}

export function subscribeGuildActions(
  sessionId: string,
  callback: (actions: any[]) => void
) {
  return onSnapshot(
    collection(db, "guildActions"),
    (snapshot) => {
      const rows = snapshot.docs
        .map((d) => ({
          id: d.id,
          ...d.data(),
        }))
        .filter(
          (r: any) =>
            String(r.sessionId || "") === String(sessionId)
        );

      callback(rows);
    }
  );
}

/** Live guildActions documents for one battle session, from whichever backend is active. */
export function subscribeGuildActionDocs(
  sessionId: string,
  callback: (docs: any[]) => void,
  onError?: (error: unknown) => void
) {
  const apiUrl = runtimeApiUrl();
  if (!apiUrl) {
    return onSnapshot(
      collection(db, "guildActions"),
      (snapshot) => {
        callback(
          snapshot.docs
            .map((d) => ({ id: d.id, ...d.data() }))
            .filter((r: any) => String(r.sessionId || "") === String(sessionId))
        );
      },
      (error) => onError?.(error)
    );
  }
  let stopped = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const tick = async () => {
    if (stopped) return;
    try {
      if (typeof document === "undefined" || !document.hidden) {
        const res = await fetch(`${apiUrl}?action=guildactions&sessionId=${encodeURIComponent(sessionId)}&_=${Date.now()}`, { cache: "no-store" });
        const json = await res.json();
        if (!stopped && json?.ok && Array.isArray(json.actions)) callback(json.actions);
      }
    } catch (error) {
      onError?.(error);
    }
    if (!stopped) timer = setTimeout(tick, POLL_MS);
  };
  void tick();
  return () => {
    stopped = true;
    if (timer) clearTimeout(timer);
  };
}
