// R2 media handlers. Image files stay in Cloudflare R2; Postgres stores only URLs and the
// connection settings. The R2 secret key is stored AES-GCM encrypted (MEDIA_CONFIG_ENCRYPTION_KEY
// is a function secret) and is never returned to the browser.
type Json = Record<string, unknown>;
const enc = new TextEncoder();
const norm = (v: unknown) => String(v == null ? "" : v).trim();
const hex = (buf: ArrayBuffer | Uint8Array) => Array.from(new Uint8Array(buf)).map((b) => b.toString(16).padStart(2, "0")).join("");

async function sha256Hex(data: string | Uint8Array) {
  const bytes = typeof data === "string" ? enc.encode(data) : data;
  return hex(await crypto.subtle.digest("SHA-256", bytes as BufferSource));
}
async function hmac(key: Uint8Array | ArrayBuffer, data: string) {
  const k = await crypto.subtle.importKey("raw", key as BufferSource, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await crypto.subtle.sign("HMAC", k, enc.encode(data)));
}

// ---- config encryption ----------------------------------------------------
async function aesKey() {
  const raw = Deno.env.get("MEDIA_CONFIG_ENCRYPTION_KEY") || "";
  if (!raw) throw new Error("Set the MEDIA_CONFIG_ENCRYPTION_KEY function secret before connecting R2 here.");
  return crypto.subtle.importKey("raw", await crypto.subtle.digest("SHA-256", enc.encode(raw)), "AES-GCM", false, ["encrypt", "decrypt"]);
}
async function encrypt(plain: string) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv }, await aesKey(), enc.encode(plain)));
  return btoa(String.fromCharCode(...iv, ...ct));
}
async function decrypt(blob: string) {
  const bytes = Uint8Array.from(atob(blob), (c) => c.charCodeAt(0));
  const plain = await crypto.subtle.decrypt({ name: "AES-GCM", iv: bytes.slice(0, 12) }, await aesKey(), bytes.slice(12));
  return new TextDecoder().decode(plain);
}

function normalizePublicBase(raw: unknown) {
  let value = norm(raw).replace(/\/+$/, "");
  if (!/^https:\/\//i.test(value)) throw new Error("The public image URL must start with https://");
  if (/\.r2\.cloudflarestorage\.com/i.test(value)) throw new Error("Use the bucket's public r2.dev or custom-domain URL, not the private S3 endpoint.");
  return value;
}

async function loadConfig(db: any) {
  const { data, error } = await db.rpc("api_media_config_get");
  if (error) throw new Error(error.message);
  return (data || {}) as Json;
}
function publicStatus(cfg: Json) {
  const configured = !!(cfg.accountId && cfg.accessKeyId && cfg.secretEnc && cfg.bucket && cfg.publicBaseUrl);
  return {
    mediaConfigured: configured,
    mediaProvider: "R2",
    mediaBucket: norm(cfg.bucket),
    mediaPublicBaseUrl: norm(cfg.publicBaseUrl),
    mediaAccountId: norm(cfg.accountId) ? "configured" : "",
  };
}

// ---- SigV4 PUT to R2 ------------------------------------------------------
async function putObject(cfg: Json, key: string, body: Uint8Array, contentType: string) {
  const host = `${norm(cfg.accountId)}.r2.cloudflarestorage.com`;
  const region = "auto";
  const date = new Date();
  const amzDate = date.toISOString().replace(/[:-]|\.\d{3}/g, "");
  const day = amzDate.slice(0, 8);
  const path = `/${norm(cfg.bucket)}/${key.split("/").map(encodeURIComponent).join("/")}`;
  const payloadHash = await sha256Hex(body);
  const headers: Record<string, string> = { "content-type": contentType, host, "x-amz-content-sha256": payloadHash, "x-amz-date": amzDate };
  const signedHeaders = Object.keys(headers).sort().join(";");
  const canonicalHeaders = Object.keys(headers).sort().map((h) => `${h}:${headers[h]}\n`).join("");
  const canonical = ["PUT", path, "", canonicalHeaders, signedHeaders, payloadHash].join("\n");
  const scope = `${day}/${region}/s3/aws4_request`;
  const toSign = ["AWS4-HMAC-SHA256", amzDate, scope, await sha256Hex(canonical)].join("\n");
  const secret = await decrypt(norm(cfg.secretEnc));
  let k: Uint8Array = await hmac(enc.encode("AWS4" + secret), day);
  k = await hmac(k, region); k = await hmac(k, "s3"); k = await hmac(k, "aws4_request");
  const signature = hex(await hmac(k, toSign));
  const authorization = `AWS4-HMAC-SHA256 Credential=${norm(cfg.accessKeyId)}/${scope}, SignedHeaders=${signedHeaders}, Signature=${signature}`;
  const response = await fetch(`https://${host}${path}`, {
    method: "PUT",
    headers: { "Content-Type": contentType, "x-amz-content-sha256": payloadHash, "x-amz-date": amzDate, Authorization: authorization },
    body: body as unknown as BodyInit,
  });
  if (!response.ok) throw new Error(`Image storage rejected the upload (${response.status}).`);
}

const EXT: Record<string, string> = { "image/png": "png", "image/jpeg": "jpg", "image/webp": "webp", "image/gif": "gif" };
const MAX_BYTES = 8 * 1024 * 1024;

export async function mediaStatus(db: any): Promise<Json> {
  return publicStatus(await loadConfig(db));
}

export async function handleMedia(action: string, args: Json, db: any): Promise<Json> {
  const rpc = async (fn: string, a?: Json) => {
    const { data, error } = await db.rpc(fn, a);
    if (error) throw new Error(error.message);
    return data;
  };
  const cfg = await loadConfig(db);

  if (action === "adminconfiguremedia") {
    const next: Json = {
      accountId: norm(args.accountId),
      accessKeyId: norm(args.accessKeyId),
      bucket: norm(args.bucket),
      publicBaseUrl: normalizePublicBase(args.publicBaseUrl),
    };
    const secret = norm(args.secretAccessKey);
    if (!next.accountId || !next.accessKeyId || !secret || !next.bucket) throw new Error("Enter the R2 account ID, access key ID, secret and bucket.");
    next.secretEnc = await encrypt(secret);
    await rpc("api_media_config_set", { p: next });
    return { ok: true, ...publicStatus(next), now: new Date().toISOString() };
  }

  if (action === "adminupdatemediapublicurl") {
    if (!publicStatus(cfg).mediaConfigured) throw new Error("Cloudflare R2 image storage is not connected yet.");
    const nextBase = normalizePublicBase(args.publicBaseUrl);
    const next = { ...cfg, publicBaseUrl: nextBase };
    await rpc("api_media_config_set", { p: next });
    const repaired = await rpc("api_admin_rebase_media_urls", { p_old_base: norm(cfg.publicBaseUrl), p_new_base: nextBase });
    return { ok: true, ...publicStatus(next), repaired, now: new Date().toISOString() };
  }

  // adminuploadmedia
  const studentId = norm(args.studentId);
  const kind = norm(args.kind).toUpperCase();
  const mimeType = norm(args.mimeType) || "image/png";
  const base64 = String(args.base64 || "").replace(/\s+/g, "");
  if (!studentId) throw new Error("Missing studentId.");
  if (!["PORTRAIT", "COMPANION"].includes(kind)) throw new Error("Media kind must be PORTRAIT or COMPANION.");
  if (!base64) throw new Error("Image data is empty.");
  if (Math.floor((base64.length * 3) / 4) > MAX_BYTES) throw new Error("Image is larger than the 8 MB upload limit.");
  if (!publicStatus(cfg).mediaConfigured) throw new Error("Cloudflare R2 image storage is not connected yet.");
  const ctx = (await rpc("api_admin_media_context", { p_student_id: studentId })) as Json; // validates the student
  const ext = EXT[mimeType.toLowerCase()] || (norm(args.fileName).split(".").pop() || "png").toLowerCase().replace(/[^a-z0-9]/g, "") || "png";
  const objectKey = `${kind === "PORTRAIT" ? "portraits" : "companions"}/${norm(ctx.studentId)}.${ext}`;
  const bytes = Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
  await putObject(cfg, objectKey, bytes, mimeType);
  const publicUrl = `${norm(cfg.publicBaseUrl)}/${objectKey}`;
  const replaced = kind === "PORTRAIT" ? !!norm(ctx.portraitUrl) : !!norm(ctx.companionUrl);
  await rpc("api_admin_set_media", { p: {
    studentId, kind, publicUrl, objectKey, bucket: norm(cfg.bucket), fileName: norm(args.fileName),
    action: replaced ? "REPLACE" : "UPLOAD", companionStatus: args.companionStatus || "Active",
  } });
  return { ok: true, studentId, kind, publicUrl, repoPath: objectKey, mediaProvider: "R2", mediaBucket: norm(cfg.bucket), replaced, now: new Date().toISOString() };
}
