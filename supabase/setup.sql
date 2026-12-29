-- Pixel Market: the whole server side, as one script.
--
-- Paste all of this into Supabase > SQL Editor and press Run. It is safe to
-- run again later: accounts, money and companies are kept.
--
-- Everything lives in a private schema that the internet can't reach. The one
-- way in is public.pixel_market(), which checks who is asking every time.
-- Money is whole cents. Shares are whole ten-thousandths ("units").
-- Times are milliseconds.

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;
create schema if not exists market;
revoke all on schema market from public;

-- ---------- tables ----------

create table if not exists market.settings (key text primary key, value text not null);
create table if not exists market.version (n bigint not null);
insert into market.version select 1 where not exists (select 1 from market.version);

create table if not exists market.users (
  id bigint generated always as identity primary key,
  email text not null unique check (email = lower(email)),
  username text not null,
  pass text not null,
  cash bigint not null default 0 check (cash >= 0),
  is_admin boolean not null default false,
  frozen boolean not null default false,
  seen_message bigint not null default 0,
  admin_seen_message bigint not null default 0,
  created_at bigint not null
);
create unique index if not exists users_name on market.users (lower(username));
create unique index if not exists one_owner on market.users (is_admin) where is_admin;

create table if not exists market.sessions (
  token_hash text primary key,
  user_id bigint not null references market.users(id),
  expires bigint not null
);
create index if not exists sessions_user on market.sessions (user_id);

create table if not exists market.companies (
  id bigint generated always as identity primary key,
  ticker text not null,
  name text not null,
  kind text not null check (kind in ('stock', 'bond', 'index')),
  about text not null,
  founder text not null,
  start_price bigint not null,
  supply bigint not null default 0 check (supply >= 0),
  pot bigint not null default 0 check (pot >= 0),
  status text not null default 'open' check (status in ('open', 'broke', 'closed')),
  next_payout bigint,
  created_at bigint not null
);
create unique index if not exists live_ticker on market.companies (ticker) where status <> 'closed';

create table if not exists market.holdings (
  user_id bigint not null references market.users(id),
  company_id bigint not null references market.companies(id),
  units bigint not null check (units >= 0),
  invested bigint not null check (invested >= 0),
  fresh bigint not null default 0 check (fresh >= 0), -- invested since the last payout
  primary key (user_id, company_id)
);
create index if not exists holdings_company on market.holdings (company_id);

create table if not exists market.prices (
  id bigint generated always as identity primary key,
  company_id bigint not null references market.companies(id),
  at bigint not null,
  price double precision not null
);
create index if not exists prices_company on market.prices (company_id, id);

create table if not exists market.transfers (
  id bigint generated always as identity primary key,
  from_id bigint not null references market.users(id),
  to_id bigint not null references market.users(id),
  amount bigint not null check (amount > 0),
  reason text not null,
  status text not null default 'pending' check (status in ('pending', 'approved', 'disapproved')),
  owed bigint not null default 0 check (owed >= 0), -- still to be returned after a disapproval
  created_at bigint not null
);
create index if not exists transfers_from on market.transfers (from_id, id);
create index if not exists transfers_to on market.transfers (to_id, id);

create table if not exists market.messages (
  id bigint generated always as identity primary key,
  thread bigint not null references market.users(id),
  from_admin boolean not null,
  body text not null,
  at bigint not null
);
create index if not exists messages_thread on market.messages (thread, id);

create table if not exists market.ledger (
  id bigint generated always as identity primary key,
  user_id bigint not null references market.users(id),
  at bigint not null,
  amount bigint not null,
  note text not null
);
create index if not exists ledger_user on market.ledger (user_id, id);

create table if not exists market.hits (key text primary key, n int not null, until bigint not null);

-- The secret that turns an account into the owner's. Made once, then kept.
insert into market.settings
  values ('owner_code', encode(extensions.gen_random_bytes(12), 'hex')), ('join_code', '')
  on conflict do nothing;

-- ---------- small helpers ----------

create or replace function market.now_ms() returns bigint language sql volatile set search_path = '' as
$$ select floor(extract(epoch from clock_timestamp()) * 1000)::bigint $$;

/* Stops with a message the player will see. `status` works like a web status code. */
create or replace function market.need(ok boolean, message text, status text default '400')
returns void language plpgsql set search_path = '' as $$
begin
  if ok is not true then raise exception '%', message using errcode = 'PM' || status; end if;
end $$;

create or replace function market.clean(value text, label text, low int, high int)
returns text language plpgsql set search_path = '' as $$
declare s text := btrim(coalesce(value, ''), E' \t\r\n');
begin
  perform market.need(length(s) >= low, case when low = 1 then label || ' can''t be empty.'
    else label || ' needs at least ' || low || ' characters.' end);
  perform market.need(length(s) <= high, label || ' can be at most ' || high || ' characters.');
  return s;
end $$;

/* Reads a whole number, or null if it is anything else. */
create or replace function market.whole(body jsonb, field text)
returns bigint language sql immutable set search_path = '' as $$
  select case when jsonb_typeof(body -> field) = 'number' and (body ->> field) ~ '^-?[0-9]{1,15}$'
    then (body ->> field)::bigint end
$$;

create or replace function market.cents(body jsonb, field text, label text)
returns bigint language plpgsql set search_path = '' as $$
declare n bigint := market.whole(body, field);
begin
  perform market.need(n >= 100, label || ' must be at least $1.');
  return n;
end $$;

create or replace function market.sha(value text) returns text language sql immutable set search_path = '' as
$$ select encode(sha256(convert_to(value, 'UTF8')), 'hex') $$;

/* bcrypt ignores everything past 72 bytes, so long passwords are shortened by a hash first. */
create or replace function market.hash_password(password text) returns text language sql volatile set search_path = '' as
$$ select extensions.crypt(market.sha(password), extensions.gen_salt('bf', 10)) $$;

create or replace function market.new_password(password text) returns text language plpgsql set search_path = '' as $$
begin
  perform market.need(length(password) >= 8, 'The password needs at least 8 characters.');
  perform market.need(length(password) <= 200, 'That password is too long.');
  return market.hash_password(password);
end $$;

create or replace function market.start_session(who bigint) returns jsonb language plpgsql set search_path = '' as $$
declare token text := encode(extensions.gen_random_bytes(32), 'hex');
begin
  delete from market.sessions where expires < market.now_ms();
  insert into market.sessions values (market.sha(token), who, market.now_ms() + 30 * 86400000::bigint);
  return jsonb_build_object('token', token);
end $$;

/* Counts one try, and says whether it is still within the limit. */
create or replace function market.within_limit(what text, most int, window_ms bigint)
returns boolean language plpgsql set search_path = '' as $$
declare t bigint := market.now_ms(); count int;
begin
  delete from market.hits h where h.until < t;
  insert into market.hits as h values (what, 1, t + window_ms)
    on conflict (key) do update set n = h.n + 1 returning h.n into count;
  return count <= most;
end $$;

/* One change to the market at a time, so two trades can't trip over each other. */
create or replace function market.lock() returns void language sql set search_path = '' as
$$ select pg_advisory_xact_lock(7245501) $$;
create or replace function market.changed() returns void language sql set search_path = '' as
$$ update market.version set n = n + 1 where n is not null $$;

-- ---------- price maths (docs/curve.js must match) ----------

create or replace function market.every_ms(kind text) returns bigint language sql immutable set search_path = '' as
$$ select case kind when 'stock' then 4 * 3600000 when 'bond' then 3 * 3600000 end::bigint $$;

create or replace function market.slope(c market.companies) returns double precision language sql immutable set search_path = '' as $$
  select 1.5::double precision * c.start_price * c.start_price
    / case c.kind when 'stock' then 500000 when 'bond' then 2000000 else 1500000 end
$$;

create or replace function market.curve(c market.companies, s double precision) returns double precision
language sql immutable set search_path = '' as
$$ select c.start_price * s + (market.slope(c) * s * s) / 2 $$;

create or replace function market.fullness(c market.companies) returns double precision language sql immutable set search_path = '' as $$
  select case when c.supply = 0 then 1 else c.pot / market.curve(c, c.supply / 10000::double precision) end
$$;

create or replace function market.spot(c market.companies) returns double precision language sql immutable set search_path = '' as $$
  select case when c.status <> 'open' then 0
    else market.fullness(c) * (c.start_price + market.slope(c) * (c.supply / 10000::double precision)) end
$$;

create or replace function market.units_for(c market.companies, amount bigint) returns bigint language plpgsql immutable set search_path = '' as $$
declare
  f double precision := market.fullness(c);
  s double precision := c.supply / 10000::double precision;
  m double precision := market.slope(c);
  target double precision;
  p double precision := c.start_price;
begin
  if not f > 0 then return 0; end if;
  target := market.curve(c, s) + amount / f;
  return greatest(0, floor(((-p + sqrt(p * p + 2 * m * target)) / m - s) * 10000));
end $$;

create or replace function market.cash_for(c market.companies, units bigint) returns bigint language plpgsql immutable set search_path = '' as $$
declare whole double precision; rest double precision;
begin
  if c.status <> 'open' or units <= 0 or c.supply <= 0 then return 0; end if;
  if units >= c.supply then return c.pot; end if;
  whole := market.curve(c, c.supply / 10000::double precision);
  rest := market.curve(c, (c.supply - units) / 10000::double precision);
  return floor((c.pot * (whole - rest)) / whole);
end $$;

-- ---------- moving money ----------

create or replace function market.username_of(who bigint) returns text language sql stable set search_path = '' as
$$ select username from market.users where id = who $$;

create or replace function market.move(who bigint, amount bigint, note text) returns void language plpgsql set search_path = '' as $$
begin
  if amount = 0 then return; end if;
  update market.users set cash = cash + amount where id = who;
  insert into market.ledger (user_id, at, amount, note) values (who, market.now_ms(), amount, note);
  if amount > 0 then perform market.settle_debts(who); end if;
end $$;

/* A disapproved transfer whose money was already spent is repaid from whatever comes in next. */
create or replace function market.settle_debts(who bigint) returns void language plpgsql set search_path = '' as $$
declare debt bigint; t market.transfers; pay bigint;
begin
  for debt in select id from market.transfers where to_id = who and owed > 0 order by id loop
    -- Read again each time: paying one person can come back round to this account.
    select * into t from market.transfers where id = debt;
    select least(cash, t.owed) into pay from market.users where id = who;
    continue when pay <= 0;
    update market.transfers set owed = owed - pay where id = debt;
    perform market.move(who, -pay, 'Returned to ' || market.username_of(t.from_id) || ' (transfer disapproved)');
    perform market.move(t.from_id, pay, 'Back from ' || market.username_of(who) || ' (transfer disapproved)');
  end loop;
end $$;

create or replace function market.record_price(company bigint) returns void language sql set search_path = '' as $$
  insert into market.prices (company_id, at, price)
    select c.id, market.now_ms(), market.spot(c) from market.companies c where c.id = company
$$;

create or replace function market.live_company(company bigint) returns market.companies language plpgsql stable set search_path = '' as $$
declare c market.companies;
begin
  select * into c from market.companies where id = company and status <> 'closed';
  perform market.need(c.id is not null, 'That company is not on the market.', '404');
  return c;
end $$;

-- ---------- payouts ----------

create or replace function market.pay_once(c market.companies) returns void language plpgsql set search_path = '' as $$
declare total bigint; broke boolean; paid bigint; spare bigint := 0; h record;
begin
  select coalesce(sum((invested - fresh) * 5 / 100), 0) into total from market.holdings where company_id = c.id;
  broke := total > 0 and total >= c.pot;
  paid := least(total, c.pot);
  if broke then
    -- The last of the cash is shared out fairly, then the company is finished.
    select c.pot - sum(div(c.pot::numeric * ((invested - fresh) * 5 / 100), total)) into spare
      from market.holdings where company_id = c.id;
  end if;
  update market.companies set pot = pot - paid,
    status = case when broke then 'broke' else 'open' end,
    next_payout = case when broke then null else c.next_payout + market.every_ms(c.kind) end
    where id = c.id;
  for h in select user_id, (invested - fresh) * 5 / 100 as due from market.holdings
      where company_id = c.id and (invested - fresh) * 5 / 100 > 0 order by invested desc, user_id loop
    if broke then
      perform market.move(h.user_id, div(c.pot::numeric * h.due, total)::bigint + case when spare > 0 then 1 else 0 end, c.ticker || ' payout');
      spare := spare - 1;
    else
      perform market.move(h.user_id, h.due, c.ticker || ' payout');
    end if;
  end loop;
  update market.holdings set fresh = 0 where company_id = c.id;
  if paid > 0 then perform market.record_price(c.id); end if;
end $$;

/* Pays anything due, including rounds from while nobody was visiting. Every request runs this first. */
create or replace function market.tick() returns void language plpgsql set search_path = '' as $$
declare c market.companies;
begin
  if not exists (select 1 from market.companies where status = 'open' and next_payout <= market.now_ms()) then return; end if;
  perform market.lock();
  loop
    select * into c from market.companies where status = 'open' and next_payout <= market.now_ms() order by next_payout, id limit 1;
    exit when not found;
    perform market.pay_once(c);
  end loop;
  perform market.changed();
end $$;

-- ---------- trading ----------

create or replace function market.buy(who bigint, body jsonb) returns jsonb language plpgsql set search_path = '' as $$
declare amount bigint := market.cents(body, 'amount', 'Amount'); c market.companies; got bigint; first boolean;
begin
  c := market.live_company(market.whole(body, 'company'));
  perform market.need(c.status = 'open', c.ticker || ' is broke, so nobody can buy it.');
  perform market.need((select cash from market.users where id = who) >= amount, 'You don''t have enough cash.');
  got := market.units_for(c, amount);
  perform market.need(got >= 100, 'That is too little to buy 0.01 of a share.');
  perform market.need(c.supply + got < 100000000000000, 'This company has too many shares out already.');
  first := c.supply = 0;
  update market.companies set supply = supply + got, pot = pot + amount,
    next_payout = case when first then market.now_ms() + market.every_ms(kind) else next_payout end
    where id = c.id;
  insert into market.holdings as h values (who, c.id, got, amount, case when first then 0 else amount end)
    on conflict (user_id, company_id) do update
    set units = h.units + excluded.units, invested = h.invested + excluded.invested, fresh = h.fresh + excluded.fresh;
  perform market.move(who, -amount, 'Bought ' || c.ticker);
  perform market.record_price(c.id);
  return jsonb_build_object('units', got);
end $$;

create or replace function market.sell(who bigint, body jsonb) returns jsonb language plpgsql set search_path = '' as $$
declare n bigint := market.whole(body, 'units'); c market.companies; h market.holdings; got bigint; keep bigint;
begin
  perform market.need(n > 0, 'Enter how many shares to sell.');
  c := market.live_company(market.whole(body, 'company'));
  perform market.need(c.status = 'open', c.ticker || ' is broke, so its shares can''t be sold.');
  select * into h from market.holdings where user_id = who and company_id = c.id;
  perform market.need(h.units >= n, 'You don''t have that many shares.');
  if h.units - n < 100 then n := h.units; end if; -- never leave less than 0.01 of a share behind
  got := market.cash_for(c, n);
  perform market.need(got > 0, 'Those shares are worth less than a cent.');
  update market.companies set supply = supply - n, pot = pot - got,
    next_payout = case when c.supply = n then null else next_payout end where id = c.id;
  if n = h.units then
    delete from market.holdings where user_id = who and company_id = c.id;
  else
    keep := div(h.invested::numeric * (h.units - n), h.units);
    update market.holdings set units = units - n, invested = keep, fresh = greatest(0, h.fresh - (h.invested - keep))
      where user_id = who and company_id = c.id;
  end if;
  perform market.move(who, got, 'Sold ' || c.ticker);
  perform market.record_price(c.id);
  return jsonb_build_object('units', n, 'cash', got);
end $$;

-- ---------- sending money ----------

create or replace function market.send(who bigint, body jsonb) returns void language plpgsql set search_path = '' as $$
declare amount bigint := market.cents(body, 'amount', 'Amount');
  why text := market.clean(body ->> 'reason', 'The reason', 3, 300); target market.users; me market.users;
begin
  select * into target from market.users where lower(username) = lower(btrim(body ->> 'to'));
  perform market.need(target.id is not null and not target.frozen, 'No player has that name.', '404');
  perform market.need(target.id <> who, 'You can''t send money to yourself.');
  select * into me from market.users where id = who;
  perform market.need(me.cash >= amount, 'You don''t have enough cash.');
  insert into market.transfers (from_id, to_id, amount, reason, created_at) values (who, target.id, amount, why, market.now_ms());
  perform market.move(who, -amount, 'Sent to ' || target.username);
  perform market.move(target.id, amount, 'From ' || me.username);
end $$;

create or replace function market.decide(body jsonb) returns jsonb language plpgsql set search_path = '' as $$
declare t market.transfers;
begin
  select * into t from market.transfers where id = market.whole(body, 'id');
  perform market.need(t.id is not null, 'That transfer does not exist.', '404');
  perform market.need(t.status = 'pending', 'You already decided on that transfer.');
  if body -> 'approve' = 'true' then
    update market.transfers set status = 'approved' where id = t.id;
  elsif body -> 'approve' = 'false' then
    update market.transfers set status = 'disapproved', owed = amount where id = t.id;
    perform market.settle_debts(t.to_id);
  else
    perform market.need(false, 'Approve or disapprove?');
  end if;
  return (select jsonb_build_object('owed', owed) from market.transfers where id = t.id);
end $$;

-- ---------- accounts ----------

create or replace function market.signup(body jsonb) returns jsonb language plpgsql set search_path = '' as $$
declare
  mail text := lower(btrim(coalesce(body ->> 'email', '')));
  name text := btrim(coalesce(body ->> 'username', ''));
  code text := btrim(coalesce(body ->> 'code', ''));
  is_owner boolean := market.sha(code) = (select market.sha(value) from market.settings where key = 'owner_code');
  gate text; hashed text; found_user market.users; new_id bigint;
begin
  perform market.need(length(mail) <= 254 and mail ~ '^[^\s@]+@[^\s@]+\.[^\s@]+$', 'That email doesn''t look right.');
  perform market.need(name ~ '^[A-Za-z0-9_]{3,16}$', 'Player names are 3 to 16 letters, numbers or _.');
  hashed := market.new_password(body ->> 'password');
  perform market.lock();
  select * into found_user from market.users where email = mail;
  if is_owner then
    perform market.need(not exists (select 1 from market.users where is_admin and email <> mail),
      'The owner code was already used with a different email.', '403');
    -- The owner has nobody to reset their password, so the owner code does it.
    if found_user.id is not null then
      update market.users set pass = hashed, is_admin = true, frozen = false where id = found_user.id;
      delete from market.sessions where user_id = found_user.id;
      return market.start_session(found_user.id);
    end if;
  else
    select value into gate from market.settings where key = 'join_code';
    perform market.need(gate <> '' or code = '', 'That code isn''t right. Leave the box empty if you weren''t given one.', '403');
    perform market.need(gate = '' or market.sha(gate) = market.sha(code), 'You need the right join code. Ask the owner for it.', '403');
  end if;
  perform market.need(found_user.id is null, 'That email already has an account. Log in instead.');
  perform market.need(not exists (select 1 from market.users where lower(username) = lower(name)), 'That player name is taken.');
  insert into market.users (email, username, pass, is_admin, created_at)
    values (mail, name, hashed, is_owner, market.now_ms()) returning id into new_id;
  -- The only place in the whole program where money is created: $1,000.
  perform market.move(new_id, 100000, 'Joining money');
  perform market.changed();
  return market.start_session(new_id);
end $$;

create or replace function market.login(body jsonb) returns jsonb language plpgsql set search_path = '' as $$
declare u market.users; ok boolean;
begin
  select * into u from market.users where email = lower(btrim(coalesce(body ->> 'email', '')));
  -- Do the same slow work when there is no such account, so timing gives nothing away.
  ok := extensions.crypt(market.sha(coalesce(body ->> 'password', '')),
    coalesce(u.pass, '$2a$10$abcdefghijklmnopqrstuuOaBcDeFgHiJkLmNoPqRsTuVwXyZ0123')) = u.pass;
  perform market.need(ok, 'Wrong email or password.', '401');
  perform market.need(not u.frozen, 'This account is frozen. Ask the owner about it.', '403');
  return market.start_session(u.id);
end $$;

create or replace function market.set_password(who bigint, hashed text) returns void language plpgsql set search_path = '' as $$
begin
  update market.users set pass = hashed where id = who;
  delete from market.sessions where user_id = who;
end $$;

-- ---------- running the market (owner only; checked in market.handle) ----------

create or replace function market.add_company(body jsonb) returns jsonb language plpgsql set search_path = '' as $$
declare new_id bigint; price bigint := market.cents(body, 'startPrice', 'The starting price');
  sign text := upper(btrim(coalesce(body ->> 'ticker', '')));
begin
  perform market.need(sign ~ '^[A-Z]{1,5}$', 'The ticker must be 1 to 5 letters.');
  perform market.need(body ->> 'kind' in ('stock', 'bond', 'index'), 'Pick stock, bond or index fund.');
  perform market.need(price <= 100000, 'The starting price can be at most $1,000.');
  perform market.need(not exists (select 1 from market.companies where ticker = sign and status <> 'closed'), 'That ticker is already used.');
  insert into market.companies (ticker, name, kind, about, founder, start_price, created_at) values (sign,
    market.clean(body ->> 'name', 'The name', 2, 40), body ->> 'kind',
    market.clean(body ->> 'about', 'The description', 0, 300),
    market.clean(body ->> 'founder', 'The founder', 0, 40), price, market.now_ms()) returning id into new_id;
  perform market.record_price(new_id);
  return jsonb_build_object('id', new_id);
end $$;

create or replace function market.edit_company(body jsonb) returns void language plpgsql set search_path = '' as $$
declare c market.companies := market.live_company(market.whole(body, 'id'));
begin
  update market.companies set name = market.clean(body ->> 'name', 'The name', 2, 40),
    about = market.clean(body ->> 'about', 'The description', 0, 300),
    founder = market.clean(body ->> 'founder', 'The founder', 0, 40) where id = c.id;
end $$;

/* Takes a company off the market and shares its cash out by shares owned. */
create or replace function market.close_company(body jsonb) returns void language plpgsql set search_path = '' as $$
declare c market.companies := market.live_company(market.whole(body, 'id')); h record; spare bigint;
begin
  select c.pot - coalesce(sum(div(c.pot::numeric * units, c.supply)), 0) into spare from market.holdings where company_id = c.id;
  update market.companies set pot = 0, supply = 0, status = 'closed', next_payout = null where id = c.id;
  for h in delete from market.holdings where company_id = c.id returning user_id, units loop
    perform market.move(h.user_id, div(c.pot::numeric * h.units, c.supply)::bigint + case when spare > 0 then 1 else 0 end, c.ticker || ' closed');
    spare := spare - 1;
  end loop;
end $$;

create or replace function market.set_frozen(body jsonb) returns void language plpgsql set search_path = '' as $$
declare u market.users; stop boolean := coalesce(body -> 'frozen' = 'true', false);
begin
  select * into u from market.users where id = market.whole(body, 'user');
  perform market.need(u.id is not null, 'No such player.', '404');
  perform market.need(not u.is_admin, 'You can''t freeze your own account.');
  update market.users set frozen = stop where id = u.id;
  if stop then delete from market.sessions where user_id = u.id; end if;
end $$;

create or replace function market.reset_password(body jsonb) returns jsonb language plpgsql set search_path = '' as $$
declare u market.users; fresh text := encode(extensions.gen_random_bytes(5), 'hex');
begin
  select * into u from market.users where id = market.whole(body, 'user');
  perform market.need(u.id is not null and not u.is_admin, 'Pick another player.', '404');
  perform market.set_password(u.id, market.hash_password(fresh));
  return jsonb_build_object('password', fresh);
end $$;

-- ---------- chat ----------

create or replace function market.post(chat bigint, by_owner boolean, words text) returns void language plpgsql set search_path = '' as $$
begin
  perform market.need(exists (select 1 from market.users where id = chat), 'No such player.', '404');
  insert into market.messages (thread, from_admin, body, at) values (chat, by_owner, market.clean(words, 'Your message', 1, 1000), market.now_ms());
end $$;

create or replace function market.read_thread(chat bigint, by_owner boolean) returns jsonb language plpgsql set search_path = '' as $$
declare newest bigint;
begin
  select max(id) into newest from market.messages where thread = chat;
  if by_owner then
    update market.users set admin_seen_message = newest where id = chat and admin_seen_message < newest;
  else
    update market.users set seen_message = newest where id = chat and seen_message < newest;
  end if;
  return (select coalesce(jsonb_agg(to_jsonb(m) order by m.id), '[]') from
    (select id, from_admin, body, at from market.messages where thread = chat order by id desc limit 200) m);
end $$;

-- ---------- what each person may see ----------

create or replace function market.audit() returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('cash', cash, 'pots', pots, 'joined', joined, 'ok', cash + pots = joined) from (select
    (select coalesce(sum(cash), 0) from market.users) as cash,
    (select coalesce(sum(pot), 0) from market.companies) as pots,
    (select count(*) * 100000 from market.users) as joined) a
$$;

create or replace function market.admin_state() returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'audit', market.audit(),
    'joinCode', (select value from market.settings where key = 'join_code'),
    'users', (select jsonb_agg(to_jsonb(x) order by x.id) from (
      select u.id, u.email, u.username, u.cash, u.is_admin, u.frozen, u.created_at,
        (select count(*) from market.messages m where m.thread = u.id and not m.from_admin and m.id > u.admin_seen_message) as unread,
        (select coalesce(max(m.id), 0) from market.messages m where m.thread = u.id) as last_message
      from market.users u) x),
    'transfers', (select coalesce(jsonb_agg(to_jsonb(x) order by (x.status = 'pending') desc, x.id desc), '[]') from (
      select t.id, t.amount, t.reason, t.status, t.owed, t.created_at,
        market.username_of(t.from_id) as from_name, market.username_of(t.to_id) as to_name
      from market.transfers t order by (t.status = 'pending') desc, t.id desc limit 200) x))
$$;

create or replace function market.state_for(me market.users, seen bigint) returns jsonb language plpgsql set search_path = '' as $$
declare v bigint; out jsonb;
begin
  -- Read the version first: if something changes meanwhile, the next look picks it up.
  select n into v from market.version;
  if seen = v then return jsonb_build_object('now', market.now_ms(), 'same', true); end if;
  select jsonb_build_object(
    'now', market.now_ms(),
    'version', v,
    'me', jsonb_build_object('id', me.id, 'username', me.username, 'email', me.email, 'isAdmin', me.is_admin,
      'cash', (select cash from market.users where id = me.id)),
    'companies', (select coalesce(jsonb_agg(to_jsonb(c) || jsonb_build_object(
        'price', market.spot(c),
        'history', (select coalesce(jsonb_agg(jsonb_build_array(p.at, round(p.price::numeric, 2)) order by p.id), '[]')
          from (select * from market.prices where company_id = c.id order by id desc limit 80) p)
      ) order by c.id), '[]') from market.companies c where c.status <> 'closed'),
    'holdings', (select coalesce(jsonb_agg(jsonb_build_object('company_id', h.company_id, 'units', h.units,
        'invested', h.invested, 'fresh', h.fresh, 'worth', market.cash_for(c, h.units)) order by h.company_id), '[]')
      from market.holdings h join market.companies c on c.id = h.company_id where h.user_id = me.id),
    'owed', (select coalesce(sum(owed), 0) from market.transfers where to_id = me.id),
    'transfers', (select coalesce(jsonb_agg(to_jsonb(x) order by x.id desc), '[]') from (
      select t.id, t.amount, t.reason, t.status, t.owed, t.created_at, t.from_id = me.id as sent,
        market.username_of(t.from_id) as from_name, market.username_of(t.to_id) as to_name
      from market.transfers t where t.from_id = me.id or t.to_id = me.id order by t.id desc limit 50) x),
    'ledger', (select coalesce(jsonb_agg(to_jsonb(x) order by x.id desc), '[]') from (
      select id, at, amount, note from market.ledger where user_id = me.id order by id desc limit 50) x),
    'players', (select coalesce(jsonb_agg(username order by lower(username)), '[]') from market.users where not frozen and id <> me.id),
    'unread', (select count(*) from market.messages where thread = me.id and from_admin and id > me.seen_message)
  ) into out;
  if me.is_admin then out := out || jsonb_build_object('admin', market.admin_state()); end if;
  return out;
end $$;

-- ---------- the way in ----------

create or replace function market.handle(action text, body jsonb, token text) returns jsonb language plpgsql set search_path = '' as $$
declare me market.users; out jsonb := '{}';
begin
  if action = 'signup' then return market.signup(body); end if;
  if action = 'login' then return market.login(body); end if;

  select u.* into me from market.sessions s join market.users u on u.id = s.user_id
    where s.token_hash = market.sha(coalesce(token, '')) and s.expires > market.now_ms() and not u.frozen;
  perform market.need(me.id is not null, 'Please log in.', '401');
  perform market.need(action not like 'admin/%' or me.is_admin, 'Only the owner can do that.', '403');
  perform market.tick();

  -- These change nothing that other people can see.
  case action
    when 'state' then return market.state_for(me, market.whole(body, 'seen'));
    when 'chat' then return market.read_thread(me.id, false);
    when 'admin/thread' then return market.read_thread(market.whole(body, 'user'), true);
    when 'logout' then
      delete from market.sessions where token_hash = market.sha(token);
      return out;
    when 'password' then
      perform market.need(extensions.crypt(market.sha(coalesce(body ->> 'current', '')), me.pass) = me.pass, 'Your current password is wrong.', '403');
      perform market.set_password(me.id, market.new_password(body ->> 'password'));
      return market.start_session(me.id);
    when 'admin/reset' then return market.reset_password(body);
    else null;
  end case;

  perform market.lock();
  case action
    when 'buy' then out := market.buy(me.id, body);
    when 'sell' then out := market.sell(me.id, body);
    when 'send' then perform market.send(me.id, body);
    when 'chat/send' then perform market.post(me.id, false, body ->> 'text');
    when 'admin/reply' then perform market.post(market.whole(body, 'user'), true, body ->> 'text');
    when 'admin/decide' then out := market.decide(body);
    when 'admin/add' then out := market.add_company(body);
    when 'admin/edit' then perform market.edit_company(body);
    when 'admin/close' then perform market.close_company(body);
    when 'admin/freeze' then perform market.set_frozen(body);
    when 'admin/joincode' then
      update market.settings set value = left(btrim(coalesce(body ->> 'code', '')), 40) where key = 'join_code';
    else perform market.need(false, 'Not found.', '404');
  end case;
  perform market.changed();
  return out;
end $$;

create or replace function public.pixel_market(action text, body jsonb default '{}', token text default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  headers jsonb := coalesce(nullif(current_setting('request.headers', true), ''), '{}')::jsonb;
  ip text := coalesce(headers ->> 'cf-connecting-ip', btrim(split_part(headers ->> 'x-forwarded-for', ',', 1)), 'unknown');
  mail text; ok boolean := true;
begin
  if jsonb_typeof(body) is distinct from 'object' or length(body::text) > 20000 then
    return jsonb_build_object('error', 'Bad request.', 'status', 400);
  end if;
  -- Counted out here so a failed try still counts.
  if action = 'signup' then
    ok := market.within_limit('signup:' || ip, 60, 3600000); -- a whole school can share one address
  elsif action = 'login' then
    mail := left(lower(btrim(coalesce(body ->> 'email', ''))), 254);
    ok := market.within_limit('login:' || ip || ':' || mail, 10, 900000) and market.within_limit('login:' || mail, 100, 900000);
  elsif action in ('chat/send', 'password') then
    ok := market.within_limit(action || ':' || market.sha(coalesce(token, '')), 20, 60000);
  end if;
  if not ok then
    return jsonb_build_object('error', 'Too many tries. Wait a few minutes and try again.', 'status', 429);
  end if;
  begin
    return market.handle(action, body, token);
  exception when others then
    if sqlstate like 'PM%' then return jsonb_build_object('error', sqlerrm, 'status', substr(sqlstate, 3)::int); end if;
    raise warning 'pixel_market % failed: % %', action, sqlstate, sqlerrm;
    return jsonb_build_object('error', 'Something broke on the server. Try again.', 'status', 500);
  end;
end $$;

revoke all on all tables in schema market from public, anon, authenticated;
revoke all on all functions in schema market from public, anon, authenticated;
revoke all on function public.pixel_market(text, jsonb, text) from public;
grant usage on schema public to anon;
grant execute on function public.pixel_market(text, jsonb, text) to anon;
notify pgrst, 'reload schema';

-- Your secret owner code. Copy it from the results, and don't share it.
select value as owner_code from market.settings where key = 'owner_code';
