'use strict';

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function businessImagePath(url, supabaseUrl, bucket, businessId) {
  try {
    const parsed = new URL(url);
    const base = new URL(supabaseUrl);
    const prefix = `/storage/v1/object/public/${bucket}/`;
    if (parsed.origin !== base.origin || parsed.username || parsed.password ||
        parsed.search || parsed.hash || !parsed.pathname.startsWith(prefix) ||
        !UUID_RE.test(String(businessId))) return null;
    const path = decodeURIComponent(parsed.pathname.slice(prefix.length));
    const parts = path.split('/');
    if (parts.length !== 2 || parts[0] !== businessId ||
        !UUID_RE.test(parts[1].replace(/\.(?:jpg|jpeg|png|webp)$/i, '')) ||
        !/\.(?:jpg|jpeg|png|webp)$/i.test(parts[1]) || path.includes('..')) return null;
    return path;
  } catch (_) {
    return null;
  }
}

function isRealImage(buf) {
  return Buffer.isBuffer(buf) && (
    (buf.length >= 3 && buf[0] === 0xff && buf[1] === 0xd8 && buf[2] === 0xff) ||
    (buf.length >= 8 && buf.slice(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) &&
      buf.length >= 24 && buf.slice(12, 16).toString() === 'IHDR') ||
    (buf.length >= 12 && buf.slice(0, 4).toString() === 'RIFF' && buf.slice(8, 12).toString() === 'WEBP')
  );
}

module.exports = { businessImagePath, isRealImage };
