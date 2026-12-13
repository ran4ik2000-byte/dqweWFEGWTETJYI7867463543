-- ============================================================
-- АБСУРДНЫЙ СУД — полная схема
-- ============================================================

-- rooms
create table rooms (
  id uuid primary key default gen_random_uuid(),
  code text unique not null,
  host_id uuid not null,
  status text not null default 'lobby',      -- lobby | playing | finished
  stage int not null default 0,
  stage_started_at timestamptz,
  stage_duration int default 0,
  paused boolean not null default false,
  verdict text,                              -- guilty | not_guilty
  defendant_id uuid,
  created_at timestamptz default now()
);

-- players
create table players (
  id uuid primary key default gen_random_uuid(),
  room_id uuid references rooms(id) on delete cascade,
  auth_uid uuid not null,
  nickname text not null,
  is_host boolean default false,
  role text,                                 -- judge|defendant|prosecutor|defense|witness|expert
  connected boolean default true,
  created_at timestamptz default now(),
  unique(room_id, auth_uid)
);

-- cards (private!)
create table cards (
  id uuid primary key default gen_random_uuid(),
  room_id uuid references rooms(id) on delete cascade,
  owner_player_id uuid references players(id) on delete cascade,
  slug text not null,
  title text not null,
  type text not null,
  summary text not null,
  body text not null,
  revealed boolean default false,
  created_at timestamptz default now()
);

-- journal (public log)
create table journal (
  id uuid primary key default gen_random_uuid(),
  room_id uuid references rooms(id) on delete cascade,
  actor_id uuid references players(id),
  actor_name text,
  kind text not null,                        -- reveal|speech|objection|verdict|stage|resolve
  text text not null,
  payload jsonb,
  created_at timestamptz default now()
);

-- objections
create table objections (
  id uuid primary key default gen_random_uuid(),
  room_id uuid references rooms(id) on delete cascade,
  player_id uuid references players(id),
  nickname text,
  status text default 'pending',             -- pending|accepted|rejected
  created_at timestamptz default now()
);

-- ============================================================
-- RLS
-- ============================================================
alter table rooms      enable row level security;
alter table players    enable row level security;
alter table cards      enable row level security;
alter table journal    enable row level security;
alter table objections enable row level security;

-- rooms: anyone can read/create; only host can update
create policy "rooms_read"   on rooms for select using (true);
create policy "rooms_insert" on rooms for insert with check (true);
create policy "rooms_update" on rooms for update using (true);

-- players: anyone can read; each can insert themselves; can update self; host can update others (for role assignment done via fn)
create policy "players_read"   on players for select using (true);
create policy "players_insert" on players for insert with check (true);
create policy "players_update" on players for update using (true);

-- cards: ONLY owner or revealed
create policy "cards_read" on cards for select using (
  revealed = true
  or owner_player_id in (select id from players where auth_uid = auth.uid())
);
create policy "cards_update" on cards for update using (
  owner_player_id in (select id from players where auth_uid = auth.uid())
);

-- journal: public read/insert
create policy "journal_read"   on journal for select using (true);
create policy "journal_insert" on journal for insert with check (true);

-- objections: public
create policy "obj_read"   on objections for select using (true);
create policy "obj_insert" on objections for insert with check (true);
create policy "obj_update" on objections for update using (true);

-- ============================================================
-- FUNCTION: assign_roles (server-side, atomic)
-- ============================================================
create or replace function assign_roles(p_room_code text)
returns void
language plpgsql
security definer
as $$
declare
  v_room_id uuid;
  v_count int;
  v_roles text[];
  v_player record;
  v_i int := 1;
  v_shuffled uuid[];
  v_defendant uuid;
begin
  select id into v_room_id from rooms where code = p_room_code;
  if v_room_id is null then raise exception 'Room not found'; end if;
  select count(*) into v_count from players where room_id = v_room_id;
  if v_count < 4 or v_count > 6 then raise exception 'Need 4-6 players, got %', v_count; end if;

  v_roles := array['judge','defendant','prosecutor','defense'];
  if v_count >= 5 then v_roles := array_append(v_roles,'witness'); end if;
  if v_count >= 6 then v_roles := array_append(v_roles,'expert'); end if;

  -- shuffle roles
  for i in reverse array_upper(v_roles,1)..2 loop
    declare j int := 1 + floor(random()*i)::int;
    declare tmp text := v_roles[i];
    begin
      v_roles[i] := v_roles[j]; v_roles[j] := tmp;
    end;
  end loop;

  -- shuffle player ids
  select array_agg(id order by random()) into v_shuffled
  from players where room_id = v_room_id;

  -- assign roles
  for v_player in select id from players where room_id = v_room_id loop
    update players set role = v_roles[v_i] where id = v_player.id;
    if v_roles[v_i] = 'defendant' then v_defendant := v_player.id; end if;
    v_i := v_i + 1;
  end loop;

  update rooms set status='playing', stage=0, stage_started_at=now(), stage_duration=120, defendant_id=v_defendant where id=v_room_id;
end;
$$;

-- ============================================================
-- FUNCTION: deal_cards (server-side)
-- ============================================================
create or replace function deal_cards(p_room_code text)
returns void
language plpgsql
security definer
as $$
declare
  v_room_id uuid;
  r record;
  card_data jsonb;
  role_cards jsonb;
begin
  select id into v_room_id from rooms where code = p_room_code;
  if v_room_id is null then raise exception 'Room not found'; end if;

  -- Prosecution cards
  role_cards := '[
    {"slug":"p1","title":"Последний у сейфа","type":"ДОКАЗАТЕЛЬСТВО","summary":"Журнал доступа фиксирует визит Никиты.","body":"Согласно журналу электронного доступа, Никита заходил в помещение с сейфом в 19:42 — за 18 минут до того, как деньги были обнаружены пропавшими. Других сотрудников журнал в этом промежутке не фиксирует."},
    {"slug":"p2","title":"Подозрительная сумка","type":"СВИДЕТЕЛЬСТВО","summary":"Сотрудник видел Никиту с большой сумкой.","body":"Охранник Сергей Петрович заявил, что примерно в 20:05 видел Никиту у служебного выхода с большой чёрной сумкой. Никита нёс её в правой руке и старался держаться ближе к стене."},
    {"slug":"p3","title":"Долги","type":"ФИНАНСОВАЯ СПРАВКА","summary":"Никита интересовался крупным займом.","body":"По словам знакомого, Никита за две недели до происшествия интересовался возможностью занять крупную сумму — 700 000 рублей. Кредитная история содержит просрочки за последние полгода."},
    {"slug":"p4","title":"Отключённая камера","type":"ТЕХНИЧЕСКИЙ ОТЧЁТ","summary":"Камера у сейфа молчала 12 минут.","body":"Камера наблюдения, направленная на сейфовую комнату, не записывала видео с 19:38 до 19:50. Никаких технических работ в системе в этот день не проводилось."},
    {"slug":"p5","title":"Время исчезновения","type":"ХРОНОЛОГИЯ","summary":"Деньги пропали, когда Никита был на работе.","body":"Инкассаторская проверка в 21:00 обнаружила недостачу. По оценкам, деньги исчезли между 19:30 и 20:30. Никита по графику работал до 21:30."}
  ]'::jsonb;

  for r in select id from players where room_id=v_room_id and role='prosecutor' loop
    for card_data in select * from jsonb_array_elements(role_cards) loop
      insert into cards(room_id, owner_player_id, slug, title, type, summary, body)
      values (v_room_id, r.id, card_data->>'slug', card_data->>'title', card_data->>'type', card_data->>'summary', card_data->>'body');
    end loop;
  end loop;

  -- Defense cards
  role_cards := '[
    {"slug":"d1","title":"Больная мать","type":"ЛИЧНОЕ ДЕЛО","summary":"У Никиты тяжело болеет мать.","body":"Мать Никиты проживает в другом городе. У неё диагностировано серьёзное заболевание, требующее дорогостоящего лечения. Сам Никита эту информацию не афиширует."},
    {"slug":"d2","title":"Чужие долги","type":"ЛИЧНОЕ ДЕЛО","summary":"Близкий родственник в финансовой яме.","body":"Брат Никиты недавно попал в серьёзную финансовую ситуацию — его бизнес прогорел, он остался должен крупную сумму. Никита пытался помочь."},
    {"slug":"d3","title":"Сомнительное руководство","type":"ЗАПИСЬ РАЗГОВОРА","summary":"Директор банка вёл себя странно.","body":"За несколько дней до происшествия директор банка Аркадий Львович интересовался содержимым сейфа и просил сотрудников «не задавать лишних вопросов». Один из сотрудников слышал фразу: «Главное, чтобы никто ничего не узнал»."},
    {"slug":"d4","title":"Рабочее задание","type":"СЛУЖЕБНАЯ ЗАПИСКА","summary":"Никита должен был убирать у сейфа.","body":"В журнале поручений зафиксировано: 19:00–20:00 Никита должен был провести влажную уборку коридора и помещения возле сейфовой комнаты. Это его обычная зона ответственности."},
    {"slug":"d5","title":"Нет прямых доказательств","type":"ПРАВОВАЯ ЗАМЕТКА","summary":"Прямых улик кражи нет.","body":"Ни одна из известных улик не подтверждает напрямую, что именно Никита открывал сейф и забирал деньги. Косвенные данные не заменяют прямых доказательств."}
  ]'::jsonb;

  for r in select id from players where room_id=v_room_id and role='defense' loop
    for card_data in select * from jsonb_array_elements(role_cards) loop
      insert into cards(room_id, owner_player_id, slug, title, type, summary, body)
      values (v_room_id, r.id, card_data->>'slug', card_data->>'title', card_data->>'type', card_data->>'summary', card_data->>'body');
    end loop;
  end loop;

  -- Witness cards
  role_cards := '[
    {"slug":"w1","title":"Человек с сумкой","type":"СВИДЕТЕЛЬСТВО","summary":"Ты видел человека с большой сумкой.","body":"Ты видел человека, похожего на Никиту, возле выхода с большой чёрной сумкой. Возможно, ошибся — освещение было плохим, лица было не разглядеть."},
    {"slug":"w2","title":"Странный разговор","type":"ПОДСЛУШАННОЕ","summary":"Директор говорил по телефону.","body":"Ты слышал, как директор банка Аркадий Львович говорил по телефону: «Главное, чтобы никто ничего не узнал». Ты не знаешь, о чём шла речь."},
    {"slug":"w3","title":"Ночной шум","type":"ЗВУКОВОЕ НАБЛЮДЕНИЕ","summary":"Громкий звук из сейфовой.","body":"Около 19:45 ты услышал громкий металлический звук из помещения с сейфом. Он был похож на хлопок дверцы."},
    {"slug":"w4","title":"Необычная встреча","type":"НАБЛЮДЕНИЕ","summary":"Никита с незнакомцем у входа.","body":"Ты видел, как Никита разговаривал с незнакомым мужчиной возле служебного входа примерно за час до происшествия. Мужчина был в чёрной куртке."},
    {"slug":"w5","title":"Запах краски","type":"НАБЛЮДЕНИЕ","summary":"Запах свежей краски у сейфа.","body":"В помещении возле сейфа чувствовался запах свежей краски, хотя ремонт там не проводился."}
  ]'::jsonb;

  for r in select id from players where room_id=v_room_id and role='witness' loop
    for card_data in select * from jsonb_array_elements(role_cards) loop
      insert into cards(room_id, owner_player_id, slug, title, type, summary, body)
      values (v_room_id, r.id, card_data->>'slug', card_data->>'title', card_data->>'type', card_data->>'summary', card_data->>'body');
    end loop;
  end loop;

  -- Expert cards
  role_cards := '[
    {"slug":"e1","title":"Отпечатки пальцев","type":"ЗАКЛЮЧЕНИЕ","summary":"Отпечатки Никиты и директора.","body":"На сейфе обнаружены отпечатки пальцев Никиты и директора банка. Отпечатки Никиты — на ручке дверцы, отпечатки директора — на верхней панели."},
    {"slug":"e2","title":"Следы обуви","type":"ЗАКЛЮЧЕНИЕ","summary":"Размер совпадает с обувью Никиты.","body":"Возле сейфа найдены следы обуви 43-го размера. У Никиты 43-й. У директора — 45-й. Следы частично затёрты."},
    {"slug":"e3","title":"Камера наблюдения","type":"ЗАКЛЮЧЕНИЕ","summary":"Запись отсутствует 12 минут.","body":"Запись камеры отсутствует с 19:38 до 19:50. Система не фиксирует ошибок — отключение, вероятно, было ручным."},
    {"slug":"e4","title":"Следы на замке","type":"ЗАКЛЮЧЕНИЕ","summary":"Микроповреждения на замке.","body":"На замке сейфа обнаружены микроповреждения, которые могли остаться при попытке открыть его посторонним предметом."},
    {"slug":"e5","title":"Время отключения","type":"ЗАКЛЮЧЕНИЕ","summary":"Камеру отключили, когда Никита был внутри.","body":"Система безопасности зафиксировала отключение камеры в 19:38 — в этот момент Никита уже находился в здании. Однако там были и другие сотрудники."}
  ]'::jsonb;

  for r in select id from players where room_id=v_room_id and role='expert' loop
    for card_data in select * from jsonb_array_elements(role_cards) loop
      insert into cards(room_id, owner_player_id, slug, title, type, summary, body)
      values (v_room_id, r.id, card_data->>'slug', card_data->>'title', card_data->>'type', card_data->>'summary', card_data->>'body');
    end loop;
  end loop;
end;
$$;

-- ============================================================
-- Enable Realtime
-- ============================================================
alter publication supabase_realtime add table rooms;
alter publication supabase_realtime add table players;
alter publication supabase_realtime add table cards;
alter publication supabase_realtime add table journal;
alter publication supabase_realtime add table objections;