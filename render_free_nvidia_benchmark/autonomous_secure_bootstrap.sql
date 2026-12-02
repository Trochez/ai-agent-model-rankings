-- Dedicated benchmark project only: restrict the network extension to database administrators.
revoke usage on schema net from public, anon, authenticated;
revoke execute on all functions in schema net from public, anon, authenticated;
revoke all on all tables in schema net from public, anon, authenticated;
revoke execute on function public.rls_auto_enable() from public, anon, authenticated;
-- Secret stays in Vault. This function never returns the secret or its digest.
create or replace function benchmark_private.bind_worker(p_email text)
returns boolean language plpgsql security invoker set search_path=pg_catalog as $$
declare u uuid; secret_value text;
begin
 if exists(select 1 from benchmark_private.runs where status in ('queued','running')) then
 raise exception 'cannot change worker while a run is active'; end if;
 select id into strict u from auth.users where lower(email)=lower(p_email)
 and email_confirmed_at is not null and role='authenticated'
 and (banned_until is null or banned_until <= clock_timestamp());
 select decrypted_secret into strict secret_value from vault.decrypted_secrets where name='nvidia_dispatch_token';
 if secret_value !~ '^[a-fA-F0-9]{64}$' then raise exception 'dispatch token must be 64 hexadecimal characters'; end if;
 insert into benchmark_private.config(singleton,token_sha256,worker_uid)
 values(true,encode(sha256(convert_to(secret_value,'UTF8')),'hex'),u)
 on conflict(singleton) do update set token_sha256=excluded.token_sha256,worker_uid=excluded.worker_uid;
 return true;
end $$;
revoke all on function benchmark_private.bind_worker(text) from public,anon,authenticated;
-- Cron is installed separately only once. No pending work means no HTTP request.
