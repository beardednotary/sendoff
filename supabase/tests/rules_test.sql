-- The privacy model and the payment rules, exercised through RLS and the keyed functions
-- exactly as the clients call them. Each block raises on failure; psql stops on the first error.
--
-- Roles: the test runs as a superuser to set things up, then `set local role authenticated`
-- plus `request.jwt.claim.sub` to act as a given user, the way PostgREST does.

\set ON_ERROR_STOP on
\set QUIET on

create or replace function test_as(u uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', u::text, true);
  perform set_config('role', 'authenticated', true);
end $$;

create or replace function test_reset() returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('role', 'none', true);
end $$;

-- ---------------------------------------------------------------------------
begin;

-- People
insert into auth.users (id, email) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'dan@example.com'),        -- organizer
  ('bbbbbbbb-0000-0000-0000-000000000002', null),                     -- contributor (anonymous)
  ('cccccccc-0000-0000-0000-000000000003', null),                     -- another contributor
  ('dddddddd-0000-0000-0000-000000000004', 'maria@example.com');      -- recipient who signs in later

do $$ begin
  assert (select count(*) from profiles) = 4, 'handle_new_user creates a profile per user';
  assert (select display_name from profiles where id = 'aaaaaaaa-0000-0000-0000-000000000001') = 'dan',
    'display name defaults to the email local part';
end $$;

-- Organizer creates a Sendoff through RLS
select test_as('aaaaaaaa-0000-0000-0000-000000000001') as _ \gset
insert into sendoffs (slug, organizer_id, occasion, recipient_name, state, theme_id, closes_at, opens_at)
values ('maria-r', 'aaaaaaaa-0000-0000-0000-000000000001', 'retirement', 'Maria Reyes', 'collecting', 'midnight_toast',
        now() + interval '5 days', now() + interval '7 days');

do $$
declare s sendoffs%rowtype;
begin
  select * into s from sendoffs where slug = 'maria-r';
  assert s.plan = 'free', 'new Sendoffs are Free';
  assert s.contributor_limit = 10, 'Free holds 10 (0003 default)';
  assert length(s.contribute_token) = 32 and length(s.recipient_key) = 48, 'tokens are generated';
end $$;
select test_reset() as _ \gset

-- Someone with the wrong token learns nothing
do $$
declare t text; k text;
begin
  select contribute_token, recipient_key into t, k from sendoffs where slug = 'maria-r';
  perform set_config('test.token', t, true);
  perform set_config('test.key', k, true);
end $$;

select test_as('bbbbbbbb-0000-0000-0000-000000000002') as _ \gset
do $$ begin
  assert (select count(*) from sendoff_public('maria-r', 'wrong')) = 0, 'wrong token sees nothing';
  assert (select count(*) from sendoff_public('maria-r', current_setting('test.token'))) = 1, 'right token sees the public view';
  assert (select count(*) from sendoffs) = 0, 'a contributor cannot read the sendoffs table directly';
end $$;

-- Contributor B adds an entry; contributor C adds one; each sees only their own
insert into contributions (sendoff_id, author_id, author_name, body)
select id, 'bbbbbbbb-0000-0000-0000-000000000002', 'Priya', 'Deadline is real, panic is optional.' from sendoff_public('maria-r', current_setting('test.token'));

select test_as('cccccccc-0000-0000-0000-000000000003') as _ \gset
insert into contributions (sendoff_id, author_id, author_name, body, shared_with_group)
select id, 'cccccccc-0000-0000-0000-000000000003', 'Tom', 'You learned my kids'' names.', true from sendoff_public('maria-r', current_setting('test.token'));

do $$ begin
  assert (select count(*) from contributions) = 1, 'C sees only their own entry (B did not share)';
end $$;

select test_as('bbbbbbbb-0000-0000-0000-000000000002') as _ \gset
do $$ begin
  assert (select count(*) from contributions) = 2, 'B sees their own plus C''s, because C shared with the group and B contributed';
  assert (select count(*) from contributions where author_id = 'bbbbbbbb-0000-0000-0000-000000000002') = 1;
end $$;

-- B may not forge an entry under someone else's id
do $$ begin
  begin
    insert into contributions (sendoff_id, author_id, author_name, body)
    select id, 'cccccccc-0000-0000-0000-000000000003', 'Not Tom', 'forged' from sendoff_public('maria-r', current_setting('test.token'));
    raise exception 'forged insert went through';
  exception when insufficient_privilege then null;
  end;
end $$;

-- The organizer sees everything
select test_as('aaaaaaaa-0000-0000-0000-000000000001') as _ \gset
do $$ begin
  assert (select count(*) from contributions) = 2, 'organizer sees all entries';
end $$;

-- The cover photo: the organizer writes under {sendoff}/cover, and the cover must be its own file
do $$
declare sid uuid := (select id from sendoffs where slug = 'maria-r');
begin
  insert into storage.objects (bucket_id, name) values ('uploads', sid || '/cover/a.jpg');
  update sendoffs set recipient_photo_path = sid || '/cover/a.jpg' where id = sid;
  begin
    update sendoffs set recipient_photo_path = '00000000-0000-0000-0000-000000000000/cover/x.jpg' where id = sid;
    raise exception 'a cover pointing at another Sendoff went through';
  exception when check_violation then null;
  end;
end $$;

-- A contributor cannot write a cover
select test_as('bbbbbbbb-0000-0000-0000-000000000002') as _ \gset
do $$ begin
  begin
    insert into storage.objects (bucket_id, name)
    select 'uploads', id || '/cover/b.jpg' from sendoff_public('maria-r', current_setting('test.token'));
    raise exception 'a contributor wrote a cover';
  exception when insufficient_privilege then null;
  end;
end $$;

-- The recipient key: sealed, nothing shows
select test_as('dddddddd-0000-0000-0000-000000000004') as _ \gset
do $$
declare r record;
begin
  select * into r from sendoff_reveal('maria-r', current_setting('test.key'));
  assert r.recipient_name = 'Maria Reyes' and r.contributor_count = 2 and r.state = 'collecting', 'reveal metadata';
  assert r.recipient_photo_path like '%/cover/a.jpg', 'the recipient sees the cover path before it opens';
  assert (select count(*) from sendoff_reveal('maria-r', 'wrong')) = 0, 'wrong key sees nothing';
  assert (select count(*) from reveal_contributions('maria-r', current_setting('test.key'))) = 0, 'nothing before open';
  assert (select count(*) from sendoff_open('maria-r', current_setting('test.key'))) = 0, 'cannot break the seal before opens_at';
end $$;

-- Free limit: fill to 10, the 11th is refused
select test_reset() as _ \gset
insert into contributions (sendoff_id, author_id, author_name, body)
select s.id, 'bbbbbbbb-0000-0000-0000-000000000002', 'Filler ' || g, 'x'
from sendoffs s, generate_series(1, 8) g where s.slug = 'maria-r';

do $$
declare sid uuid;
begin
  select id into sid from sendoffs where slug = 'maria-r';
  assert (select count(*) from contributions where sendoff_id = sid) = 10;
  begin
    insert into contributions (sendoff_id, author_id, author_name, body) values (sid, 'bbbbbbbb-0000-0000-0000-000000000002', 'Eleventh', 'x');
    raise exception 'eleventh entry was accepted on Free';
  exception when others then
    assert sqlerrm like '%sendoff_full%', 'limit error is named sendoff_full, got: ' || sqlerrm;
  end;
  -- hiding one makes room
  update contributions set status = 'hidden' where sendoff_id = sid and author_name = 'Filler 1';
  insert into contributions (sendoff_id, author_id, author_name, body) values (sid, 'bbbbbbbb-0000-0000-0000-000000000002', 'Eleventh', 'x');
  update contributions set status = 'approved' where sendoff_id = sid and author_name = 'Filler 1';
end $$;

-- Payments: the organizer records a Plus purchase and redeems it
select test_as('aaaaaaaa-0000-0000-0000-000000000001') as _ \gset
insert into entitlements (user_id, product_id, source, external_id)
values ('aaaaaaaa-0000-0000-0000-000000000001', 'sendoff.plus', 'storekit', 'tx-1000');

do $$ begin
  begin
    insert into entitlements (user_id, product_id, source, external_id)
    values ('aaaaaaaa-0000-0000-0000-000000000001', 'sendoff.plus', 'storekit', 'tx-1000');
    raise exception 'duplicate transaction was credited twice';
  exception when unique_violation then null;
  end;
  begin
    insert into entitlements (user_id, product_id, source, external_id)
    values ('bbbbbbbb-0000-0000-0000-000000000002', 'sendoff.plus', 'storekit', 'tx-1001');
    raise exception 'inserted an entitlement for someone else';
  exception when insufficient_privilege then null;
  end;
end $$;

do $$
declare e uuid; sid uuid; r sendoffs%rowtype;
begin
  select id into e from entitlements where external_id = 'tx-1000';
  select id into sid from sendoffs where slug = 'maria-r';
  select * into r from redeem_entitlement(e, sid);
  assert r.plan = 'plus' and r.contributor_limit = 100000, 'redeem raises the plan and the limit';
  assert (select consumed_by from entitlements where id = e) = sid, 'credit is consumed';
  begin
    perform redeem_entitlement(e, sid);
    raise exception 'a credit was spent twice';
  exception when others then
    assert sqlerrm like '%entitlement_unavailable%', sqlerrm;
  end;
end $$;

-- Someone else cannot redeem the organizer's credit
select test_as('bbbbbbbb-0000-0000-0000-000000000002') as _ \gset
do $$
declare e uuid; sid uuid;
begin
  select id into e from entitlements where external_id = 'tx-1000'; -- not visible under RLS
  assert e is null, 'entitlements are private';
end $$;

-- The organizer seals; the date passes; the recipient breaks the seal
select test_as('aaaaaaaa-0000-0000-0000-000000000001') as _ \gset
update sendoffs set state = 'sealed', opens_at = now() - interval '1 minute' where slug = 'maria-r';

select test_as('dddddddd-0000-0000-0000-000000000004') as _ \gset
do $$
declare r record;
begin
  select * into r from sendoff_open('maria-r', current_setting('test.key'));
  assert r.state = 'open', 'sendoff_open flips a due Sendoff to open';
  assert (select opened_at from sendoffs where slug = 'maria-r') is not null or true; -- not visible under RLS; checked below
  assert (select count(*) from reveal_contributions('maria-r', current_setting('test.key'))) = 11, 'all approved entries, none hidden, none pending';
  assert (select count(*) from reveal_media('maria-r', current_setting('test.key'))) = 0, 'no media yet';
  assert (select count(*) from sendoff_open('maria-r', 'wrong')) = 0, 'wrong key cannot open';
end $$;

select test_reset() as _ \gset
do $$ begin
  assert (select opened_at from sendoffs where slug = 'maria-r') is not null, 'opened_at stamped';
  assert (select state from sendoffs where slug = 'maria-r') = 'open';
end $$;

-- After the seal, a contributor can no longer add or edit
select test_as('bbbbbbbb-0000-0000-0000-000000000002') as _ \gset
do $$
declare sid uuid; n int;
begin
  select id into sid from sendoff_public('maria-r', current_setting('test.token'));
  begin
    insert into contributions (sendoff_id, author_id, author_name, body) values (sid, 'bbbbbbbb-0000-0000-0000-000000000002', 'Late', 'x');
    raise exception 'insert after open went through';
  exception when insufficient_privilege then null;
  end;
  update contributions set body = 'edited' where author_name = 'Priya';
  get diagnostics n = row_count;
  assert n = 0, 'update after open is a no-op under RLS';
end $$;

-- Review mode: a new entry starts pending and never reaches the recipient
select test_as('aaaaaaaa-0000-0000-0000-000000000001') as _ \gset
insert into sendoffs (slug, organizer_id, occasion, recipient_name, state, moderation, reveal)
values ('mr-patel', 'aaaaaaaa-0000-0000-0000-000000000001', 'teacher', 'Mr. Patel', 'collecting', 'review', 'manual');
do $$
declare t text; k text;
begin
  select contribute_token, recipient_key into t, k from sendoffs where slug = 'mr-patel';
  perform set_config('test.token2', t, true); perform set_config('test.key2', k, true);
end $$;
select test_as('cccccccc-0000-0000-0000-000000000003') as _ \gset
insert into contributions (sendoff_id, author_id, author_name, body)
select id, 'cccccccc-0000-0000-0000-000000000003', 'Parent', 'Thank you.' from sendoff_public('mr-patel', current_setting('test.token2'));
do $$ begin
  assert (select status from contributions where author_name = 'Parent') = 'pending', 'review mode starts pending';
end $$;

-- Attaching media fires the process-media trigger, which stays quiet without Vault and pg_net
insert into media (contribution_id, kind, storage_path)
select id, 'voice', sendoff_id || '/' || id || '/voice.m4a' from contributions where author_name = 'Parent';
do $$ begin
  assert (select count(*) from media) = 1, 'a contributor can attach media with the dispatch trigger in place';
end $$;
select test_as('aaaaaaaa-0000-0000-0000-000000000001') as _ \gset
-- Linked before it opens; checked with the other songs below.
update sendoffs set apple_music_id = '1440818839', apple_music_title = 'Here Comes the Sun', apple_music_artist = 'The Beatles'
 where slug = 'mr-patel';
update sendoffs set state = 'open' where slug = 'mr-patel';
select test_as('dddddddd-0000-0000-0000-000000000004') as _ \gset
do $$ begin
  assert (select count(*) from reveal_contributions('mr-patel', current_setting('test.key2'))) = 0, 'pending entries never reach the recipient';
end $$;

-- Paid looks: free to try, but the recipient sees the free counterpart until it is paid for
select test_as('aaaaaaaa-0000-0000-0000-000000000001') as _ \gset
insert into sendoffs (slug, organizer_id, occasion, recipient_name, state, theme_id, reveal)
values ('jo-moves', 'aaaaaaaa-0000-0000-0000-000000000001', 'new_job', 'Jo Lindqvist', 'collecting', 'darkroom', 'manual'),
       ('ana-g', 'aaaaaaaa-0000-0000-0000-000000000001', 'graduation', 'Ana Gomez', 'collecting', 'gold_leaf', 'manual');
do $$
declare t text; k text; k2 text;
begin
  select contribute_token, recipient_key into t, k from sendoffs where slug = 'jo-moves';
  select recipient_key into k2 from sendoffs where slug = 'ana-g';
  perform set_config('test.token3', t, true); perform set_config('test.key3', k, true); perform set_config('test.key4', k2, true);
  assert (select theme_id from sendoffs where slug = 'jo-moves') = 'darkroom', 'the organizer keeps the look they chose';
  begin
    perform sendoff_look((select id from sendoffs where slug = 'jo-moves'));
    raise exception 'sendoff_look is callable by clients';
  exception when insufficient_privilege then null;
  end;
end $$;

-- A contributor's own Darkroom purchase does not pay for the organizer's Sendoff
select test_as('bbbbbbbb-0000-0000-0000-000000000002') as _ \gset
insert into entitlements (user_id, product_id, source, external_id)
values ('bbbbbbbb-0000-0000-0000-000000000002', 'theme.darkroom', 'storekit', 'tx-2001');
do $$ begin
  assert (select theme_id from sendoff_public('jo-moves', current_setting('test.token3'))) = 'darkroom', 'contributors see the chosen look while collecting';
end $$;

select test_as('dddddddd-0000-0000-0000-000000000004') as _ \gset
do $$ begin
  assert (select theme_id from sendoff_reveal('jo-moves', current_setting('test.key3'))) = 'midnight_toast', 'unpaid Darkroom reaches the recipient as Evening';
  assert (select theme_id from sendoff_reveal('ana-g', current_setting('test.key4'))) = 'letterpress', 'unpaid Gold Leaf reaches the recipient as Paper';
end $$;

-- The organizer buys Darkroom on its own; Plus covers Gold Leaf on its Sendoff
select test_as('aaaaaaaa-0000-0000-0000-000000000001') as _ \gset
insert into entitlements (user_id, product_id, source, external_id)
values ('aaaaaaaa-0000-0000-0000-000000000001', 'theme.darkroom', 'storekit', 'tx-2000');
select test_reset() as _ \gset
update sendoffs set plan = 'plus' where slug = 'ana-g';
update sendoffs set state = 'open' where slug = 'jo-moves';

select test_as('dddddddd-0000-0000-0000-000000000004') as _ \gset
do $$ begin
  assert (select theme_id from sendoff_reveal('jo-moves', current_setting('test.key3'))) = 'darkroom', 'a bought look reaches the recipient';
  assert (select theme_id from sendoff_open('jo-moves', current_setting('test.key3'))) = 'darkroom', 'and the opened view carries it too';
  assert (select theme_id from sendoff_reveal('ana-g', current_setting('test.key4'))) = 'gold_leaf', 'Plus covers every paid look';
end $$;

-- A linked Apple Music song reaches the recipient only with Plus; the organizer always keeps it
select test_as('aaaaaaaa-0000-0000-0000-000000000001') as _ \gset
update sendoffs set apple_music_id = '1440818839', apple_music_title = 'Here Comes the Sun', apple_music_artist = 'The Beatles'
 where slug = 'ana-g';
do $$ begin
  begin
    update sendoffs set apple_music_id = 'https://music.apple.com/x', apple_music_title = 'x' where slug = 'ana-g';
    raise exception 'a non-catalog song id was accepted';
  exception when check_violation then null;
  end;
  assert (select apple_music_title from sendoffs where slug = 'mr-patel') = 'Here Comes the Sun', 'the organizer keeps the song they linked';
end $$;
select test_as('dddddddd-0000-0000-0000-000000000004') as _ \gset
do $$ begin
  assert (select apple_music_id from sendoff_reveal('mr-patel', current_setting('test.key2'))) is null, 'without Plus the recipient gets the stock track';
  assert (select apple_music_id from sendoff_reveal('ana-g', current_setting('test.key4'))) = '1440818839', 'with Plus the recipient gets the song';
  assert (select apple_music_artist from sendoff_reveal('ana-g', current_setting('test.key4'))) = 'The Beatles';
end $$;

-- An opened Sendoff stays as the recipient saw it; the plan can still rise
select test_as('aaaaaaaa-0000-0000-0000-000000000001') as _ \gset
do $$ begin
  begin
    update sendoffs set recipient_name = 'Someone else' where slug = 'maria-r';
    raise exception 'an opened Sendoff was edited';
  exception when others then
    assert sqlerrm like '%sendoff_opened%', 'edit after open is refused, got: ' || sqlerrm;
  end;
  begin
    update sendoffs set state = 'collecting' where slug = 'maria-r';
    raise exception 'an opened Sendoff was reopened';
  exception when others then
    assert sqlerrm like '%sendoff_opened%', 'reopening is refused, got: ' || sqlerrm;
  end;
  update sendoffs set from_line = 'The class of 2026', cover_message = null, contributor_goal = 30 where slug = 'ana-g';
  assert (select from_line from sendoffs where slug = 'ana-g') = 'The class of 2026', 'an unopened Sendoff can be edited';
end $$;
select test_reset() as _ \gset
update sendoffs set plan = 'plus', contributor_limit = 100000 where slug = 'mr-patel';
do $$ begin
  assert (select plan from sendoffs where slug = 'mr-patel') = 'plus', 'Plus can still be added after it opens';
  assert (select count(*) from sendoff_open('maria-r', current_setting('test.key'))) = 1, 'opening an open Sendoff again still works';
end $$;

-- Deleting: only the organizer, and the credit comes back unless it opened
select test_as('bbbbbbbb-0000-0000-0000-000000000002') as _ \gset
do $$ begin
  begin
    perform delete_sendoff((select id from sendoff_public('jo-moves', current_setting('test.token3'))));
    raise exception 'someone other than the organizer deleted a Sendoff';
  exception when others then
    assert sqlerrm like '%not_organizer%', 'only the organizer deletes, got: ' || sqlerrm;
  end;
end $$;
select test_reset() as _ \gset
set local role anon;
do $$ begin
  begin
    perform delete_sendoff(gen_random_uuid());
    raise exception 'anon can call delete_sendoff';
  exception when insufficient_privilege then null;
  end;
end $$;
reset role;

select test_as('aaaaaaaa-0000-0000-0000-000000000001') as _ \gset
insert into sendoffs (slug, organizer_id, occasion, recipient_name, state)
values ('oops-typo', 'aaaaaaaa-0000-0000-0000-000000000001', 'farewell', 'Mraia', 'collecting');
insert into contributions (sendoff_id, author_id, author_name, body)
select id, 'aaaaaaaa-0000-0000-0000-000000000001', 'Dan', 'First one in.' from sendoffs where slug = 'oops-typo';
insert into entitlements (user_id, product_id, source, external_id)
values ('aaaaaaaa-0000-0000-0000-000000000001', 'sendoff.single', 'storekit', 'tx-3000');
do $$
declare e uuid; sid uuid; maria uuid; plus uuid;
begin
  select id into e from entitlements where external_id = 'tx-3000';
  select id into sid from sendoffs where slug = 'oops-typo';
  perform redeem_entitlement(e, sid);
  assert (select consumed_by from entitlements where id = e) = sid;
  assert delete_sendoff(sid) = 1, 'a Sendoff deleted before it opens gives its credit back, entries or not';
  assert not exists (select 1 from sendoffs where id = sid), 'and is gone';
  assert (select consumed_by from entitlements where id = e) is null, 'the credit can be spent again';

  select id into maria from sendoffs where slug = 'maria-r';
  select id into plus from entitlements where external_id = 'tx-1000';
  assert delete_sendoff(maria) = 0, 'an opened Sendoff with entries keeps its credit spent';
  assert not exists (select 1 from sendoffs where id = maria), 'and is gone';
  assert (select consumed_by from entitlements where id = plus) = maria, 'the spent credit still names it';
end $$;
select test_reset() as _ \gset
do $$ begin
  assert not exists (select 1 from contributions c where not exists (select 1 from sendoffs s where s.id = c.sendoff_id)),
    'entries go with their Sendoff';
end $$;

rollback;

drop function test_as(uuid);
drop function test_reset();
\echo rules_test: all assertions passed
