CREATE OR REPLACE FUNCTION mq_private.api(action text, p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
 if action in ('leader_detail','save_quest','duplicate','save_checkpoint','delete_checkpoint','start','end','publish','review','photo','delete_quest') then
  if not leader then raise exception 'Leader access required'; end if;
  select * into q from mq_private.quests where id=qid and owner=u for update;
  if not found then raise exception 'Quest not found'; end if;
  if action='leader_detail' then
   return jsonb_build_object('quest',to_jsonb(q),'server_now',nowt,
    'checkpoints',(select coalesce(jsonb_agg(to_jsonb(x) order by x.name),'[]') from mq_private.checkpoints x where x.quest_id=q.id),
    'standings',mq_private.standings(q.id),
    'submissions',(select coalesce(jsonb_agg((to_jsonb(x)-'photo')||jsonb_build_object('has_photo',x.photo is not null,'team',tt.name,'checkpoint',cc.name) order by x.submitted_at desc),'[]') from mq_private.submissions x join mq_private.teams tt on tt.id=x.team_id join mq_private.checkpoints cc on cc.id=x.checkpoint_id where tt.quest_id=q.id));
  elsif action='delete_quest' then
   if q.starts_at is not null and (q.ends_at is null or clock_timestamp()<q.ends_at) then raise exception 'End the quest before deleting it'; end if;
   if p->>'confirm_code' is distinct from q.code then raise exception 'Enter the quest code to confirm deletion'; end if;
   delete from mq_private.quests where id=q.id and owner=u;
   return jsonb_build_object('ok',true);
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
end $function$;
