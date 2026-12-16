-- Run the rental-notify edge function once a day: 07:05 UTC, which is 09:05
-- in Cyprus in winter and 10:05 in summer. The function needs no credential
-- (see its header), so the call carries none.
create extension if not exists pg_net;
create extension if not exists pg_cron;

select cron.schedule(
  'rental-notify-daily',
  '5 7 * * *',
  $$ select net.http_post(
       url := 'https://fwkchszqkosjyesmsvlj.supabase.co/functions/v1/rental-notify',
       headers := '{"Content-Type": "application/json"}'::jsonb,
       body := '{}'::jsonb,
       timeout_milliseconds := 60000) $$
);
