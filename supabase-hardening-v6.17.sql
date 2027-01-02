-- ============================================================================
-- 《星環之塔》Supabase RPC 硬化腳本 v6.17（2027-01-02）
-- 用途：貼到 Supabase SQL Editor 執行。交易安全、可重跑（idempotent）。
-- 內容：
--   1. 備份 players / world_state / 現有 10 函式定義到 backup_20270102 schema
--      （只建一次，重跑不覆蓋既有備份）。
--   2. 重寫 RPC：存檔守衛（空白/schema 倒退/syncSeq CAS/真死身分）、
--      共享世界伺服器合併、摘要最小集合、rename 不寫殘缺存檔。
--   3. search_path='' 全限定、helper 不開放 execute、表格維持無 policy 無 grant。
--   4. 交易內自我測試（不改資料，失敗整批 rollback）。
-- 已知未解：sys- 系統公告仍可由任一邀請碼持有者偽造（前端 v6.17 保留上傳，
--   本腳本只重寫作者為「星環公會」）；真正防偽需公告由伺服器依 honors 產生，
--   列為後續事項，不在本腳本宣稱已解決。
-- ============================================================================

begin;

-- ----------------------------------------------------------------------------
-- 0. 備份（只建一次；重跑不覆蓋）
-- ----------------------------------------------------------------------------
create schema if not exists backup_20270102;
revoke all on schema backup_20270102 from public, anon, authenticated;

create table if not exists backup_20270102.players_backup as
  select * from public.players;
create table if not exists backup_20270102.world_state_backup as
  select * from public.world_state;
create table if not exists backup_20270102.functions_backup as
  select p.oid::pg_catalog.regprocedure as signature,
         pg_catalog.pg_get_functiondef(p.oid) as definition,
         p.proacl as proacl,
         pg_catalog.now() as backed_up_at
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('game_assert_invite','game_source_id','game_world_json',
                       'game_players_summary','game_login','game_load',
                       'game_refresh','game_save','game_chat','game_rename');
revoke all on all tables in schema backup_20270102 from public, anon, authenticated;
-- 備份表啟用 RLS 且不建 policy（deny-all），避免 Supabase 新表警告；
-- 存取僅限 owner（postgres），anon/authenticated 無 grant 也無 policy。
alter table backup_20270102.players_backup enable row level security;
alter table backup_20270102.world_state_backup enable row level security;
alter table backup_20270102.functions_backup enable row level security;

-- ----------------------------------------------------------------------------
-- 1. 基礎 helper（不開放 execute）
-- ----------------------------------------------------------------------------

-- djb2，與前端 sourceIdFromInvite 一致（邀請碼為 ASCII，charCodeAt 等價）
create or replace function public.game_source_id(p_invite text)
returns text
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_h bigint := 5381;
  v_i int;
begin
  if p_invite is null then return ''; end if;
  for v_i in 1 .. pg_catalog.length(p_invite) loop
    v_h := (v_h * 33 + pg_catalog.ascii(pg_catalog.substr(p_invite, v_i, 1)))
           % 4294967296;
  end loop;
  return 'p' || v_h::text;
end;
$$;

-- 驗證邀請碼存在，回傳 player_name；不存在 raise（前端比對 /invalid invite/i）
-- 現行正式版 returns void，新版改 returns text，create or replace 無法改回傳
-- 型別（42P13），故先 DROP 再重建。備份已在上方完成（functions_backup）。
-- 不用 CASCADE：呼叫端皆 plpgsql body 引用、無硬相依，DROP 可直接成功；
-- 若意外有硬相依，DROP 會失敗並整批 rollback，不會連帶刪掉其他函式。
drop function if exists public.game_assert_invite(text);
create function public.game_assert_invite(p_invite text)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_name text;
begin
  if p_invite is null or pg_catalog.btrim(p_invite) = '' then
    raise exception 'invalid invite';
  end if;
  select player_name into v_name
    from public.players where invite_code = p_invite;
  if not found then
    raise exception 'invalid invite';
  end if;
  return v_name;
end;
$$;

-- 安全取數：非數字回預設值
create or replace function public.game_num(p_val jsonb, p_default double precision)
returns double precision
language plpgsql
immutable
security definer
set search_path = ''
as $$
begin
  if p_val is null or pg_catalog.jsonb_typeof(p_val) <> 'number' then
    return p_default;
  end if;
  return (p_val #>> '{}')::double precision;
exception when others then
  return p_default;
end;
$$;

create or replace function public.game_clamp(p_val double precision,
                                             p_lo double precision,
                                             p_hi double precision)
returns double precision
language sql
immutable
security definer
set search_path = ''
as $$ select least(p_hi, greatest(p_lo, p_val)) $$;

-- 裝備分數，照前端 equipScore
create or replace function public.game_equip_score(p_eq jsonb)
returns double precision
language plpgsql
immutable
security definer
set search_path = ''
as $$
declare
  v_power double precision;
  v_enhance double precision;
  v_affixes int := 0;
  v_gems int := 0;
begin
  if p_eq is null or pg_catalog.jsonb_typeof(p_eq) <> 'object' then
    return 0;
  end if;
  v_power := public.game_num(p_eq -> 'power', 0);
  v_enhance := public.game_num(p_eq -> 'enhance', 0);
  if pg_catalog.jsonb_typeof(p_eq -> 'affixes') = 'array' then
    v_affixes := pg_catalog.jsonb_array_length(p_eq -> 'affixes');
  end if;
  if pg_catalog.jsonb_typeof(p_eq -> 'gems') = 'array' then
    v_gems := pg_catalog.jsonb_array_length(p_eq -> 'gems');
  end if;
  return v_power * (1 + v_enhance * 0.12)
                 * (1 + v_affixes * 0.03 + v_gems * 0.04);
end;
$$;

-- 稱號 id → 名稱（前端 TITLES 13 個，index.html L3161-3175）
create or replace function public.game_title_name(p_id text)
returns text
language sql
immutable
security definer
set search_path = ''
as $$
  select case p_id
    when 't_first'     then '初環登塔者'
    when 't_firstkill' then '首殺者'
    when 't_society'   then '百人社會見證者'
    when 't_life'      then '生活職人'
    when 't_recruit'   then '請客達人'
    when 't_market'    then '市集常客'
    when 't_heir'      then '繼承者'
    when 't_rich'      then '魂米富翁'
    when 't_mid'       then '雷鳴之門見證者'
    when 't_top'       then '星環守望者'
    when 't_city1'     then '初環城獵手'
    when 't_citymid'   then '半塔城獵手'
    when 't_cityall'   then '百城巡獵者'
    else ''
  end
$$;

-- ----------------------------------------------------------------------------
-- 2. 共享世界：正規化 + 伺服器合併
--    呼叫端必須已鎖 players 列 → world_state 列（順序固定，防死結）。
-- ----------------------------------------------------------------------------
create or replace function public.game_merge_world(
  p_incoming jsonb,
  p_source_id text,
  p_player_name text,
  p_char_name text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cur jsonb;
  v_inc jsonb := case when pg_catalog.jsonb_typeof(p_incoming) = 'object'
                      then p_incoming else '{}'::jsonb end;
  v_portal int;
  v_cleared int;
  v_raid_target int;
  v_raid_needed double precision;
  v_raid_progress double precision;
  v_market double precision;
  v_news jsonb;
  v_deaths jsonb;
  v_messages jsonb;
  v_honors jsonb;
  v_arena jsonb;
  v_result jsonb;
begin
  select data into v_cur from public.world_state where id = 1;
  if pg_catalog.jsonb_typeof(v_cur) <> 'object' then
    v_cur := '{}'::jsonb;
  end if;

  -- portal / cleared：只進不退
  v_portal := greatest(
    public.game_clamp(public.game_num(v_cur -> 'portalFloor', 1), 1, 100),
    public.game_clamp(public.game_num(v_inc -> 'portalFloor', 1), 1, 100))::int;
  v_cleared := greatest(
    public.game_clamp(public.game_num(v_cur -> 'clearedFloor', 0), 0, 100),
    public.game_clamp(public.game_num(v_inc -> 'clearedFloor', 0), 0, 100))::int;

  -- raid：target 高者勝；同層 progress 高者勝；needed 伺服器重算
  declare
    v_cur_target int := public.game_clamp(
      public.game_num(v_cur -> 'raid' -> 'targetFloor', 1), 1, 100)::int;
    v_inc_target int := public.game_clamp(
      public.game_num(v_inc -> 'raid' -> 'targetFloor', 1), 1, 100)::int;
    v_cur_prog double precision :=
      greatest(0, public.game_num(v_cur -> 'raid' -> 'progress', 0));
    v_inc_prog double precision :=
      greatest(0, public.game_num(v_inc -> 'raid' -> 'progress', 0));
  begin
    if v_inc_target > v_cur_target then
      v_raid_target := v_inc_target;
      v_raid_progress := v_inc_prog;
    elsif v_inc_target = v_cur_target then
      v_raid_target := v_cur_target;
      v_raid_progress := greatest(v_cur_prog, v_inc_prog);
    else
      v_raid_target := v_cur_target;
      v_raid_progress := v_cur_prog;
    end if;
  end;
  v_raid_needed := 14400 + v_raid_target * 1800;
  v_raid_progress := public.game_clamp(v_raid_progress, 0, v_raid_needed);

  -- market：接受呼叫者值但 clamp（前端 CONFIG.marketMin/Max = 0.7/1.5）
  v_market := public.game_clamp(
    public.game_num(v_inc -> 'market' -> 'factor',
                    public.game_num(v_cur -> 'market' -> 'factor', 1)),
    0.7, 1.5);

  -- news：去重合併（t|msg），新到舊，≤120
  select coalesce(pg_catalog.jsonb_agg(e order by (e ->> 't')::double precision desc), '[]'::jsonb)
    into v_news
    from (
      select e from (
      select distinct on (k) e
        from (
          select pg_catalog.jsonb_build_object(
                   't', public.game_num(x -> 't', 0),
                   'msg', pg_catalog.left(coalesce(x ->> 'msg', ''), 240)) as e,
                 public.game_num(x -> 't', 0)::text || '|' ||
                   pg_catalog.left(coalesce(x ->> 'msg', ''), 240) as k
            from pg_catalog.jsonb_array_elements(
                   case when pg_catalog.jsonb_typeof(v_cur -> 'news') = 'array'
                        then v_cur -> 'news' else '[]'::jsonb end) x
           where coalesce(x ->> 'msg', '') <> ''
          union all
          select pg_catalog.jsonb_build_object(
                   't', public.game_num(x -> 't', 0),
                   'msg', pg_catalog.left(coalesce(x ->> 'msg', ''), 240)),
                 public.game_num(x -> 't', 0)::text || '|' ||
                   pg_catalog.left(coalesce(x ->> 'msg', ''), 240)
            from pg_catalog.jsonb_array_elements(
                   case when pg_catalog.jsonb_typeof(v_inc -> 'news') = 'array'
                        then v_inc -> 'news' else '[]'::jsonb end) x
           where coalesce(x ->> 'msg', '') <> ''
        ) u
       order by k
    ) d
    order by (e ->> 't')::double precision desc
    limit 120
    ) capped;

  -- deathList：去重合併（name|cause|t），新到舊，≤60
  select coalesce(pg_catalog.jsonb_agg(e order by (e ->> 't')::double precision desc), '[]'::jsonb)
    into v_deaths
    from (
      select e from (
      select distinct on (k) e
        from (
          select pg_catalog.jsonb_build_object(
                   'name', pg_catalog.left(coalesce(x ->> 'name', ''), 24),
                   'level', public.game_clamp(public.game_num(x -> 'level', 0), 0, 1000)::int,
                   'cause', pg_catalog.left(coalesce(x ->> 'cause', ''), 160),
                   't', public.game_num(x -> 't', 0)) as e,
                 pg_catalog.left(coalesce(x ->> 'name', ''), 24) || '|' ||
                   pg_catalog.left(coalesce(x ->> 'cause', ''), 160) || '|' ||
                   public.game_num(x -> 't', 0)::text as k
            from pg_catalog.jsonb_array_elements(
                   case when pg_catalog.jsonb_typeof(v_cur -> 'deathList') = 'array'
                        then v_cur -> 'deathList' else '[]'::jsonb end) x
           where coalesce(x ->> 'name', '') <> ''
          union all
          select pg_catalog.jsonb_build_object(
                   'name', pg_catalog.left(coalesce(x ->> 'name', ''), 24),
                   'level', public.game_clamp(public.game_num(x -> 'level', 0), 0, 1000)::int,
                   'cause', pg_catalog.left(coalesce(x ->> 'cause', ''), 160),
                   't', public.game_num(x -> 't', 0)),
                 pg_catalog.left(coalesce(x ->> 'name', ''), 24) || '|' ||
                   pg_catalog.left(coalesce(x ->> 'cause', ''), 160) || '|' ||
                   public.game_num(x -> 't', 0)::text
            from pg_catalog.jsonb_array_elements(
                   case when pg_catalog.jsonb_typeof(v_inc -> 'deathList') = 'array'
                        then v_inc -> 'deathList' else '[]'::jsonb end) x
           where coalesce(x ->> 'name', '') <> ''
        ) u
       order by k
    ) d
    order by (e ->> 't')::double precision desc
    limit 60
    ) capped;

  -- messages：DB 既有保留原樣（正規化欄位）；新增只接受本人或 sys- 公告，
  -- 作者欄位伺服器重寫；id 去重（DB 版優先）；依 ts,t,id 排序取最後 50。
  select coalesce(pg_catalog.jsonb_agg(e order by
           (e ->> 'ts')::double precision, (e ->> 't')::double precision, e ->> 'id'),
         '[]'::jsonb)
    into v_messages
    from (
      select e from (
        select distinct on (id) e, ts, t, id
          from (
            select pg_catalog.jsonb_build_object(
                     'id', pg_catalog.left(x ->> 'id', 80),
                     't', public.game_num(x -> 't', 0),
                     'ts', public.game_num(x -> 'ts', 0),
                     'channel', case when x ->> 'channel' in ('world','system','party')
                                     then x ->> 'channel' else 'world' end,
                     'author', pg_catalog.left(coalesce(x ->> 'author', '登塔者'), 24),
                     'character', pg_catalog.left(coalesce(x ->> 'character', ''), 24),
                     'title', pg_catalog.left(coalesce(x ->> 'title', ''), 24),
                     'authorId', case when coalesce(x ->> 'authorId', '') ~ '^p[0-9]+$'
                                      then x ->> 'authorId' else '' end,
                     'text', pg_catalog.left(x ->> 'text', 160)) as e,
                   public.game_num(x -> 'ts', 0) as ts,
                   public.game_num(x -> 't', 0) as t,
                   pg_catalog.left(x ->> 'id', 80) as id,
                   0 as prio
              from pg_catalog.jsonb_array_elements(
                     case when pg_catalog.jsonb_typeof(v_cur -> 'messages') = 'array'
                          then v_cur -> 'messages' else '[]'::jsonb end) x
             where coalesce(x ->> 'id', '') <> '' and coalesce(x ->> 'text', '') <> ''
            union all
            select pg_catalog.jsonb_build_object(
                     'id', pg_catalog.left(x ->> 'id', 80),
                     't', public.game_num(x -> 't', 0),
                     'ts', public.game_num(x -> 'ts', 0),
                     'channel', case when x ->> 'channel' in ('world','system','party')
                                     then x ->> 'channel' else 'world' end,
                     'author', case when x ->> 'channel' = 'system'
                                         and pg_catalog.left(x ->> 'id', 4) = 'sys-'
                                    then '星環公會'
                                    else pg_catalog.left(coalesce(p_player_name, '玩家'), 24) end,
                     'character', case when x ->> 'channel' = 'system'
                                            and pg_catalog.left(x ->> 'id', 4) = 'sys-'
                                       then ''
                                       else pg_catalog.left(coalesce(p_char_name, ''), 24) end,
                     'title', case when x ->> 'channel' = 'system'
                                        and pg_catalog.left(x ->> 'id', 4) = 'sys-'
                                   then '系統'
                                   else pg_catalog.left(coalesce(x ->> 'title', ''), 24) end,
                     'authorId', case when x ->> 'channel' = 'system'
                                           and pg_catalog.left(x ->> 'id', 4) = 'sys-'
                                      then '' else p_source_id end,
                     'text', pg_catalog.left(x ->> 'text', 160)),
                   public.game_num(x -> 'ts', 0),
                   public.game_num(x -> 't', 0),
                   pg_catalog.left(x ->> 'id', 80),
                   1
              from pg_catalog.jsonb_array_elements(
                     case when pg_catalog.jsonb_typeof(v_inc -> 'messages') = 'array'
                          then v_inc -> 'messages' else '[]'::jsonb end) x
             where coalesce(x ->> 'id', '') <> '' and coalesce(x ->> 'text', '') <> ''
               and (x ->> 'authorId' = p_source_id
                    or (x ->> 'channel' = 'system'
                        and pg_catalog.left(x ->> 'id', 4) = 'sys-'))
          ) u
         order by id, prio
      ) dedup
      order by ts, t, id
    ) dedup_sorted;
  -- 只保留最後 50 則
  if pg_catalog.jsonb_array_length(v_messages) > 50 then
    select coalesce(pg_catalog.jsonb_agg(e order by ord), '[]'::jsonb)
      into v_messages
      from pg_catalog.jsonb_array_elements(v_messages)
           with ordinality as m(e, ord)
     where ord > pg_catalog.jsonb_array_length(v_messages) - 50;
  end if;

  -- honors：DB 既有保留（同層最早即 DB 版）；新增只接受
  -- floor ≤ 合併 cleared 且 winner = 呼叫者角色名或「攻略組」。
  v_honors := '{}'::jsonb;
  if pg_catalog.jsonb_typeof(v_cur -> 'honors') = 'object' then
    select coalesce(pg_catalog.jsonb_object_agg(k, e), '{}'::jsonb)
      into v_honors
      from (
        select k,
               pg_catalog.jsonb_build_object(
                 'floor', k::int,
                 'boss', pg_catalog.left(coalesce(v ->> 'boss', ''), 40),
                 'winner', pg_catalog.left(v ->> 'winner', 40),
                 'kind', case when v ->> 'kind' in ('player','raid','legacy')
                              then v ->> 'kind' else 'player' end,
                 'participants', pg_catalog.left(coalesce(v ->> 'participants', ''), 120),
                 't', public.game_num(v -> 't', 0),
                 'ts', public.game_num(v -> 'ts', 0)) as e
          from pg_catalog.jsonb_each(v_cur -> 'honors') as h(k, v)
         where k ~ '^[0-9]+$' and k::int between 1 and 100
           and coalesce(v ->> 'winner', '') <> ''
      ) s;
  end if;
  if pg_catalog.jsonb_typeof(v_inc -> 'honors') = 'object' then
    select v_honors || coalesce(pg_catalog.jsonb_object_agg(k, e), '{}'::jsonb)
      into v_honors
      from (
        select k,
               pg_catalog.jsonb_build_object(
                 'floor', k::int,
                 'boss', pg_catalog.left(coalesce(v ->> 'boss', ''), 40),
                 'winner', pg_catalog.left(v ->> 'winner', 40),
                 'kind', case when v ->> 'kind' in ('player','raid','legacy')
                              then v ->> 'kind' else 'player' end,
                 'participants', pg_catalog.left(coalesce(v ->> 'participants', ''), 120),
                 't', public.game_num(v -> 't', 0),
                 'ts', public.game_num(v -> 'ts', 0)) as e
          from pg_catalog.jsonb_each(v_inc -> 'honors') as h(k, v)
         where k ~ '^[0-9]+$' and k::int between 1 and 100
           and k::int <= v_cleared
           and not (v_honors ? k)
           and (v ->> 'winner' = p_char_name or v ->> 'winner' = '攻略組')
      ) s;
  end if;

  -- arenaRatings：DB 既有保留；只接受呼叫者自己一列（較新才覆蓋）
  v_arena := '{}'::jsonb;
  if pg_catalog.jsonb_typeof(v_cur -> 'arenaRatings') = 'object' then
    select coalesce(pg_catalog.jsonb_object_agg(k, e), '{}'::jsonb)
      into v_arena
      from (
        select k,
               pg_catalog.jsonb_build_object(
                 'name', pg_catalog.left(coalesce(v ->> 'name', '玩家'), 24),
                 'character', pg_catalog.left(coalesce(v ->> 'character', ''), 24),
                 'rating', public.game_clamp(
                   pg_catalog.round(public.game_num(v -> 'rating', 1000)), 100, 100000)::int,
                 'wins', public.game_clamp(public.game_num(v -> 'wins', 0), 0, 1000000)::int,
                 'losses', public.game_clamp(public.game_num(v -> 'losses', 0), 0, 1000000)::int,
                 'updatedAtMs', public.game_num(v -> 'updatedAtMs', 0)) as e
          from pg_catalog.jsonb_each(v_cur -> 'arenaRatings') as a(k, v)
         where k ~ '^p[0-9]+$'
      ) s;
  end if;
  if pg_catalog.jsonb_typeof(v_inc -> 'arenaRatings' -> p_source_id) = 'object'
     and public.game_num(v_inc -> 'arenaRatings' -> p_source_id -> 'updatedAtMs', 0)
         >= public.game_num(v_arena -> p_source_id -> 'updatedAtMs', 0) then
    v_arena := v_arena || pg_catalog.jsonb_build_object(
      p_source_id,
      pg_catalog.jsonb_build_object(
        'name', pg_catalog.left(coalesce(p_player_name, '玩家'), 24),
        'character', pg_catalog.left(coalesce(p_char_name, ''), 24),
        'rating', public.game_clamp(pg_catalog.round(public.game_num(
          v_inc -> 'arenaRatings' -> p_source_id -> 'rating', 1000)), 100, 100000)::int,
        'wins', public.game_clamp(public.game_num(
          v_inc -> 'arenaRatings' -> p_source_id -> 'wins', 0), 0, 1000000)::int,
        'losses', public.game_clamp(public.game_num(
          v_inc -> 'arenaRatings' -> p_source_id -> 'losses', 0), 0, 1000000)::int,
        'updatedAtMs', public.game_num(
          v_inc -> 'arenaRatings' -> p_source_id -> 'updatedAtMs', 0)));
  end if;

  v_result := pg_catalog.jsonb_build_object(
    'portalFloor', v_portal,
    'clearedFloor', v_cleared,
    'raid', pg_catalog.jsonb_build_object(
      'targetFloor', v_raid_target,
      'progress', v_raid_progress,
      'needed', v_raid_needed),
    'market', pg_catalog.jsonb_build_object('factor', v_market),
    'news', v_news,
    'deathList', v_deaths,
    'messages', v_messages,
    'honors', v_honors,
    'arenaRatings', v_arena,
    'updatedAtMs', pg_catalog.floor(
      extract(epoch from pg_catalog.clock_timestamp()) * 1000));

  insert into public.world_state (id, data, updated_at)
  values (1, v_result, pg_catalog.now())
  on conflict (id) do update
    set data = excluded.data, updated_at = excluded.updated_at;

  return v_result;
end;
$$;

-- 世界回傳形狀（前端 worldFrom 讀 {data, exists, updated_at}）
create or replace function public.game_world_json()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_data jsonb;
  v_updated timestamptz;
begin
  select data, updated_at into v_data, v_updated
    from public.world_state where id = 1;
  if not found then
    return pg_catalog.jsonb_build_object(
      'data', null, 'exists', false, 'updated_at', null);
  end if;
  return pg_catalog.jsonb_build_object(
    'data', v_data, 'exists', true, 'updated_at', v_updated);
end;
$$;

-- ----------------------------------------------------------------------------
-- 3. 玩家摘要（最小集合；永不回傳他人 save / invite_code）
-- ----------------------------------------------------------------------------
create or replace function public.game_players_summary(p_invite text)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_result jsonb;
begin
  select coalesce(pg_catalog.jsonb_agg(row_obj order by is_self desc, player_name), '[]'::jsonb)
    into v_result
    from (
      select
        (p.invite_code = p_invite) as is_self,
        p.player_name,
        pg_catalog.jsonb_build_object(
          'source_id', public.game_source_id(p.invite_code),
          'is_self', (p.invite_code = p_invite),
          'player_name', pg_catalog.left(coalesce(p.player_name, '未命名玩家'), 24),
          'has_save', (p.save is not null),
          'updated_at', p.updated_at,
          'summary', pg_catalog.jsonb_build_object(
            'characterName', pg_catalog.left(coalesce(
              p.save -> 'player' ->> 'name',
              p.save -> 'deadInfo' ->> 'name', ''), 24),
            'style', coalesce(p.save -> 'player' ->> 'style', 'swordsman'),
            'level', coalesce(
              public.game_num(p.save -> 'player' -> 'level', null),
              public.game_num(p.save -> 'deadInfo' -> 'level', 0))::int,
            'floor', coalesce(
              public.game_num(p.save -> 'player' -> 'floor', null),
              public.game_num(p.save -> 'portalFloor', 1))::int,
            'zone', coalesce(p.save -> 'player' ->> 'zone', 'town'),
            'dead', coalesce(pg_catalog.jsonb_typeof(p.save -> 'player') is distinct from 'object'
                     and pg_catalog.jsonb_typeof(p.save -> 'deadInfo') = 'object', false),
            'atk', case when pg_catalog.jsonb_typeof(p.save -> 'player') = 'object'
              then pg_catalog.round((
                public.game_num(p.save -> 'player' -> 'baseAtk', 50)
                + greatest(0, public.game_num(p.save -> 'player' -> 'level', 1) - 1) * 6
                + public.game_equip_score(p.save -> 'player' -> 'equipment' -> 'weapon')
                + (public.game_equip_score(p.save -> 'player' -> 'equipment' -> 'earring')
                   + public.game_equip_score(p.save -> 'player' -> 'equipment' -> 'necklace')
                   + public.game_equip_score(p.save -> 'player' -> 'equipment' -> 'ring')) * 0.35
                + public.game_equip_score(p.save -> 'player' -> 'equipment' -> 'shoes') * 0.2)
                * (1 + public.game_num(p.save -> 'player' -> 'permBonus' -> 'atk', 0)))::int
              else 0 end,
            'def', case when pg_catalog.jsonb_typeof(p.save -> 'player') = 'object'
              then pg_catalog.round((
                public.game_num(p.save -> 'player' -> 'baseDef', 12)
                + greatest(0, public.game_num(p.save -> 'player' -> 'level', 1) - 1) * 2.5
                + public.game_equip_score(p.save -> 'player' -> 'equipment' -> 'shield')
                + public.game_equip_score(p.save -> 'player' -> 'equipment' -> 'helmet')
                + public.game_equip_score(p.save -> 'player' -> 'equipment' -> 'shoes') * 0.5)
                * (1 + public.game_num(p.save -> 'player' -> 'permBonus' -> 'def', 0)))::int
              else 0 end,
            'maxHp', case when pg_catalog.jsonb_typeof(p.save -> 'player') = 'object'
              then pg_catalog.round((
                public.game_num(p.save -> 'player' -> 'baseHp', 500)
                + greatest(0, public.game_num(p.save -> 'player' -> 'level', 1) - 1) * 55
                + public.game_equip_score(p.save -> 'player' -> 'equipment' -> 'helmet') * 2)
                * (1 + public.game_num(p.save -> 'player' -> 'permBonus' -> 'hp', 0)))::int
              else 0 end,
            'title', public.game_title_name(p.save -> 'titles' ->> 'current'),
            'rating', public.game_num(p.save -> 'arena' -> 'rating', 1000)::int,
            'arenaWins', public.game_num(p.save -> 'arena' -> 'wins', 0)::int,
            'arenaLosses', public.game_num(p.save -> 'arena' -> 'losses', 0)::int
          )
        ) as row_obj
      from public.players p
    ) s;
  return v_result;
end;
$$;

-- ----------------------------------------------------------------------------
-- 4. 六個 RPC（anon + authenticated execute；簽名與回傳形狀相容前端 v6.17）
-- ----------------------------------------------------------------------------
create or replace function public.game_login(p_invite text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text;
  v_save jsonb;
  v_updated timestamptz;
begin
  v_name := public.game_assert_invite(p_invite);
  select save, updated_at into v_save, v_updated
    from public.players where invite_code = p_invite;
  return pg_catalog.jsonb_build_object(
    'player_name', v_name,
    'save', v_save,
    'updated_at', v_updated,
    'world', public.game_world_json(),
    'players', public.game_players_summary(p_invite));
end;
$$;

create or replace function public.game_load(p_invite text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text;
  v_save jsonb;
  v_updated timestamptz;
begin
  v_name := public.game_assert_invite(p_invite);
  select save, updated_at into v_save, v_updated
    from public.players where invite_code = p_invite;
  return pg_catalog.jsonb_build_object(
    'player_name', v_name,
    'save', v_save,
    'updated_at', v_updated,
    'world', public.game_world_json());
end;
$$;

create or replace function public.game_refresh(p_invite text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.game_assert_invite(p_invite);
  return pg_catalog.jsonb_build_object(
    'world', public.game_world_json(),
    'players', public.game_players_summary(p_invite));
end;
$$;

create or replace function public.game_save(p_invite text, p_save jsonb, p_world jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text;
  v_old jsonb;
  v_source text;
  v_new_schema double precision;
  v_old_schema double precision;
  v_new_seq double precision;
  v_old_seq double precision;
  v_new_player boolean;
  v_new_dead boolean;
  v_old_player boolean;
  v_old_dead boolean;
  v_clean jsonb;
  v_world jsonb;
  v_saved_at timestamptz;
begin
  v_name := public.game_assert_invite(p_invite);
  v_source := public.game_source_id(p_invite);

  -- 鎖列順序固定：players → world_state
  select save into v_old
    from public.players where invite_code = p_invite
    for update;
  insert into public.world_state (id, data, updated_at)
  values (1, '{}'::jsonb, pg_catalog.now())
  on conflict (id) do nothing;
  perform 1 from public.world_state where id = 1 for update;

  -- 合法存檔：player object，或真死（player 非 object 且 deadInfo 有
  -- inherit/report/name）；空白永不合法。
  v_new_player := coalesce(pg_catalog.jsonb_typeof(p_save -> 'player') = 'object', false);
  v_new_dead := coalesce(not v_new_player
    and pg_catalog.jsonb_typeof(p_save -> 'deadInfo') = 'object'
    and (p_save -> 'deadInfo' -> 'inherit' is not null
         and pg_catalog.jsonb_typeof(p_save -> 'deadInfo' -> 'inherit') <> 'null'
         or p_save -> 'deadInfo' -> 'report' is not null
         and pg_catalog.jsonb_typeof(p_save -> 'deadInfo' -> 'report') <> 'null'
         or coalesce(p_save -> 'deadInfo' ->> 'name', '') <> ''), false);
  if pg_catalog.jsonb_typeof(p_save) <> 'object'
     or not (v_new_player or v_new_dead) then
    raise exception 'SAVE_REJECTED: 空白存檔不可上傳，雲端存檔未變更';
  end if;

  -- schemaVersion：整數；相對倒退拒絕（不寫死上限）
  v_new_schema := public.game_num(p_save -> 'schemaVersion', null);
  if v_new_schema is null or v_new_schema < 1
     or v_new_schema <> pg_catalog.floor(v_new_schema) then
    raise exception 'SAVE_REJECTED: 存檔版本格式錯誤，雲端存檔未變更';
  end if;
  v_old_schema := public.game_num(v_old -> 'schemaVersion', null);
  if v_old_schema is not null and v_new_schema < v_old_schema then
    raise exception 'SAVE_REJECTED: 存檔版本倒退（雲端較新），請重新整理載入最新版';
  end if;

  -- syncSeq CAS：必須大於雲端現有（缺失視 0）
  v_new_seq := public.game_num(p_save -> 'server' -> 'syncSeq', null);
  v_old_seq := coalesce(public.game_num(v_old -> 'server' -> 'syncSeq', null), 0);
  if v_new_seq is null or v_new_seq <= v_old_seq then
    raise exception 'SAVE_REJECTED: 同步序號倒退，雲端已有較新進度，未覆蓋';
  end if;

  -- 真死身分守衛（缺欄位不 raise，退回 CAS 判準）
  v_old_player := coalesce(pg_catalog.jsonb_typeof(v_old -> 'player') = 'object', false);
  v_old_dead := coalesce(not v_old_player
    and pg_catalog.jsonb_typeof(v_old -> 'deadInfo') = 'object'
    and (v_old -> 'deadInfo' -> 'inherit' is not null
         and pg_catalog.jsonb_typeof(v_old -> 'deadInfo' -> 'inherit') <> 'null'
         or v_old -> 'deadInfo' -> 'report' is not null
         and pg_catalog.jsonb_typeof(v_old -> 'deadInfo' -> 'report') <> 'null'
         or coalesce(v_old -> 'deadInfo' ->> 'name', '') <> ''), false);

  -- 舊真死 + 新 player 同 charId：已真死的角色不可復活
  if v_old_dead and v_new_player
     and coalesce(v_old -> 'deadInfo' ->> 'charId', '') <> ''
     and v_old -> 'deadInfo' ->> 'charId' = p_save -> 'player' ->> 'charId' then
    raise exception 'SAVE_REJECTED: 該角色已真死，不可復活覆蓋雲端';
  end if;
  -- 舊繼承者 + 新真死且 deadInfo.charId = lastDeathCharId：舊死亡不可蓋繼承者
  if v_old_player and v_new_dead
     and coalesce(v_old -> 'server' ->> 'lastDeathCharId', '') <> ''
     and v_old -> 'server' ->> 'lastDeathCharId' = p_save -> 'deadInfo' ->> 'charId' then
    raise exception 'SAVE_REJECTED: 雲端已是繼承者，舊死亡存檔不可覆蓋';
  end if;
  -- 舊繼承者 + 新 player charId = lastDeathCharId：死亡前舊活角色不可蓋繼承者
  if v_old_player and v_new_player
     and coalesce(v_old -> 'server' ->> 'lastDeathCharId', '') <> ''
     and v_old -> 'server' ->> 'lastDeathCharId' = p_save -> 'player' ->> 'charId' then
    raise exception 'SAVE_REJECTED: 雲端已是繼承者，死亡前舊角色不可覆蓋';
  end if;

  -- 淨化：存檔永不夾帶邀請碼；ownerSourceId 由伺服器寫入
  v_clean := p_save - 'inviteCode' - 'invite_code';
  if pg_catalog.jsonb_typeof(v_clean -> 'server') = 'object' then
    v_clean := pg_catalog.jsonb_set(v_clean, '{server}',
      (v_clean -> 'server') - 'inviteCode' - 'invite_code' - 'playerId');
  else
    v_clean := pg_catalog.jsonb_set(v_clean, '{server}', '{}'::jsonb);
  end if;
  v_clean := pg_catalog.jsonb_set(v_clean, '{server,ownerSourceId}',
                                  pg_catalog.to_jsonb(v_source));

  update public.players
     set save = v_clean, updated_at = pg_catalog.now()
   where invite_code = p_invite
   returning updated_at into v_saved_at;

  v_world := public.game_merge_world(
    p_world, v_source, v_name,
    coalesce(v_clean -> 'player' ->> 'name', ''));

  return pg_catalog.jsonb_build_object(
    'saved_at', v_saved_at,
    'world', pg_catalog.jsonb_build_object(
      'data', v_world, 'exists', true, 'updated_at', v_saved_at),
    'players', public.game_players_summary(p_invite));
end;
$$;

create or replace function public.game_chat(p_invite text, p_world jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text;
  v_save jsonb;
  v_world jsonb;
begin
  v_name := public.game_assert_invite(p_invite);
  -- 鎖列順序與 game_save 一致：players → world_state
  select save into v_save
    from public.players where invite_code = p_invite
    for update;
  insert into public.world_state (id, data, updated_at)
  values (1, '{}'::jsonb, pg_catalog.now())
  on conflict (id) do nothing;
  perform 1 from public.world_state where id = 1 for update;

  v_world := public.game_merge_world(
    p_world, public.game_source_id(p_invite), v_name,
    coalesce(v_save -> 'player' ->> 'name', ''));

  return pg_catalog.jsonb_build_object(
    'world', pg_catalog.jsonb_build_object(
      'data', v_world, 'exists', true, 'updated_at', pg_catalog.now()),
    'players', public.game_players_summary(p_invite));
end;
$$;

create or replace function public.game_rename(p_invite text, p_name text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_new_name text := pg_catalog.left(pg_catalog.btrim(coalesce(p_name, '')), 20);
  v_save jsonb;
begin
  perform public.game_assert_invite(p_invite);
  if v_new_name = '' then
    raise exception 'SAVE_REJECTED: 玩家名不能空白';
  end if;
  select save into v_save
    from public.players where invite_code = p_invite
    for update;
  -- save 為 NULL 時只改 player_name，不寫殘缺存檔
  update public.players
     set player_name = v_new_name,
         save = case
                  when v_save is not null
                   and pg_catalog.jsonb_typeof(v_save -> 'server') = 'object'
                  then pg_catalog.jsonb_set(v_save, '{server,playerName}',
                                            pg_catalog.to_jsonb(v_new_name))
                  else v_save
                end,
         updated_at = pg_catalog.now()
   where invite_code = p_invite;
  -- 前端 rename 讀 r.name 與 r.players；player_name 一併回傳相容
  return pg_catalog.jsonb_build_object(
    'name', v_new_name,
    'player_name', v_new_name,
    'players', public.game_players_summary(p_invite));
end;
$$;

-- ----------------------------------------------------------------------------
-- 5. 權限硬化
-- ----------------------------------------------------------------------------
alter table public.players enable row level security;
alter table public.world_state enable row level security;

do $$
declare
  r record;
begin
  for r in select policyname, tablename from pg_catalog.pg_policies
            where schemaname = 'public'
              and tablename in ('players', 'world_state')
  loop
    execute pg_catalog.format('drop policy %I on public.%I',
                              r.policyname, r.tablename);
  end loop;
end;
$$;

revoke all on table public.players, public.world_state
  from public, anon, authenticated;

-- helper：不開放任何 client 角色
revoke all on function public.game_assert_invite(text) from public, anon, authenticated;
revoke all on function public.game_source_id(text) from public, anon, authenticated;
revoke all on function public.game_num(jsonb, double precision) from public, anon, authenticated;
revoke all on function public.game_clamp(double precision, double precision, double precision) from public, anon, authenticated;
revoke all on function public.game_equip_score(jsonb) from public, anon, authenticated;
revoke all on function public.game_title_name(text) from public, anon, authenticated;
revoke all on function public.game_merge_world(jsonb, text, text, text) from public, anon, authenticated;
revoke all on function public.game_world_json() from public, anon, authenticated;
revoke all on function public.game_players_summary(text) from public, anon, authenticated;

-- 六 RPC：anon + authenticated execute
revoke all on function public.game_login(text) from public;
revoke all on function public.game_load(text) from public;
revoke all on function public.game_refresh(text) from public;
revoke all on function public.game_save(text, jsonb, jsonb) from public;
revoke all on function public.game_chat(text, jsonb) from public;
revoke all on function public.game_rename(text, text) from public;
grant execute on function public.game_login(text) to anon, authenticated;
grant execute on function public.game_load(text) to anon, authenticated;
grant execute on function public.game_refresh(text) to anon, authenticated;
grant execute on function public.game_save(text, jsonb, jsonb) to anon, authenticated;
grant execute on function public.game_chat(text, jsonb) to anon, authenticated;
grant execute on function public.game_rename(text, text) to anon, authenticated;

-- ----------------------------------------------------------------------------
-- 6. 交易內自我測試（子交易 + 例外回滾，不改任何資料；失敗整批 rollback）
--    用現有任一 invite，不輸出邀請碼。
-- ----------------------------------------------------------------------------
do $$
declare
  v_invite text;
  v_base jsonb := pg_catalog.jsonb_build_object(
    'schemaVersion', 22,
    'player', pg_catalog.jsonb_build_object(
      'name', '自我測試角色', 'charId', 'selftest-char', 'level', 1),
    'server', pg_catalog.jsonb_build_object('syncSeq', 10));
begin
  select invite_code into v_invite
    from public.players order by (save is not null) desc limit 1;
  if v_invite is null then
    raise exception 'SELFTEST: players 無任何列，無法自我測試';
  end if;

  begin
    -- 暫時把該玩家存檔換成已知基準（子交易結束即回滾）
    update public.players set save = v_base where invite_code = v_invite;

    -- 測試 1：空白存檔拒絕
    begin
      perform public.game_save(v_invite, '{}'::jsonb, '{}'::jsonb);
      raise exception 'SELFTEST_FAIL: 空白存檔未被拒絕';
    exception when others then
      if sqlerrm not like 'SAVE_REJECTED:%空白%' then raise; end if;
    end;

    -- 測試 2：schema 倒退拒絕
    begin
      perform public.game_save(v_invite,
        pg_catalog.jsonb_set(
          pg_catalog.jsonb_set(v_base, '{schemaVersion}', '21'::jsonb),
          '{server,syncSeq}', '11'::jsonb),
        '{}'::jsonb);
      raise exception 'SELFTEST_FAIL: schema 倒退未被拒絕';
    exception when others then
      if sqlerrm not like 'SAVE_REJECTED:%版本倒退%' then raise; end if;
    end;

    -- 測試 3：syncSeq 倒退（等於雲端）拒絕
    begin
      perform public.game_save(v_invite, v_base, '{}'::jsonb);
      raise exception 'SELFTEST_FAIL: syncSeq 倒退未被拒絕';
    exception when others then
      if sqlerrm not like 'SAVE_REJECTED:%序號倒退%' then raise; end if;
    end;

    -- 測試 4：真死復活拒絕（雲端真死同 charId，新 player 同 charId）
    update public.players
       set save = pg_catalog.jsonb_build_object(
             'schemaVersion', 22,
             'player', null,
             'deadInfo', pg_catalog.jsonb_build_object(
               'name', '自我測試角色', 'charId', 'selftest-char',
               'inherit', pg_catalog.jsonb_build_object('gold', 0)),
             'server', pg_catalog.jsonb_build_object('syncSeq', 10))
     where invite_code = v_invite;
    begin
      perform public.game_save(v_invite,
        pg_catalog.jsonb_set(v_base, '{server,syncSeq}', '11'::jsonb),
        '{}'::jsonb);
      raise exception 'SELFTEST_FAIL: 真死復活未被拒絕';
    exception when others then
      if sqlerrm not like 'SAVE_REJECTED:%真死%' then raise; end if;
    end;

    raise exception 'SELFTEST_ROLLBACK';
  exception when others then
    if sqlerrm <> 'SELFTEST_ROLLBACK' then raise; end if;
  end;
end;
$$;

commit;

-- ----------------------------------------------------------------------------
-- 7. 唯讀驗證查詢（交易外；不輸出邀請碼與存檔內容）
-- ----------------------------------------------------------------------------
select p.proname as function_name,
       pg_catalog.pg_get_function_identity_arguments(p.oid) as args,
       p.prosecdef as security_definer,
       p.proconfig as config,
       p.proacl as acl
  from pg_catalog.pg_proc p
  join pg_catalog.pg_namespace n on n.oid = p.pronamespace
 where n.nspname = 'public' and p.proname like 'game\_%'
 order by p.proname;

select pg_catalog.count(*) as policy_count
  from pg_catalog.pg_policies
 where schemaname = 'public' and tablename in ('players', 'world_state');

select grantee, table_name, privilege_type
  from information_schema.role_table_grants
 where table_schema = 'public' and table_name in ('players', 'world_state')
   and grantee in ('anon', 'authenticated', 'PUBLIC');

select relname, relrowsecurity as rls_enabled
  from pg_catalog.pg_class
 where relnamespace = 'public'::pg_catalog.regnamespace
   and relname in ('players', 'world_state');

select pg_catalog.count(*) as backup_players_rows from backup_20270102.players_backup;
select pg_catalog.count(*) as backup_world_rows from backup_20270102.world_state_backup;
select pg_catalog.count(*) as backup_functions from backup_20270102.functions_backup;
