-- =====================================================================
-- Grid Wars: database schema + all game logic.
-- Paste this whole file into Supabase > SQL Editor and click Run.
-- Every action is checked on the server, so players can't cheat by
-- editing requests in the browser.
-- =====================================================================

-- ---------- tables ----------------------------------------------------
create table if not exists game (
  id        int primary key default 1 check (id = 1),
  status    text not null default 'lobby' check (status in ('lobby','active','ended')),
  size      int  not null default 15,
  start_ap  int  not null default 2,
  day       int  not null default 0,
  last_tick date,   -- (old, unused)
  winner    uuid
);
insert into game (id) values (1) on conflict do nothing;

create table if not exists players (
  id         uuid primary key references auth.users on delete cascade,
  name       text not null unique check (char_length(name) between 1 and 24),
  icon       text not null check (char_length(icon) < 30000), -- emoji or small data: image
  x int, y int,
  hp         int not null default 3,
  ap         int not null default 0,
  range      int not null default 2,
  alive      boolean not null default true,
  killed_by  uuid references players(id),
  is_admin   boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists votes (
  day    int  not null,
  voter  uuid not null references players(id) on delete cascade,
  target uuid not null references players(id) on delete cascade,
  primary key (day, voter)
);

create table if not exists events (
  id         bigserial primary key,
  ts         timestamptz not null default now(),
  kind       text not null,
  msg        text not null,
  visible_to uuid            -- null = everyone sees it
);

-- columns added after the first version (safe to re-run)
alter table game    add column if not exists test   boolean not null default false;
alter table game    add column if not exists max_range int not null default 4;
alter table game    add column if not exists last_slot timestamp;
alter table game    add column if not exists allow_late boolean not null default false;  -- sign-ups mid-game  -- last payout time paid (NY time)
alter table game drop constraint if exists game_status_check;
alter table game add constraint game_status_check check (status in ('lobby','pregame','active','ended'));
alter table players add column if not exists is_bot boolean not null default false;
alter table players add column if not exists signup_name text;  -- exact name they registered with
-- players from before this column existed: use their login (lowercase, no spaces)
update players p set signup_name = split_part(u.email, '@', 1)
  from auth.users u where u.id = p.id and p.signup_name is null;
update players set signup_name = name where signup_name is null;  -- bots
alter table players drop constraint if exists players_id_fkey;  -- test bots have no login

-- ---------- privacy ---------------------------------------------------
-- Nobody can read or write tables directly except their own player row.
alter table game    enable row level security;
alter table players enable row level security;
alter table votes   enable row level security;
alter table events  enable row level security;

drop policy if exists game_read on game;
create policy game_read on game for select to authenticated using (true);
drop policy if exists me_read on players;
create policy me_read on players for select to authenticated using (id = auth.uid());
drop policy if exists my_votes on votes;
create policy my_votes on votes for select to authenticated using (voter = auth.uid());
drop policy if exists events_read on events;
create policy events_read on events for select to authenticated
  using (visible_to is null or visible_to = auth.uid());

revoke all on game, players, votes, events from anon, authenticated;
grant select on game, players, votes, events to authenticated;

-- Public view of the board: everything except AP.
create or replace view public_players as
  select id, name, icon, x, y, hp, case when is_bot then range end as range,
         alive, killed_by, is_admin, is_bot from players;
revoke all on public_players from anon;
grant select on public_players to authenticated;

-- ---------- helpers ---------------------------------------------------
-- Range shape: a (2r+1) square, plus a "+" that reaches one tile further.
-- range 2 = 5x5 square + the middle tiles of the 7x7 edge.
create or replace function in_range(x1 int, y1 int, x2 int, y2 int, r int)
returns boolean language sql immutable as $$
  select greatest(abs(x1-x2), abs(y1-y2)) <= r
      or ((x1 = x2 or y1 = y2) and abs(x1-x2) + abs(y1-y2) <= r + 1)
$$;

create or replace function _log(k text, m text, who uuid default null)
returns void language sql security definer set search_path = public as $$
  insert into events(kind, msg, visible_to) values (k, m, who);
$$;

create or replace function _uid()
returns uuid language plpgsql security definer set search_path = public as $$
declare b uuid := nullif(current_setting('app.act_as', true), '')::uuid;
begin
  if b is not null
     and coalesce((select is_admin from players where id = auth.uid()), false)
     and exists (select 1 from players where id = b and is_bot) then
    return b;
  end if;
  return auth.uid();
end $$;

-- Locks the game (so actions happen one at a time) and returns the caller.
create or replace function _me(need_alive boolean default true)
returns players language plpgsql security definer set search_path = public as $$
declare g game; p players;
begin
  select * into g from game where id = 1 for update;
  if g.status <> 'active' then raise exception 'The game is not running'; end if;
  select * into p from players where id = _uid() for update;
  if not found then raise exception 'You are not registered'; end if;
  if need_alive and not p.alive then raise exception 'You are dead'; end if;
  return p;
end $$;

create or replace function _target(t uuid)
returns players language plpgsql security definer set search_path = public as $$
declare p players;
begin
  select * into p from players where id = t for update;
  if not found then raise exception 'No such player'; end if;
  return p;
end $$;

create or replace function _random_free_tile(out fx int, out fy int)
language plpgsql security definer set search_path = public as $$
declare sz int;
begin
  select size into sz from game where id = 1;
  select gx, gy into fx, fy
  from generate_series(0, sz-1) gx cross join generate_series(0, sz-1) gy
  where not exists (select 1 from players where alive and x = gx and y = gy)
  order by random() limit 1;
  if fx is null then raise exception 'Board is full'; end if;
end $$;

-- Spawn tiles: not the outer edge, and not the 3x3 area just inside each corner.
create or replace function _spawnable(x int, y int, sz int)
returns boolean language sql immutable as $$
  select x between 1 and sz - 2 and y between 1 and sz - 2
     and not ((x <= 3 or x >= sz - 4) and (y <= 3 or y >= sz - 4))
$$;

-- A random spawn tile for a late joiner: 3+ tiles from everyone (counting diagonals, so no "#_#"),
-- and not a 3rd player in any row or column. Never on the edge or in a corner.
-- If the board is too crowded for that, it uses the best tile it can find.
create or replace function _spread_tile(out fx int, out fy int)
language plpgsql security definer set search_path = public as $$
declare sz int;
begin
  select size into sz from game where id = 1;
  with free as (
    select gx, gy from generate_series(1, sz-2) gx cross join generate_series(1, sz-2) gy
    where _spawnable(gx, gy, sz) and not exists (select 1 from players where alive and x = gx and y = gy)
      and (select count(*) from players where alive and x = gx) < 2
      and (select count(*) from players where alive and y = gy) < 2
  ), scored as (
    select gx, gy, coalesce((select min(greatest(abs(gx - x), abs(gy - y)))
                             from players where alive and x is not null), 99) d
    from free
  )
  select gx, gy into fx, fy from scored
  where d >= (select least(3, max(d)) from scored)
  order by random() limit 1;
  if fx is null then select * into fx, fy from _random_free_tile(); end if;  -- board too crowded
end $$;

create or replace function _check_win()
returns void language plpgsql security definer set search_path = public as $$
declare w players;
begin
  if (select count(*) from players where alive) = 1 then
    select * into w from players where alive;
    update game set status = 'ended', winner = w.id where id = 1;
    perform _log('win', format('🏆 %s is the last player standing and wins!', w.name));
  end if;
end $$;

-- ---------- registration ---------------------------------------------
create or replace function register(p_name text, p_icon text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Log in first'; end if;
  if not exists (select 1 from game where id = 1
                 and (status in ('lobby', 'pregame') or (status = 'active' and allow_late))) then
    raise exception 'Registration is closed right now. Ask the admin to turn on late joins.';
  end if;
  insert into players(id, name, icon, signup_name) values (auth.uid(), trim(p_name), p_icon, trim(p_name))
  on conflict (id) do update set name = excluded.name, icon = excluded.icon;
  -- joining after positions are revealed: drop them on a free tile right away
  if (select status from game where id = 1) = 'pregame' then
    update players set (x, y) = (select fx, fy from _spread_tile()) where id = auth.uid() and x is null;
    perform _log('join', format('%s joined the game', trim(p_name)));
  elsif (select status from game where id = 1) = 'active' then
    -- late join into a running game: fresh stats, placed by the spawn rules
    update players set (x, y) = (select fx, fy from _spread_tile()) where id = auth.uid() and x is null;
    update players set hp = 3, ap = (select start_ap from game where id = 1), range = 2,
                       alive = true, killed_by = null where id = auth.uid();
    perform _log('join', format('🚪 %s joined mid-game!', trim(p_name)));
  else
    perform _log('join', format('%s joined the game', trim(p_name)));
  end if;
end $$;

-- ---------- actions ---------------------------------------------------
create or replace function act_move(dir text)
returns void language plpgsql security definer set search_path = public as $$
declare p players; nx int; ny int; sz int;
begin
  p := _me();
  if dir not in ('up','down','left','right') then raise exception 'Bad direction'; end if;
  if p.ap < 1 then raise exception 'Not enough AP'; end if;
  select size into sz from game where id = 1;
  nx := p.x + case dir when 'left' then -1 when 'right' then 1 else 0 end;
  ny := p.y + case dir when 'up'   then -1 when 'down'  then 1 else 0 end;
  if nx < 0 or ny < 0 or nx >= sz or ny >= sz then raise exception 'That is the edge of the map'; end if;
  if exists (select 1 from players where alive and x = nx and y = ny) then
    raise exception 'That tile is occupied';
  end if;
  update players set x = nx, y = ny, ap = ap - 1 where id = p.id;
end $$;

create or replace function act_attack(t uuid)
returns void language plpgsql security definer set search_path = public as $$
declare p players; v players;
begin
  p := _me(); v := _target(t);
  if v.id = p.id then raise exception 'You cannot attack yourself'; end if;
  if not v.alive then raise exception 'That player is already dead'; end if;
  if p.ap < 1 then raise exception 'Not enough AP'; end if;
  if not in_range(p.x, p.y, v.x, v.y, p.range) then raise exception 'Target is out of range'; end if;
  update players set ap = ap - 1 where id = p.id;
  update players set hp = hp - 1 where id = v.id;
  perform _log('attack', format('You hit %s (%s HP left)', v.name, v.hp - 1), p.id);
  if v.hp - 1 <= 0 then
    update players set alive = false, hp = 0, killed_by = p.id where id = v.id;
    update players set ap = ap + 1 where id = p.id;   -- kill bounty
    perform _log('bounty', format('🎯 Kill bounty: +1 AP for eliminating %s', v.name), p.id);
    perform _log('death', format('💀 %s was eliminated by %s', v.name, p.name));
    perform _log('dead', format('☠️ You were eliminated by %s. You are now on the jury and can vote each day.', p.name), v.id);
    perform _check_win();
  else
    perform _log('hit', format('You were hit! %s HP left', v.hp - 1), v.id);
  end if;
end $$;

create or replace function act_give(t uuid, amount int default 1)
returns void language plpgsql security definer set search_path = public as $$
declare p players; v players;
begin
  p := _me(); v := _target(t);
  if v.id = p.id then raise exception 'You cannot give AP to yourself'; end if;
  if not v.alive then raise exception 'That player is dead'; end if;
  if amount < 1 then raise exception 'Amount must be at least 1'; end if;
  if p.ap < amount then raise exception 'Not enough AP'; end if;
  if not in_range(p.x, p.y, v.x, v.y, p.range) then raise exception 'Target is out of range'; end if;
  update players set ap = ap - amount where id = p.id;
  update players set ap = ap + amount where id = v.id;
  perform _log('give', format('You gave %s AP to %s', amount, v.name), p.id);
  perform _log('give', format('%s gave you %s AP', p.name, amount), v.id);
end $$;

-- Heal: 2 AP gives another living player in your range +1 HP (max 3). Only the two of you are told.
create or replace function act_heal(t uuid)
returns void language plpgsql security definer set search_path = public as $$
declare p players; v players;
begin
  p := _me(); v := _target(t);
  if v.id = p.id then raise exception 'You can only heal other players'; end if;
  if not v.alive then raise exception 'That player is dead (revive them instead)'; end if;
  if v.hp >= 3 then raise exception '% is already at full health', v.name; end if;
  if p.ap < 2 then raise exception 'Healing costs 2 AP'; end if;
  if not in_range(p.x, p.y, v.x, v.y, p.range) then raise exception 'Target is out of range'; end if;
  update players set ap = ap - 2 where id = p.id;
  update players set hp = hp + 1 where id = v.id;
  perform _log('heal', format('💚 You healed %s (%s HP now)', v.name, v.hp + 1), p.id);
  perform _log('healed', format('💚 %s healed you! You have %s HP', p.name, v.hp + 1), v.id);
end $$;

create or replace function act_upgrade()
returns void language plpgsql security definer set search_path = public as $$
declare p players;
begin
  p := _me();
  if p.ap < 2 then raise exception 'Upgrading range costs 2 AP'; end if;
  if p.range >= (select max_range from game where id = 1) then raise exception 'You are already at max range'; end if;
  update players set ap = ap - 2, range = range + 1 where id = p.id;
  perform _log('upgrade', format('You upgraded your range to %s', p.range + 1), p.id);  -- private
end $$;

-- Revive: 8 AP, reviver must be in range of the dead player's last tile.
-- Comes back with 1 HP, 0 AP, same range, on an empty tile next to the reviver.
create or replace function act_revive(t uuid)
returns void language plpgsql security definer set search_path = public as $$
declare p players; v players; nx int; ny int; sz int;
begin
  p := _me(); v := _target(t);
  if v.alive then raise exception 'That player is alive'; end if;
  if p.ap < 8 then raise exception 'Reviving costs 8 AP'; end if;
  if not in_range(p.x, p.y, v.x, v.y, p.range) then
    raise exception 'You must be in range of where they died';
  end if;
  select size into sz from game where id = 1;
  select gx, gy into nx, ny
  from (values (-1,-1),(0,-1),(1,-1),(-1,0),(1,0),(-1,1),(0,1),(1,1)) d(dx,dy),
       lateral (select p.x + d.dx gx, p.y + d.dy gy) c
  where gx between 0 and sz-1 and gy between 0 and sz-1
    and not exists (select 1 from players where alive and x = gx and y = gy)
  order by random() limit 1;
  if nx is null then select fx, fy into nx, ny from _random_free_tile(); end if;
  update players set ap = ap - 8 where id = p.id;
  update players set alive = true, hp = 1, ap = 0, killed_by = null, x = nx, y = ny where id = v.id;
  perform _log('revive', format('✨ %s revived %s', p.name, v.name));
  perform _log('revived', format('✨ %s brought you back with 1 HP!', p.name), v.id);
end $$;

-- Jury: dead players vote for one living player per day (can change until 4 PM).
create or replace function jury_vote(t uuid)
returns void language plpgsql security definer set search_path = public as $$
declare p players; v players; d int;
begin
  p := _me(false);
  if p.alive then raise exception 'Only eliminated players are on the jury'; end if;
  v := _target(t);
  if not v.alive then raise exception 'You can only vote for living players'; end if;
  select day into d from game where id = 1;
  insert into votes(day, voter, target) values (d, p.id, v.id)
  on conflict (day, voter) do update set target = excluded.target;
end $$;

-- ---------- daily tick (4 PM Eastern) --------------------------------
-- Payout time (New York time): 16:00 Monday-Friday = +1 AP and the jury vote closes.
-- No payouts on Saturday or Sunday. (The 07:25 morning payout was removed.)
-- Most recent weekday payout time at or before t.
create or replace function _last_slot(t timestamp)
returns timestamp language sql immutable as $$
  select max(x) from (
    select (t::date - i) + tm as x
    from generate_series(0, 3) i, unnest(array[time '16:00']) tm
  ) s
  where x <= t and extract(isodow from x) < 6
$$;

create or replace function daily_tick(force boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare g game; et timestamp := now() at time zone 'America/New_York';
        slot timestamp := _last_slot(et); evening boolean; jurors int; need int; r record;
        winners text[] := '{}';
begin
  select * into g from game where id = 1 for update;
  if g.status <> 'active' then return; end if;
  if not force then
    if g.last_slot is null then   -- first run after upgrading: just remember where we are
      update game set last_slot = slot where id = 1; return;
    end if;
    if slot <= g.last_slot then return; end if;   -- already paid this one
  end if;
  evening := force or slot::time = '16:00';

  update players set ap = ap + 1 where alive;
  if evening then
    select count(*) into jurors from players where not alive and x is not null;
    -- based on votes actually cast: if only 1 vote was cast, that pick wins; otherwise 2+ votes needed
    need := case when (select count(*) from votes v join players pl on pl.id = v.target
                       where v.day = g.day and pl.alive) < 2 then 1 else 2 end;
    for r in
      select v.target, pl.name from votes v join players pl on pl.id = v.target
      where v.day = g.day and pl.alive
      group by v.target, pl.name having count(*) >= need
    loop
      update players set ap = ap + 1 where id = r.target;
      perform _log('jury', format('⚖️ The jury awarded %s an extra AP', r.name));
      winners := winners || r.name;
    end loop;
    -- announce the result in the Everyone chat
    if jurors > 0 then
      insert into messages(chat_id, sender, body)
      select id, null, case when cardinality(winners) > 0
        then format('⚖️ Jury result: %s got +1 AP', array_to_string(winners, ', '))
        else '⚖️ Jury result: nobody got enough votes today' end
      from chats where kind = 'all';
    end if;
    update game set day = day + 1 where id = 1;
    perform _log('tick', format('☀️ 4 PM, Day %s: everyone alive got +1 AP', g.day + 1));
  else
    perform _log('tick', '🌅 7:25 AM: everyone alive got +1 AP');
  end if;
  if not force then update game set last_slot = slot where id = 1; end if;
end $$;

-- ---------- admin -----------------------------------------------------
create or replace function _admin()
returns void language plpgsql security definer set search_path = public as $$
begin
  if not coalesce((select is_admin from players where id = auth.uid()), false) then
    raise exception 'Admins only';
  end if;
end $$;

-- Put every player on a random free tile.
-- Who started near whom (within 4 tiles) on the last roll, so the next roll can avoid repeats.
create table if not exists spawn_near (
  a uuid not null references players(id) on delete cascade,
  b uuid not null references players(id) on delete cascade,
  primary key (a, b)
);
alter table spawn_near enable row level security;   -- server-only, nobody reads it directly
revoke all on spawn_near from anon, authenticated;

-- Place everyone fairly. Makes 300 random layouts that follow the spawn rules
-- (3+ tiles apart so no "#_#", max 2 players per row/column, no 4 players forming a
-- rectangle, not on the edge). Players lining up in a row/column is discouraged so it looks random. and keeps the most balanced one: where every
-- player's nearest neighbour is about as far away, and everyone has about the
-- same number of players within striking distance (4 tiles), with nobody squeezed in close,
-- and players spread over the whole map (no big empty areas). Nobody spawns in a corner,
-- and nobody is boxed in (players within 3 tiles on 3 or 4 of their sides).
create or replace function _place_all()
returns void language plpgsql security definer set search_path = public as $$
declare n int; sz int; t int; i int; j int; k int; cx int; cy int; ok boolean;
        xs int[]; ys int[]; bxs int[]; bys int[];
        d float; nn float; s_nn float; s_nn2 float; cnt int; s_c float; s_c2 float;
        score float; best float := 'infinity'; r record; fx int; fy int; mn float;
        gx int; gy int; gap float; worst_gap float; sides int; boxed int; lined int;
begin
  select count(*) into n from players;
  select size into sz from game where id = 1;
  if n = 0 then return; end if;

  t := 0;
  loop
    t := t + 1;
    -- 300 layouts, or up to 1500 if we still haven't found one with nobody boxed in
    exit when (t > 300 and best < 100) or t > 1500;
    xs := '{}'; ys := '{}';
    for i in 1..n loop
      ok := false;
      for k in 1..300 loop
        cx := 1 + floor(random() * (sz - 2))::int;
        cy := 1 + floor(random() * (sz - 2))::int;
        ok := _spawnable(cx, cy, sz);
        for j in 1..i-1 loop
          if greatest(abs(xs[j] - cx), abs(ys[j] - cy)) < 3 then ok := false; exit; end if;
        end loop;
        -- no 3rd player in the same row or column
        if ok and ((select count(*) from unnest(xs) v where v = cx) >= 2
                or (select count(*) from unnest(ys) v where v = cy) >= 2) then ok := false; end if;
        -- no rectangles: someone in my row (a) + someone in my column (b) + someone at their corner
        if ok then
          for j in 1..i-1 loop
            continue when ys[j] <> cy;
            for k in 1..i-1 loop
              continue when xs[k] <> cx;
              for l in 1..i-1 loop
                if xs[l] = xs[j] and ys[l] = ys[k] then ok := false; end if;
              end loop;
            end loop;
          end loop;
        end if;
        exit when ok;
      end loop;
      exit when not ok;
      xs := xs || cx; ys := ys || cy;
    end loop;
    continue when coalesce(array_length(xs, 1), 0) < n;

    -- how uneven is it? (spread of nearest-neighbour distance + spread of nearby-enemy count)
    s_nn := 0; s_nn2 := 0; s_c := 0; s_c2 := 0; mn := 'infinity'; boxed := 0; lined := 0;
    for i in 1..n loop
      nn := 'infinity'; cnt := 0; sides := 0;
      for j in 1..n loop
        continue when i = j;
        if j > i and (xs[i] = xs[j] or ys[i] = ys[j]) then lined := lined + 1; end if;  -- lined up
        -- which sides (bit 1=E 2=W 4=S 8=N) have someone within 3 tiles?
        if greatest(abs(xs[j]-xs[i]), abs(ys[j]-ys[i])) <= 3 then
          if xs[j]-xs[i] >=  abs(ys[j]-ys[i]) then sides := sides | 1; end if;
          if xs[i]-xs[j] >=  abs(ys[j]-ys[i]) then sides := sides | 2; end if;
          if ys[j]-ys[i] >=  abs(xs[j]-xs[i]) then sides := sides | 4; end if;
          if ys[i]-ys[j] >=  abs(xs[j]-xs[i]) then sides := sides | 8; end if;
        end if;
        d := sqrt((xs[i]-xs[j])^2 + (ys[i]-ys[j])^2);
        if d < nn then nn := d; end if;
        if greatest(abs(xs[i]-xs[j]), abs(ys[i]-ys[j])) <= 4 then cnt := cnt + 1; end if;
      end loop;
      if n = 1 then nn := 0; end if;
      if nn < mn then mn := nn; end if;
      if (sides & 1) + (sides >> 1 & 1) + (sides >> 2 & 1) + (sides >> 3 & 1) >= 3 then boxed := boxed + 1; end if;
      s_nn := s_nn + nn; s_nn2 := s_nn2 + nn*nn; s_c := s_c + cnt; s_c2 := s_c2 + cnt*cnt;
    end loop;
    -- biggest empty area: the spot on the map that's farthest from every player
    worst_gap := 0;
    gx := 0;
    while gx <= sz - 1 loop
      gy := 0;
      while gy <= sz - 1 loop
        gap := 'infinity';
        for j in 1..n loop
          d := sqrt((xs[j]-gx)^2 + (ys[j]-gy)^2);
          if d < gap then gap := d; end if;
        end loop;
        if gap > worst_gap then worst_gap := gap; end if;
        gy := gy + 2;
      end loop;
      gx := gx + 2;
    end loop;

    -- lower is better: even gaps, even crowding, nobody squeezed in, and no big empty areas
    score := 100 * boxed + 0.4 * lined + 1.5 * worst_gap + sqrt(greatest(s_nn2/n - (s_nn/n)^2, 0)) + sqrt(greatest(s_c2/n - (s_c/n)^2, 0)) - 0.6 * mn;
    if score < best then best := score; bxs := xs; bys := ys; end if;
  end loop;

  update players set x = null, y = null, alive = false where true;  -- clear board
  if bxs is null then   -- couldn't fit everyone 2 apart: fall back to one-by-one
    for r in select id from players order by random() loop
      select * into fx, fy from _spread_tile();
      update players set x = fx, y = fy, alive = true, killed_by = null where id = r.id;
    end loop;
    return;
  end if;
  -- Who gets which spot: try 300 random shuffles and keep the one where the fewest
  -- pairs of players end up near each other (within 4 tiles) again, like last roll.
  declare ids uuid[]; best_ids uuid[]; prev text[]; rep_ int; best_rep int := 2147483647;
  begin
    select coalesce(array_agg(least(a, b)::text || greatest(a, b)::text), '{}') into prev from spawn_near;
    for t in 1..300 loop
      select array_agg(id order by random()) into ids from players;
      rep_ := 0;
      if array_length(prev, 1) > 0 then
        for i in 1..n loop
          for j in i+1..n loop
            if greatest(abs(bxs[i]-bxs[j]), abs(bys[i]-bys[j])) <= 4
               and least(ids[i], ids[j])::text || greatest(ids[i], ids[j])::text = any(prev) then
              rep_ := rep_ + 1;
            end if;
          end loop;
        end loop;
      end if;
      if rep_ < best_rep then best_rep := rep_; best_ids := ids; end if;
      exit when best_rep = 0;
    end loop;
    for i in 1..n loop
      update players set x = bxs[i], y = bys[i], alive = true, killed_by = null where id = best_ids[i];
    end loop;
    -- remember this roll's neighbours for next time
    delete from spawn_near where true;
    insert into spawn_near(a, b)
      select least(p.id, q.id), greatest(p.id, q.id) from players p join players q on p.id < q.id
      where greatest(abs(p.x - q.x), abs(p.y - q.y)) <= 4
      on conflict do nothing;
  end;
end $$;

-- Pre-game: show everyone's starting spot so people can plan alliances. No actions yet.
create or replace function admin_place()
returns void language plpgsql security definer set search_path = public as $$
begin
  perform _admin();
  if (select status from game where id = 1 for update) not in ('lobby', 'pregame') then
    raise exception 'The game is already running';
  end if;
  perform _place_all();
  update game set status = 'pregame', test = false where id = 1;
  perform _log('start', '📍 Starting positions are out! Make your alliances before the game starts.');
end $$;

drop function if exists admin_start();
create or replace function admin_start(p_test boolean default false)
returns void language plpgsql security definer set search_path = public as $$
declare r record; fx int; fy int; g game; et timestamp := now() at time zone 'America/New_York';
begin
  perform _admin();
  select * into g from game where id = 1 for update;
  if g.status = 'active' then raise exception 'Already running'; end if;
  -- keep the revealed pre-game spots (unless this is a test run)
  if g.status <> 'pregame' or p_test then perform _place_all(); end if;
  update players set hp = 3, ap = g.start_ap, range = 2, alive = true, killed_by = null where x is not null;
  delete from votes where true;
  if p_test then delete from events where true; end if;
  update game set status = 'active', day = 1, winner = null, test = p_test,
    -- if started before 4 PM, today's 4 PM payout still happens
    last_slot = _last_slot(et)   -- the next payout time pays out
  where id = 1;
  perform _log('start', case when p_test then '🧪 TEST RUN started. Nothing here counts.'
                                else '🚩 The game has started!' end);
end $$;

-- Test bots: fake players the admin can control.
create or replace function admin_add_bots(n int default 3)
returns void language plpgsql security definer set search_path = public as $$
declare i int; k int; fx int; fy int; st text;
begin
  perform _admin();
  select status into st from game where id = 1 for update;
  select count(*) into k from players where is_bot;
  for i in 1..least(n, 20) loop
    k := k + 1;
    if st = 'active' then select * into fx, fy from _random_free_tile(); else fx := null; fy := null; end if;
    insert into players(id, name, icon, is_bot, x, y, ap, alive, signup_name)
    values (gen_random_uuid(), 'Bot ' || k,
            (array['🤖','👾','🦾','🛸','🎃','👻'])[1 + k % 6], true, fx, fy,
            (select start_ap from game where id = 1), true, 'Bot ' || k);
  end loop;
  perform _log('admin', format('🤖 Admin added %s test bot(s)', n));
end $$;

-- Do an action as one of the bots.
create or replace function admin_act(bot uuid, action text, t uuid default null,
                                     dir text default null, amount int default 1)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform _admin();
  if not exists (select 1 from players where id = bot and is_bot) then raise exception 'Not a bot'; end if;
  perform set_config('app.act_as', bot::text, true);
  case action
    when 'move'    then perform act_move(dir);
    when 'attack'  then perform act_attack(t);
    when 'give'    then perform act_give(t, amount);
    when 'upgrade' then perform act_upgrade();
    when 'heal'    then perform act_heal(t);
    when 'revive'  then perform act_revive(t);
    when 'vote'    then perform jury_vote(t);
    else raise exception 'Unknown action';
  end case;
  perform set_config('app.act_as', '', true);
end $$;

-- End a test: remove bots, wipe the feed and votes, back to the lobby.
create or replace function admin_end_test()
returns void language plpgsql security definer set search_path = public as $$
begin
  perform _admin();
  if exists (select 1 from game where id = 1 and status = 'active' and not test) then
    raise exception 'A real game is running. This only ends test runs.';
  end if;
  update players set killed_by = null where true;
  delete from votes where true;
  delete from players where is_bot;
  delete from events where true;
  update players set x = null, y = null, hp = 3, ap = 0, range = 2, alive = true where true;
  update game set status = 'lobby', test = false, day = 0, winner = null where id = 1;
  perform _log('admin', '🧪 Test run over. Back to the lobby.');
end $$;

-- Remove a player completely: off the board, out of chats, and their login deleted.
create or replace function admin_remove(t uuid)
returns void language plpgsql security definer set search_path = public, auth as $$
declare v players;
begin
  perform _admin();
  if t = auth.uid() then raise exception 'You cannot remove yourself'; end if;
  select * into v from players where id = t for update;
  if not found then raise exception 'No such player'; end if;
  update players set killed_by = null where killed_by = t;
  update game set winner = null where winner = t;
  delete from players where id = t;
  delete from auth.users where id = t;
  perform _log('admin', format('🗑️ Admin removed %s from the game', v.name));
  if (select status from game where id = 1) = 'active' then perform _check_win(); end if;
end $$;

-- Change only the name shown in the game. Their login username stays the same.
drop function if exists admin_rename(uuid, text);
create or replace function admin_rename(t uuid, p_name text)
returns void language plpgsql security definer set search_path = public as $$
declare old text; nn text := trim(p_name);
begin
  perform _admin();
  select name into old from players where id = t for update;
  if old is null then raise exception 'No such player'; end if;
  if char_length(nn) not between 1 and 24 then raise exception 'Name must be 1-24 characters'; end if;
  if nn = old then return; end if;
  if exists (select 1 from players where lower(name) = lower(nn) and id <> t) then
    raise exception 'Someone already has that name';
  end if;
  update players set name = nn where id = t;
  perform _log('admin', format('✏️ %s is now called %s', old, nn));
end $$;

-- Put a player's display name back to the name they signed up with.
create or replace function admin_restore_name(t uuid)
returns void language plpgsql security definer set search_path = public as $$
declare old text; orig text;
begin
  perform _admin();
  select name, coalesce(signup_name, name) into old, orig from players where id = t for update;
  if old is null then raise exception 'No such player'; end if;
  if old = orig then raise exception '% already has their original name', old; end if;
  if exists (select 1 from players where lower(name) = lower(orig) and id <> t) then
    raise exception 'Someone else is using the name "%" right now. Rename them first.', orig;
  end if;
  update players set name = orig where id = t;
  perform _log('admin', format('↩️ %s is back to their original name: %s', old, orig));
end $$;

-- Turn late sign-ups (during a running game) on or off.
create or replace function admin_set_late(p_on boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform _admin();
  update game set allow_late = p_on where id = 1;
  perform _log('admin', case when p_on then '🚪 Late joins are open: new players can sign up mid-game'
                             else '🚪 Late joins are closed' end);
end $$;

create or replace function admin_tick()
returns void language plpgsql security definer set search_path = public as $$
begin perform _admin(); perform daily_tick(true); end $$;

create or replace function admin_reopen()   -- back to lobby (keeps accounts)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform _admin();
  update game set status = 'lobby', day = 0, winner = null where id = 1;
  perform _log('admin', 'Game reset to lobby by admin');
end $$;

create or replace function admin_set(t uuid, p_hp int default null, p_ap int default null,
  p_range int default null, p_x int default null, p_y int default null, p_alive boolean default null)
returns void language plpgsql security definer set search_path = public as $$
declare v players;
begin
  perform _admin(); v := _target(t);
  update players set hp = coalesce(p_hp, hp), ap = coalesce(p_ap, ap), range = coalesce(p_range, range),
    x = coalesce(p_x, x), y = coalesce(p_y, y), alive = coalesce(p_alive, alive) where id = t;
  -- public notice so edits are never secret; values only shown to that player
  perform _log('admin', format('🛠️ Admin edited %s', v.name));
  perform _log('admin', format('Admin set you to hp=%s ap=%s range=%s pos=(%s,%s) alive=%s',
    coalesce(p_hp, v.hp), coalesce(p_ap, v.ap), coalesce(p_range, v.range),
    coalesce(p_x, v.x), coalesce(p_y, v.y), coalesce(p_alive, v.alive)), t);
end $$;

-- Full stats incl. AP, admins only. Every use is announced to everyone.
create or replace function admin_list()
returns setof players language plpgsql security definer set search_path = public as $$
declare a text;
begin
  perform _admin();
  select name into a from players where id = auth.uid();
  perform _log('admin', format('👁️ Admin %s opened everyone''s stats (including AP)', a));
  return query select * from players order by name;
end $$;

-- ---------- jury status (public) -------------------------------------
-- How many jurors there are and how many have voted today. Not who for.
create or replace function jury_status(out jurors int, out voted int)
language plpgsql security definer set search_path = public as $$
begin
  select count(*) into jurors from players where not alive and x is not null;
  select count(*) into voted from votes v join game g on g.id = 1 and v.day = g.day;
end $$;

-- ---------- chats ----------------------------------------------------
-- 'all'   = everyone
-- 'jury'  = only eliminated players
-- 'group' = invite-only (alliances, real or fake)
create table if not exists chats (
  id         bigserial primary key,
  kind       text not null default 'group' check (kind in ('all','jury','group')),
  name       text not null check (char_length(name) between 1 and 40),
  created_by uuid references players(id) on delete set null,
  created_at timestamptz not null default now()
);
create table if not exists chat_members (
  chat_id   bigint not null references chats(id) on delete cascade,
  player_id uuid   not null references players(id) on delete cascade,
  primary key (chat_id, player_id)
);
create table if not exists messages (
  id      bigserial primary key,
  chat_id bigint not null references chats(id) on delete cascade,
  sender  uuid references players(id) on delete set null,
  body    text not null check (char_length(body) between 1 and 500),
  ts      timestamptz not null default now()
);
create index if not exists messages_chat on messages(chat_id, id);
insert into chats(kind, name) select 'all', '📢 Everyone' where not exists (select 1 from chats where kind = 'all');
insert into chats(kind, name) select 'jury', '⚖️ Jury' where not exists (select 1 from chats where kind = 'jury');

create or replace function can_see_chat(c bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from chats where id = c and (
       kind = 'all'
    or (kind = 'jury'  and exists (select 1 from players where id = auth.uid() and not alive and x is not null))
    or (kind = 'group' and exists (select 1 from chat_members where chat_id = c and player_id = auth.uid()))))
$$;

alter table chats        enable row level security;
alter table chat_members enable row level security;
alter table messages     enable row level security;
revoke all on chats, chat_members, messages from anon, authenticated;
grant select on chats, chat_members, messages to authenticated;
drop policy if exists chats_read on chats;
create policy chats_read on chats for select to authenticated using (can_see_chat(id));
drop policy if exists members_read on chat_members;
create policy members_read on chat_members for select to authenticated using (can_see_chat(chat_id));
drop policy if exists messages_read on messages;
create policy messages_read on messages for select to authenticated using (can_see_chat(chat_id));

create or replace function chat_create(p_name text, p_members uuid[])
returns bigint language plpgsql security definer set search_path = public as $$
declare c bigint;
begin
  if not exists (select 1 from players where id = auth.uid()) then raise exception 'You are not registered'; end if;
  insert into chats(kind, name, created_by) values ('group', trim(p_name), auth.uid()) returning id into c;
  insert into chat_members(chat_id, player_id)
    select c, id from players where id = auth.uid() or id = any(p_members)
  on conflict do nothing;
  return c;
end $$;

create or replace function chat_add(c bigint, p uuid)
returns void language plpgsql security definer set search_path = public as $$
declare who text; whom text;
begin
  if not exists (select 1 from chat_members m join chats ch on ch.id = m.chat_id
                 where m.chat_id = c and m.player_id = auth.uid() and ch.kind = 'group') then
    raise exception 'You are not in that group';
  end if;
  select name into whom from players where id = p;
  if whom is null then raise exception 'No such player'; end if;
  insert into chat_members(chat_id, player_id) values (c, p) on conflict do nothing;
  select name into who from players where id = auth.uid();
  insert into messages(chat_id, sender, body) values (c, null, format('%s added %s', who, whom));
end $$;

create or replace function chat_leave(c bigint)
returns void language plpgsql security definer set search_path = public as $$
declare who text;
begin
  select name into who from players where id = auth.uid();
  delete from chat_members where chat_id = c and player_id = auth.uid();
  if not found then raise exception 'You are not in that group'; end if;
  insert into messages(chat_id, sender, body) values (c, null, format('%s left the group', who));
  delete from chats where id = c and kind = 'group' and not exists (select 1 from chat_members where chat_id = c);
end $$;

create or replace function chat_send(c bigint, p_body text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not can_see_chat(c) then raise exception 'You are not in that chat'; end if;
  if trim(p_body) = '' then return; end if;
  insert into messages(chat_id, sender, body) values (c, auth.uid(), left(trim(p_body), 500));
end $$;

-- Chats you can see, with member names and newest message id (for unread dots).
create or replace function my_chats()
returns table(id bigint, kind text, name text, members text, last_id bigint)
language sql stable security definer set search_path = public as $$
  select c.id, c.kind, c.name,
         (select string_agg(p.name, ', ' order by p.name) from chat_members m join players p on p.id = m.player_id where m.chat_id = c.id),
         (select max(ms.id) from messages ms where ms.chat_id = c.id)
  from chats c where can_see_chat(c.id)
  order by case c.kind when 'all' then 0 when 'jury' then 1 else 2 end, c.id
$$;

-- ---------- permissions ----------------------------------------------
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function register(text,text), act_move(text), act_attack(uuid), act_give(uuid,int),
  act_upgrade(), act_revive(uuid), act_heal(uuid), jury_vote(uuid), admin_start(boolean), admin_tick(), admin_reopen(),
  admin_add_bots(int), admin_act(uuid,text,uuid,text,int), admin_end_test(),
  jury_status(), chat_create(text,uuid[]), chat_add(bigint,uuid), chat_leave(bigint),
  chat_send(bigint,text), my_chats(), can_see_chat(bigint), admin_remove(uuid), admin_place(), admin_rename(uuid,text), admin_restore_name(uuid), admin_set_late(boolean),
  admin_set(uuid,int,int,int,int,int,boolean), admin_list(), in_range(int,int,int,int,int)
  to authenticated;

-- ---------- scheduler: checks hourly, pays out once after 4 PM ET ----
create extension if not exists pg_cron;
select cron.unschedule('daily-tick') where exists (select 1 from cron.job where jobname = 'daily-tick');
select cron.schedule('daily-tick', '*/5 * * * *', 'select public.daily_tick(false)');  -- checks every 5 min

-- tell the API to pick up new/changed functions right away
notify pgrst, 'reload schema';
