-- 23_private_photos.sql
--
-- Reel photos stop being public. A photo now opens only through a signed link that lasts
-- an hour, and only someone signed in (and, for operators, inside the plant when that rule
-- is on) can get one.
--
-- WHY A TICKET
-- Only the photo-links Edge Function can sign a link, but it calls the database from
-- Supabase's servers, so the network rule would be judging the wrong address. The phone
-- therefore asks for a ticket itself, where _require sees its real address, and the
-- function trades that ticket for links. A ticket covers one reel, works once, and lasts
-- two minutes.
--
-- ORDER: this file, then the photo-links function, then index.html, and only then
--   update storage.buckets set public = false where id = 'reel-photos';
-- To undo, set public back to true. The page works either way.

create table if not exists photo_tickets (
  ticket_hash text primary key,
  pipe_code   text not null,
  expires_at  timestamptz not null
);
alter table photo_tickets enable row level security;
revoke all on photo_tickets from public, anon, authenticated;

create or replace function api_photo_ticket(p_token text, p_pipe_code text) returns jsonb
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare t text := encode(gen_random_bytes(24), 'hex');
begin
  -- Thumbnails loading is not something a person did; opening the reel is already logged.
  perform set_config('srtp.log_id', '0', true);
  perform _require(p_token, array['Admin','Operator','Quality']);
  delete from photo_tickets where expires_at < now();
  insert into photo_tickets values
    (encode(digest(t, 'sha256'), 'hex'), trim(coalesce(p_pipe_code, '')), now() + interval '2 minutes');
  return jsonb_build_object('ticket', t);
end $$;

-- Null means the ticket is no good; an empty list means the reel has no photos.
create or replace function _photo_ticket_paths(p_ticket text) returns jsonb
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare pc text;
begin
  delete from photo_tickets
   where ticket_hash = encode(digest(coalesce(p_ticket, ''), 'sha256'), 'hex') and expires_at > now()
  returning pipe_code into pc;
  if pc is null then return null; end if;
  return coalesce((select jsonb_agg(storage_path) from photos
                    where pipe_code = pc and coalesce(storage_path, '') <> ''), '[]'::jsonb);
end $$;

revoke all on function _photo_ticket_paths(text) from public, anon, authenticated;
grant execute on function _photo_ticket_paths(text) to service_role;
grant execute on function api_photo_ticket(text, text) to anon, authenticated;

notify pgrst, 'reload schema';
