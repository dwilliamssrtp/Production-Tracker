// SRTP Production Tracker: trades a one-use ticket for links to one reel's photos.
//
// The bucket is private, so a photo opens only through a signed link. The caller gets a
// ticket from api_photo_ticket first, which is where the sign-in and plant-network checks
// happen. See supabase/23_private_photos.sql.
//
// verify_jwt is off because this app has no Supabase Auth logins. The ticket is the
// authentication: without a valid one, nothing is returned.
//
// Deploy with: supabase functions deploy photo-links --no-verify-jwt

import { createClient } from 'jsr:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const BUCKET = 'reel-photos';
const LINK_SECONDS = 3600;

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
  });
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ error: 'POST only' }, 405);

  let ticket = '';
  try {
    ticket = String((await req.json()).ticket ?? '');
  } catch {
    return json({ error: 'Bad request body' }, 400);
  }

  const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!);

  const { data: paths, error } = await admin.rpc('_photo_ticket_paths', { p_ticket: ticket });
  if (error) return json({ error: 'Could not check the photo ticket' }, 500);
  if (paths === null) return json({ error: 'That photo ticket has expired' }, 401);
  if (!paths.length) return json({ links: {}, seconds: LINK_SECONDS });

  const { data: signed, error: signErr } = await admin.storage.from(BUCKET).createSignedUrls(paths, LINK_SECONDS);
  if (signErr) return json({ error: 'Could not make photo links' }, 500);

  // A file missing from storage comes back with its own error; the others still open.
  const links: Record<string, string> = {};
  for (const s of signed) if (s.path && s.signedUrl) links[s.path] = s.signedUrl;
  return json({ links, seconds: LINK_SECONDS });
});
