-- Enable only after the worker supporting supplement_plan is deployed.
create or replace function benchmark_private.tick()
returns bigint language plpgsql set search_path to 'pg_catalog','benchmark_private' as $body$
begin
 perform benchmark_private.promote_qualified_run();
 perform benchmark_private.queue_supplement();
 return benchmark_private.dispatch_due();
end $body$;
