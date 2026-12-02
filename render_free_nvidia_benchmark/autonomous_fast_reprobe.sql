-- Standard runs may use every genuine 20-minute slot of a seven-day week.
-- Qualification limits and the 7,000-request cap are unchanged.
alter table benchmark_private.runs drop constraint runs_max_batches_check;
alter table benchmark_private.runs add constraint runs_max_batches_check check (max_batches between 1 and 504);
do $migration$ declare d text; begin
 select pg_get_functiondef('benchmark_private.nb_append(text,text,text,jsonb)'::regprocedure) into d;
 if position('then 39 else 3 end' in d)=0 then raise exception 'unexpected append definition'; end if;
 execute replace(d,'then 39 else 3 end','then 520 else 3 end');
end $migration$;
-- Keep the existing active run's data and counters; activation is separate.
