
create schema mq_private;
revoke all on schema mq_private from public, anon, authenticated;
grant usage on schema mq_private to authenticated;
create table mq_private.leaders(email text primary key check(email=lower(email)));
create table mq_private.quests(
 id uuid primary key default gen_random_uuid(), owner uuid not null references auth.users(id),
 name text not null check(length(name) between 1 and 120),
 code text not null unique default upper(substr(replace(gen_random_uuid()::text,'-',''),1,10)),
 duration_minutes int not null default 240 check(duration_minutes between 1 and 1440),
 blackout_minutes int not null default 30 check(blackout_minutes between 0 and duration_minutes),
 starts_at timestamptz, ends_at timestamptz, published boolean not null default false,
 created_at timestamptz not null default now()
);
create table mq_private.checkpoints(
 id uuid primary key default gen_random_uuid(), quest_id uuid not null references mq_private.quests(id) on delete cascade,
 name text not null check(length(name) between 1 and 120), lat double precision not null check(lat between -90 and 90), lng double precision not null check(lng between -180 and 180),
 radius int not null default 30 check(radius between 5 and 500),
 difficulty text not null check(difficulty in ('easy','medium','hard')),
 points int not null check(points between 1 and 10000),
 kind text not null check(kind in ('riddle','multiple','cipher','observation','mystery','manual','photo')),
 question text not null check(length(question) between 1 and 4000),
 answers text[] not null default '{}', choices text[] not null default '{}',
 clue_image text check(clue_image is null or (length(clue_image)<=450000 and clue_image like 'data:image/jpeg;base64,%')),
 max_attempts int not null default 3 check(max_attempts between 1 and 20),
 check(kind in ('manual','photo') or cardinality(answers)>0),
 check(kind<>'multiple' or (cardinality(choices) between 2 and 10 and answers <@ choices))
);
create table mq_private.teams(
 id uuid primary key default gen_random_uuid(), quest_id uuid not null references mq_private.quests(id) on delete cascade,
 user_id uuid not null references auth.users(id), name text not null check(length(name) between 1 and 60), created_at timestamptz default now(),
 unique(quest_id,user_id)
);
create unique index teams_name_unique on mq_private.teams(quest_id,lower(name));
create table mq_private.unlocks(team_id uuid references mq_private.teams(id) on delete cascade,checkpoint_id uuid references mq_private.checkpoints(id) on delete cascade, unlocked_at timestamptz not null default now(),primary key(team_id,checkpoint_id));
create table mq_private.submissions(
 id uuid primary key default gen_random_uuid(), team_id uuid not null references mq_private.teams(id) on delete cascade,
 checkpoint_id uuid not null references mq_private.checkpoints(id) on delete cascade,
 answer text check(answer is null or length(answer)<=4000),
 photo text check(photo is null or (length(photo)<=450000 and photo like 'data:image/jpeg;base64,%')),
 status text not null check(status in ('approved','incorrect','pending','rejected')),
 points int not null default 0 check(points>=0),
 submitted_at timestamptz not null default now(), reviewed_at timestamptz, note text check(note is null or length(note)<=1000)
);
create unique index one_open_or_awarded on mq_private.submissions(team_id,checkpoint_id) where status in ('approved','pending');
create index submissions_team_checkpoint on mq_private.submissions(team_id,checkpoint_id);
create index checkpoints_quest on mq_private.checkpoints(quest_id);
create index teams_user on mq_private.teams(user_id);
alter table mq_private.leaders enable row level security;
alter table mq_private.quests enable row level security;
alter table mq_private.checkpoints enable row level security;
alter table mq_private.teams enable row level security;
alter table mq_private.unlocks enable row level security;
alter table mq_private.submissions enable row level security;
revoke all on all tables in schema mq_private from public, anon, authenticated;
create function mq_private.standings(qid uuid) returns jsonb language sql stable set search_path='' as $$
 select coalesce(jsonb_agg(to_jsonb(r) order by r.rank,r.name),'[]'::jsonb) from (
 select rank() over(order by score desc,hard desc,medium desc) rank, a.* from (
 select t.id,t.name,coalesce(sum(s.points),0) score,count(s.id) completed,
 count(s.id) filter(where c.difficulty='hard') hard,count(s.id) filter(where c.difficulty='medium') medium
 from mq_private.teams t left join mq_private.submissions s on s.team_id=t.id and s.status='approved'
 left join mq_private.checkpoints c on c.id=s.checkpoint_id where t.quest_id=qid group by t.id,t.name
 ) a) r
$$;
revoke all on function mq_private.standings(uuid) from public, anon, authenticated;
create function mq_private.api(action text,p jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); leader boolean; qid uuid; cid uuid; tid uuid; sid uuid; q mq_private.quests%rowtype; c mq_private.checkpoints%rowtype; t mq_private.teams%rowtype; s mq_private.submissions%rowtype; n int; result jsonb; dist double precision; plat double precision; plng double precision; acc double precision; a text; photo text; st text; answers text[]; choices text[]; nowt timestamptz:=clock_timestamp();
begin
 if u is null then raise exception 'Sign in required'; end if;
 select exists(select 1 from auth.users au join mq_private.leaders l on l.email=lower(au.email) where au.id=u and au.email_confirmed_at is not null and not au.is_anonymous) into leader;
 if action='me' then return jsonb_build_object('leader',leader); end if;
 if action='leader_list' then
  if not leader then raise exception 'Leader access required'; end if;
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.created_at desc),'[]') from mq_private.quests x where owner=u);
 end if;
 if action='create' then
  if not leader then raise exception 'Leader access required'; end if;
  insert into mq_private.quests(owner,name,duration_minutes,blackout_minutes) values(u,trim(p->>'name'),coalesce((p->>'duration')::int,240),coalesce((p->>'blackout')::int,30)) returning * into q;
  return to_jsonb(q);
 end if;
 if action='join' then
  select * into q from mq_private.quests where code=upper(trim(p->>'code')) for update;
  if not found then raise exception 'Quest code not found'; end if;
  select * into t from mq_private.teams where quest_id=q.id and user_id=u;
  if found then return jsonb_build_object('quest_id',q.id,'team_id',t.id); end if;
  if q.ends_at is not null and nowt>=q.ends_at then raise exception 'Quest has ended'; end if;
  insert into mq_private.teams(quest_id,user_id,name) values(q.id,u,trim(p->>'name')) returning * into t;
  return jsonb_build_object('quest_id',q.id,'team_id',t.id);
 end if;
 qid:=(p->>'quest_id')::uuid;
 if action in ('leader_detail','save_quest','duplicate','save_checkpoint','delete_checkpoint','start','end','publish','review','photo') then
  if not leader then raise exception 'Leader access required'; end if;
  select * into q from mq_private.quests where id=qid and owner=u for update;
  if not found then raise exception 'Quest not found'; end if;
  if action='leader_detail' then
   return jsonb_build_object('quest',to_jsonb(q),'server_now',nowt,
    'checkpoints',(select coalesce(jsonb_agg(to_jsonb(x) order by x.name),'[]') from mq_private.checkpoints x where x.quest_id=q.id),
    'standings',mq_private.standings(q.id),
    'submissions',(select coalesce(jsonb_agg((to_jsonb(x)-'photo')||jsonb_build_object('has_photo',x.photo is not null,'team',tt.name,'checkpoint',cc.name) order by x.submitted_at desc),'[]') from mq_private.submissions x join mq_private.teams tt on tt.id=x.team_id join mq_private.checkpoints cc on cc.id=x.checkpoint_id where tt.quest_id=q.id));
  elsif action='duplicate' then
   insert into mq_private.quests(owner,name,duration_minutes,blackout_minutes) values(u,left(q.name||' (copy)',120),q.duration_minutes,q.blackout_minutes) returning id into qid;
   insert into mq_private.checkpoints(quest_id,name,lat,lng,radius,difficulty,points,kind,question,answers,choices,clue_image,max_attempts)
   select qid,name,lat,lng,radius,difficulty,points,kind,question,answers,choices,clue_image,max_attempts from mq_private.checkpoints where quest_id=q.id;
   return jsonb_build_object('id',qid);
  elsif action='save_quest' then
   if q.starts_at is not null then raise exception 'Quest already started'; end if;
   update mq_private.quests set name=trim(p->>'name'),duration_minutes=(p->>'duration')::int,blackout_minutes=(p->>'blackout')::int where id=q.id;
  elsif action='save_checkpoint' then
   if q.starts_at is not null then raise exception 'Quest already started'; end if;
   cid:=nullif(p->>'id','')::uuid;
   select coalesce(array_agg(trim(v)) filter(where trim(v)<>''),'{}') into answers from jsonb_array_elements_text(coalesce(p->'answers','[]')) v;
   select coalesce(array_agg(trim(v)) filter(where trim(v)<>''),'{}') into choices from jsonb_array_elements_text(coalesce(p->'choices','[]')) v;
   if cid is null then
    insert into mq_private.checkpoints(quest_id,name,lat,lng,radius,difficulty,points,kind,question,answers,choices,clue_image,max_attempts)
    values(q.id,trim(p->>'name'),(p->>'lat')::float8,(p->>'lng')::float8,(p->>'radius')::int,p->>'difficulty',(p->>'points')::int,p->>'kind',trim(p->>'question'),answers,choices,nullif(p->>'image',''),(p->>'attempts')::int) returning id into cid;
   else
    update mq_private.checkpoints x set name=trim(p->>'name'),lat=(p->>'lat')::float8,lng=(p->>'lng')::float8,radius=(p->>'radius')::int,difficulty=p->>'difficulty',points=(p->>'points')::int,kind=p->>'kind',question=trim(p->>'question'),answers=api.answers,choices=api.choices,clue_image=nullif(p->>'image',''),max_attempts=(p->>'attempts')::int where x.id=cid and x.quest_id=q.id;
    if not found then raise exception 'Checkpoint not found'; end if;
   end if;
   return jsonb_build_object('id',cid);
  elsif action='delete_checkpoint' then
   if q.starts_at is not null then raise exception 'Quest already started'; end if;
   delete from mq_private.checkpoints where id=(p->>'id')::uuid and quest_id=q.id;
  elsif action='start' then
   if q.starts_at is not null then raise exception 'Quest already started'; end if;
   if not exists(select 1 from mq_private.checkpoints where quest_id=q.id) then raise exception 'Add a checkpoint first'; end if;
   update mq_private.quests set starts_at=nowt,ends_at=nowt+make_interval(mins=>q.duration_minutes) where id=q.id;
  elsif action='end' then
   if q.starts_at is null or nowt>=q.ends_at then raise exception 'Quest not running'; end if;
   update mq_private.quests set ends_at=nowt where id=q.id;
  elsif action='publish' then
   if q.ends_at is null or nowt<q.ends_at then raise exception 'End quest first'; end if;
   if exists(select 1 from mq_private.submissions x join mq_private.teams tt on tt.id=x.team_id where tt.quest_id=q.id and x.status='pending') then raise exception 'Review all pending submissions first'; end if;
   update mq_private.quests set published=true where id=q.id;
  elsif action in ('review','photo') then
   sid:=(p->>'id')::uuid;
   select x.* into s from mq_private.submissions x join mq_private.teams tt on tt.id=x.team_id where x.id=sid and tt.quest_id=q.id for update of x;
   if not found then raise exception 'Submission not found'; end if;
   if action='photo' then return jsonb_build_object('photo',s.photo); end if;
   if q.published or s.status<>'pending' then raise exception 'Submission not pending'; end if;
   if p->>'decision' not in ('approved','rejected') or p->>'decision' is null then raise exception 'Invalid decision'; end if;
   select * into c from mq_private.checkpoints where id=s.checkpoint_id;
   update mq_private.submissions set status=p->>'decision',points=case when p->>'decision'='approved' then c.points else 0 end,reviewed_at=nowt,note=left(p->>'note',1000) where id=s.id;
  end if;
  return jsonb_build_object('ok',true);
 end if;
 select * into t from mq_private.teams where quest_id=qid and user_id=u;
 if not found then raise exception 'Join quest first'; end if;
 select * into q from mq_private.quests where id=qid;
 if action='player_state' then
  return jsonb_build_object('quest',to_jsonb(q)-'owner','server_now',nowt,'team',to_jsonb(t)-'user_id',
   'score',(select coalesce(sum(points),0) from mq_private.submissions where team_id=t.id),
   'standings',case when q.published or (q.starts_at is not null and nowt<q.ends_at-make_interval(mins=>q.blackout_minutes)) then mq_private.standings(q.id) else null end,
   'checkpoints',case when q.starts_at is null then '[]'::jsonb else (select coalesce(jsonb_agg(jsonb_build_object('id',x.id,'name',x.name,'lat',x.lat,'lng',x.lng,'radius',x.radius,'points',x.points,'difficulty',x.difficulty,'kind',x.kind,'max_attempts',x.max_attempts,'unlocked',exists(select 1 from mq_private.unlocks ul where ul.team_id=t.id and ul.checkpoint_id=x.id),'attempts',(select count(*) from mq_private.submissions ss where ss.team_id=t.id and ss.checkpoint_id=x.id),'status',(select ss.status from mq_private.submissions ss where ss.team_id=t.id and ss.checkpoint_id=x.id order by ss.submitted_at desc limit 1),'note',(select ss.note from mq_private.submissions ss where ss.team_id=t.id and ss.checkpoint_id=x.id order by ss.submitted_at desc limit 1)) order by x.name),'[]') from mq_private.checkpoints x where x.quest_id=q.id) end);
 end if;
 if action not in ('unlock','challenge','submit') then raise exception 'Unknown action'; end if;
 select * into q from mq_private.quests where id=qid for update;
 nowt:=clock_timestamp();
 if q.starts_at is null or nowt<q.starts_at or nowt>=q.ends_at then raise exception 'Quest is not running'; end if;
 cid:=(p->>'id')::uuid;
 select * into c from mq_private.checkpoints where id=cid and quest_id=qid;
 if not found then raise exception 'Checkpoint not found'; end if;
 if action='unlock' then
  plat:=(p->>'lat')::float8; plng:=(p->>'lng')::float8; acc:=(p->>'accuracy')::float8;
  if plat is null or plng is null or acc is null or not (plat between -90 and 90 and plng between -180 and 180 and acc between 0 and greatest(30,c.radius)) then raise exception 'GPS accuracy insufficient; try outdoors'; end if;
  dist:=6371000*2*asin(sqrt(least(1,power(sin(radians(c.lat-plat)/2),2)+cos(radians(plat))*cos(radians(c.lat))*power(sin(radians(c.lng-plng)/2),2))));
  if dist>c.radius then raise exception 'You are % metres away; unlock radius is % metres',round(dist::numeric),c.radius; end if;
  insert into mq_private.unlocks(team_id,checkpoint_id) values(t.id,c.id) on conflict do nothing;
 end if;
 if not exists(select 1 from mq_private.unlocks where team_id=t.id and checkpoint_id=c.id) then raise exception 'Checkpoint locked'; end if;
 if action in ('unlock','challenge') then return to_jsonb(c)-'answers'-'quest_id'; end if;
 if exists(select 1 from mq_private.submissions where team_id=t.id and checkpoint_id=c.id and status in ('approved','pending')) then raise exception 'Already completed or awaiting review'; end if;
 select count(*) into n from mq_private.submissions where team_id=t.id and checkpoint_id=c.id;
 if n>=c.max_attempts then raise exception 'No attempts remaining'; end if;
 a:=nullif(trim(p->>'answer'),''); photo:=nullif(p->>'photo','');
 if c.kind='photo' then
  if photo is null or length(photo)>450000 or photo !~ '^data:image/jpeg;base64,[A-Za-z0-9+/=]+$' then raise exception 'Valid JPEG photo required'; end if;
  st:='pending';
 else
  if a is null or length(a)>4000 then raise exception 'Answer required'; end if;
  photo:=null;
  if c.kind='manual' then st:='pending';
  elsif exists(select 1 from unnest(c.answers) v where lower(trim(v))=lower(a)) then st:='approved'; else st:='incorrect'; end if;
 end if;
 insert into mq_private.submissions(team_id,checkpoint_id,answer,photo,status,points) values(t.id,c.id,a,photo,st,case when st='approved' then c.points else 0 end);
 return jsonb_build_object('status',st,'points',case when st='approved' then c.points else 0 end,'attempts_remaining',c.max_attempts-n-1);
end $$;
revoke all on function mq_private.api(text,jsonb) from public, anon, authenticated;
grant execute on function mq_private.api(text,jsonb) to authenticated;
create function public.mq_api(action text,p jsonb default '{}'::jsonb) returns jsonb language sql security invoker set search_path='' as $$ select mq_private.api(action,p) $$;
revoke all on function public.mq_api(text,jsonb) from public, anon, authenticated;
grant execute on function public.mq_api(text,jsonb) to authenticated;
notify pgrst,'reload schema';
