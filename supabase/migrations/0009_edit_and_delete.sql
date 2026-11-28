-- Sendoff — editing and deleting a Sendoff
--
-- The organizer could always update and delete their own row ("organizer full access"), but two
-- things stood in the way of doing it from the app:
--
-- 1. Nothing stopped a Sendoff changing after it opened, although the app relies on that: once
--    the recipient has opened it, the cover, the words and the look are what they saw. A trigger
--    now holds those fields still. The plan can still rise (Plus bought afterwards changes the
--    look they see), and the recipient can still claim it.
--
-- 2. A Sendoff that had spent a paid credit could not be deleted: entitlements.consumed_by
--    referenced it with no delete action. delete_sendoff() deletes it, and gives the credit back
--    unless it opened: one deleted before the day can be spent on the next Sendoff, entries or
--    not. One that opened has done its job, so the credit stays spent and consumed_by keeps the
--    id of the Sendoff it went on; the foreign key goes.

-- ---------------------------------------------------------------------------
-- 1. An opened Sendoff stays as it was opened
-- ---------------------------------------------------------------------------
create or replace function keep_opened_sendoff() returns trigger
language plpgsql as $$
begin
  if old.state = 'open' and (
       new.state is distinct from old.state
    or new.occasion is distinct from old.occasion
    or new.recipient_name is distinct from old.recipient_name
    or new.recipient_photo_path is distinct from old.recipient_photo_path
    or new.from_line is distinct from old.from_line
    or new.cover_message is distinct from old.cover_message
    or new.theme_id is distinct from old.theme_id
    or new.music_track_id is distinct from old.music_track_id
    or new.apple_music_id is distinct from old.apple_music_id
    or new.apple_music_title is distinct from old.apple_music_title
    or new.apple_music_artist is distinct from old.apple_music_artist
    or new.moderation is distinct from old.moderation
    or new.reveal is distinct from old.reveal
    or new.opens_at is distinct from old.opens_at
    or new.closes_at is distinct from old.closes_at
    -- "Open it now" sets only the state; sendoff_open stamps opened_at on the recipient's first
    -- visit, so it may still be filled in once.
    or (old.opened_at is not null and new.opened_at is distinct from old.opened_at)
  ) then
    raise exception 'sendoff_opened' using errcode = 'P0001',
      hint = 'An opened Sendoff stays as the recipient saw it.';
  end if;
  return new;
end $$;

drop trigger if exists sendoffs_keep_opened on sendoffs;
create trigger sendoffs_keep_opened before update on sendoffs
  for each row execute function keep_opened_sendoff();

-- ---------------------------------------------------------------------------
-- 2. Delete a Sendoff
-- ---------------------------------------------------------------------------
alter table entitlements drop constraint if exists entitlements_consumed_by_fkey;

-- Returns how many credits came back (0 or 1 in practice). Entries, media rows and invites go
-- with the Sendoff (on delete cascade). Files in storage are the app's to remove first, while the
-- storage policies can still see the Sendoff (is_organizer); see SupabaseStore.delete(sendoff:).
create or replace function delete_sendoff(p_sendoff uuid)
returns int
language plpgsql volatile security definer set search_path = public as $$
declare
  s sendoffs%rowtype;
  returned int := 0;
begin
  select * into s from sendoffs where id = p_sendoff and organizer_id = auth.uid() for update;
  if not found then
    raise exception 'not_organizer' using errcode = 'P0001';
  end if;

  if s.state <> 'open' and s.opened_at is null then
    update entitlements set consumed_by = null where consumed_by = p_sendoff;
    get diagnostics returned = row_count;
  end if;

  delete from sendoffs where id = p_sendoff;
  return returned;
end $$;

revoke all on function delete_sendoff(uuid) from public, anon;
grant execute on function delete_sendoff(uuid) to authenticated;
