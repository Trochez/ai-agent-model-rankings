-- Worker authentication hardening. Scheduler still uses its private token verifier.
alter table benchmark_private.config add column worker_uid uuid;
create or replace function benchmark_private.verify_worker(p_token text) returns void
language plpgsql security definer set search_path=pg_catalog,benchmark_private as $$
begin
 if auth.uid() is null or not exists(select 1 from benchmark_private.config
 where singleton and worker_uid=auth.uid()) then raise exception 'unauthorized worker'; end if;
 perform benchmark_private.verify_token(p_token);
end $$;
revoke all on function benchmark_private.verify_worker(text) from public,anon,authenticated;
grant usage on schema benchmark_private to authenticated;
revoke all on all tables in schema benchmark_private from public,anon,authenticated;
revoke all on function public.nb_claim(text,text,text) from public,anon,authenticated;
alter function public.nb_claim(text,text,text) set schema benchmark_private;
-- Replace only the verifier in the known, existing function definition.
do $rewrite$ declare definition text; begin
 select pg_get_functiondef('benchmark_private.nb_claim(text,text,text)'::regprocedure) into definition;
 if position('perform benchmark_private.verify_token(p_token);' in definition)=0 then
 raise exception 'unexpected function body'; end if;
 execute replace(definition,'perform benchmark_private.verify_token(p_token);','perform benchmark_private.verify_worker(p_token);');
end $rewrite$;
revoke all on function benchmark_private.nb_claim(text,text,text) from public,anon,authenticated;
grant execute on function benchmark_private.nb_claim(text,text,text) to authenticated;
create function public.nb_claim(p_token text,p_run text,p_lease text) returns jsonb
language sql security invoker set search_path='' as $wrapper$
 select benchmark_private.nb_claim(p_token,p_run,p_lease);
$wrapper$;
revoke all on function public.nb_claim(text,text,text) from public,anon,authenticated;
grant execute on function public.nb_claim(text,text,text) to authenticated;
revoke all on function public.nb_reserve(text,text,text) from public,anon,authenticated;
alter function public.nb_reserve(text,text,text) set schema benchmark_private;
-- Replace only the verifier in the known, existing function definition.
do $rewrite$ declare definition text; begin
 select pg_get_functiondef('benchmark_private.nb_reserve(text,text,text)'::regprocedure) into definition;
 if position('perform benchmark_private.verify_token(p_token);' in definition)=0 then
 raise exception 'unexpected function body'; end if;
 execute replace(definition,'perform benchmark_private.verify_token(p_token);','perform benchmark_private.verify_worker(p_token);');
end $rewrite$;
revoke all on function benchmark_private.nb_reserve(text,text,text) from public,anon,authenticated;
grant execute on function benchmark_private.nb_reserve(text,text,text) to authenticated;
create function public.nb_reserve(p_token text,p_run text,p_lease text) returns integer
language sql security invoker set search_path='' as $wrapper$
 select benchmark_private.nb_reserve(p_token,p_run,p_lease);
$wrapper$;
revoke all on function public.nb_reserve(text,text,text) from public,anon,authenticated;
grant execute on function public.nb_reserve(text,text,text) to authenticated;
revoke all on function public.nb_append(text,text,text,jsonb) from public,anon,authenticated;
alter function public.nb_append(text,text,text,jsonb) set schema benchmark_private;
-- Replace only the verifier in the known, existing function definition.
do $rewrite$ declare definition text; begin
 select pg_get_functiondef('benchmark_private.nb_append(text,text,text,jsonb)'::regprocedure) into definition;
 if position('perform benchmark_private.verify_token(p_token);' in definition)=0 then
 raise exception 'unexpected function body'; end if;
 execute replace(definition,'perform benchmark_private.verify_token(p_token);','perform benchmark_private.verify_worker(p_token);');
end $rewrite$;
revoke all on function benchmark_private.nb_append(text,text,text,jsonb) from public,anon,authenticated;
grant execute on function benchmark_private.nb_append(text,text,text,jsonb) to authenticated;
create function public.nb_append(p_token text,p_run text,p_lease text,p_event jsonb) returns boolean
language sql security invoker set search_path='' as $wrapper$
 select benchmark_private.nb_append(p_token,p_run,p_lease,p_event);
$wrapper$;
revoke all on function public.nb_append(text,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.nb_append(text,text,text,jsonb) to authenticated;
revoke all on function public.nb_read_events(text,text,text,integer) from public,anon,authenticated;
alter function public.nb_read_events(text,text,text,integer) set schema benchmark_private;
-- Replace only the verifier in the known, existing function definition.
do $rewrite$ declare definition text; begin
 select pg_get_functiondef('benchmark_private.nb_read_events(text,text,text,integer)'::regprocedure) into definition;
 if position('perform benchmark_private.verify_token(p_token);' in definition)=0 then
 raise exception 'unexpected function body'; end if;
 execute replace(definition,'perform benchmark_private.verify_token(p_token);','perform benchmark_private.verify_worker(p_token);');
end $rewrite$;
revoke all on function benchmark_private.nb_read_events(text,text,text,integer) from public,anon,authenticated;
grant execute on function benchmark_private.nb_read_events(text,text,text,integer) to authenticated;
create function public.nb_read_events(p_token text,p_run text,p_lease text,p_offset integer) returns jsonb
language sql security invoker set search_path='' as $wrapper$
 select benchmark_private.nb_read_events(p_token,p_run,p_lease,p_offset);
$wrapper$;
revoke all on function public.nb_read_events(text,text,text,integer) from public,anon,authenticated;
grant execute on function public.nb_read_events(text,text,text,integer) to authenticated;
revoke all on function public.nb_finish(text,text,text,text,jsonb) from public,anon,authenticated;
alter function public.nb_finish(text,text,text,text,jsonb) set schema benchmark_private;
-- Replace only the verifier in the known, existing function definition.
do $rewrite$ declare definition text; begin
 select pg_get_functiondef('benchmark_private.nb_finish(text,text,text,text,jsonb)'::regprocedure) into definition;
 if position('perform benchmark_private.verify_token(p_token);' in definition)=0 then
 raise exception 'unexpected function body'; end if;
 execute replace(definition,'perform benchmark_private.verify_token(p_token);','perform benchmark_private.verify_worker(p_token);');
end $rewrite$;
revoke all on function benchmark_private.nb_finish(text,text,text,text,jsonb) from public,anon,authenticated;
grant execute on function benchmark_private.nb_finish(text,text,text,text,jsonb) to authenticated;
create function public.nb_finish(p_token text,p_run text,p_lease text,p_status text,p_summary jsonb) returns text
language sql security invoker set search_path='' as $wrapper$
 select benchmark_private.nb_finish(p_token,p_run,p_lease,p_status,p_summary);
$wrapper$;
revoke all on function public.nb_finish(text,text,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.nb_finish(text,text,text,text,jsonb) to authenticated;
-- The worker must have a bound auth UUID and the shared token. No anonymous RPCs.
