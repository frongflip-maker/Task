/* ส่งแจ้งเตือนเข้ามือถือ (Web Push) · GET = กุญแจสาธารณะให้แอปใช้ลงทะเบียนเครื่อง · POST = Supabase เรียกเมื่อถึงเวลา
   ใช้ค่าเดียวใน Vercel: PUSH_SECRET (กุญแจ VAPID คิดจากค่านี้ ถ้าเปลี่ยนค่า แต่ละเครื่องจะลงทะเบียนใหม่เองตอนเปิดแอป) */
const crypto = require("crypto");

const ALLOWED = /(^|\.)(push\.apple\.com|fcm\.googleapis\.com|push\.services\.mozilla\.com|notify\.windows\.com)$/;
const b64 = value => Buffer.from(value).toString("base64url");
const hmac = (key, data) => crypto.createHmac("sha256", key).update(data).digest();

function send(res, status, payload) {
  res.statusCode = status;
  res.setHeader("Content-Type", "application/json; charset=utf-8");
  res.setHeader("Cache-Control", "no-store");
  res.end(JSON.stringify(payload));
}

function vapidKeys(secret) {
  const d = crypto.createHash("sha256").update("taskroutine-vapid|" + secret).digest();
  d[0] &= 0x7f; // always below the curve order
  const ecdh = crypto.createECDH("prime256v1");
  ecdh.setPrivateKey(d);
  const pub = ecdh.getPublicKey();
  const key = crypto.createPrivateKey({ key: { kty: "EC", crv: "P-256", d: b64(d), x: b64(pub.subarray(1, 33)), y: b64(pub.subarray(33)) }, format: "jwk" });
  return { pub: b64(pub), key };
}

function vapidHeader(origin, keys, subject) {
  const head = b64(JSON.stringify({ typ: "JWT", alg: "ES256" }));
  const claims = b64(JSON.stringify({ aud: origin, exp: Math.floor(Date.now() / 1000) + 12 * 3600, sub: subject }));
  const sign = crypto.sign("sha256", Buffer.from(head + "." + claims), { key: keys.key, dsaEncoding: "ieee-p1363" });
  return `vapid t=${head}.${claims}.${b64(sign)}, k=${keys.pub}`;
}

/* RFC 8291 + RFC 8188 (aes128gcm) */
function encrypt(text, p256dh, auth) {
  const client = Buffer.from(p256dh, "base64url"), secret = Buffer.from(auth, "base64url"), salt = crypto.randomBytes(16);
  const ecdh = crypto.createECDH("prime256v1"), server = ecdh.generateKeys();
  const ikm = hmac(hmac(secret, ecdh.computeSecret(client)), Buffer.concat([Buffer.from("WebPush: info\0"), client, server, Buffer.from([1])]));
  const prk = hmac(salt, ikm);
  const key = hmac(prk, Buffer.from("Content-Encoding: aes128gcm\0\x01")).subarray(0, 16);
  const nonce = hmac(prk, Buffer.from("Content-Encoding: nonce\0\x01")).subarray(0, 12);
  const cipher = crypto.createCipheriv("aes-128-gcm", key, nonce);
  const body = Buffer.concat([cipher.update(Buffer.concat([Buffer.from(text), Buffer.from([2])])), cipher.final(), cipher.getAuthTag()]);
  const size = Buffer.alloc(4);
  size.writeUInt32BE(4096);
  return Buffer.concat([salt, size, Buffer.from([server.length]), server, body]);
}

async function deliver(item, keys, subject) {
  try {
    const url = new URL(item.endpoint);
    if (url.protocol !== "https:" || !ALLOWED.test(url.hostname)) return "gone";
    const payload = JSON.stringify({ title: item.title, body: item.body, day: item.day, tag: item.tag });
    const response = await fetch(url, {
      method: "POST",
      redirect: "error",
      signal: AbortSignal.timeout(8000),
      headers: { Authorization: vapidHeader(url.origin, keys, subject), "Content-Encoding": "aes128gcm", "Content-Type": "application/octet-stream", TTL: "3600", Urgency: "high" },
      body: encrypt(payload, item.p256dh, item.auth),
    });
    if (response.status === 404 || response.status === 410) return "gone";
    if (response.ok) return "sent";
    console.error("push failed", url.hostname, response.status, (await response.text()).slice(0, 200));
    return "failed";
  } catch (error) {
    console.error("push failed", String(error && error.message || error).slice(0, 200));
    return "failed";
  }
}

const same = (a, b) => crypto.timingSafeEqual(crypto.createHash("sha256").update(String(a || "")).digest(), crypto.createHash("sha256").update(b).digest());

module.exports = async function push(req, res) {
  const secret = String(process.env.PUSH_SECRET || "").trim();
  if (secret.length < 32) return send(res, 503, { error: "PUSH_SECRET is not configured" });
  const keys = vapidKeys(secret);
  if (req.method === "GET") return send(res, 200, { key: keys.pub });
  if (req.method !== "POST") { res.setHeader("Allow", "GET, POST"); return send(res, 405, { error: "Method not allowed" }); }
  if (!same(req.headers["x-push-secret"], secret)) return send(res, 401, { error: "Unauthorized" });
  let body = req.body;
  if (typeof body === "string") { try { body = JSON.parse(body); } catch { body = null; } }
  const items = Array.isArray(body && body.items) ? body.items.slice(0, 2000) : null;
  if (!items) return send(res, 400, { error: "Bad request" });
  const subject = "https://" + (process.env.VERCEL_PROJECT_PRODUCTION_URL || req.headers.host), results = [];
  for (let i = 0; i < items.length; i += 50) results.push(...await Promise.all(items.slice(i, i + 50).map(item => deliver(item, keys, subject))));
  const count = kind => results.filter(value => value === kind).length;
  return send(res, 200, { sent: count("sent"), failed: count("failed"), gone: [...new Set(items.filter((_, i) => results[i] === "gone").map(item => item.device))] });
};
