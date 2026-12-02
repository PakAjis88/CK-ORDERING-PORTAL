-- ============================================================================
-- Stock report window: open from the 20th of a month until the END OF THE 4TH of the next month
-- (Malaysia time). Paste into the Supabase SQL Editor and run once. Safe to re-run.
--
--  * Day 20 to the end of the month: open, the report is for THIS month (as before).
--  * Day 1 to 4: open, the report is for the PREVIOUS month (so on 2 Dec outlets can still
--    submit November). This is what reopens November.
--  * Day 5 to 19: closed (as before).
--  * The operator's "Force stock window open" override still works exactly as before.
--  * Reports that are already submitted stay locked (the operator's Reopen button unlocks one).
--  * Dates now follow Malaysia time (kl_today(), from delivery_staff_setup.sql), not the
--    server's UTC date.
-- Undo: supabase/rollback_stock_window_4th.sql
-- ============================================================================

-- Which month is being reported right now?
create or replace function stock_report_month()
returns text
language sql stable security definer set search_path = public as $$
  select case
    when extract(day from kl_today()) <= 4
      then to_char((date_trunc('month', kl_today()) - interval '1 month')::date, 'YYYY-MM')
    else to_char(kl_today(), 'YYYY-MM')
  end;
$$;
grant execute on function stock_report_month() to authenticated;

create or replace function is_stock_window_open()
returns boolean
language sql stable security definer set search_path = public as $$
  select extract(day from kl_today()) >= 20
    or extract(day from kl_today()) <= 4
    or coalesce(
         (select (value->>'enabled')::boolean from app_settings where key = 'stock_window_override'),
         false
       );
$$;
grant execute on function is_stock_window_open() to authenticated;

-- Outlet: submit this reporting month's stock report. Only change from the previous version:
-- the month comes from stock_report_month() instead of today's calendar month.
create or replace function submit_stock_report(p_lines jsonb)
returns stock_reports
language plpgsql security definer set search_path = public as $$
declare
  v_outlet_id uuid := my_outlet_id();
  v_month char(7) := stock_report_month();
  v_report stock_reports;
  v_line jsonb;
begin
  if v_outlet_id is null then
    raise exception 'Only an outlet user can submit a stock report';
  end if;
  if not is_stock_window_open() then
    raise exception 'Stock reporting window is closed';
  end if;
  if p_lines is null or jsonb_array_length(p_lines) = 0 then
    raise exception 'Stock report must have at least one line';
  end if;
  if exists (select 1 from stock_reports where outlet_id = v_outlet_id and report_month = v_month) then
    raise exception 'Stock report already submitted for this month — ask your operator to reopen it';
  end if;

  insert into stock_reports (outlet_id, report_month, submitted_by)
  values (v_outlet_id, v_month, auth.uid())
  on conflict (outlet_id, report_month) do update
    set submitted_at = now(), submitted_by = excluded.submitted_by
  returning * into v_report;

  delete from stock_report_lines where stock_report_id = v_report.id;

  for v_line in select * from jsonb_array_elements(p_lines)
  loop
    insert into stock_report_lines (
      stock_report_id, product_id, qty_on_hand, nearest_expiry, qty_on_hand_2, nearest_expiry_2
    )
    values (
      v_report.id,
      (v_line->>'product_id')::uuid,
      (v_line->>'qty_on_hand')::integer,
      nullif(v_line->>'nearest_expiry', '')::date,
      (v_line->>'qty_on_hand_2')::integer,
      nullif(v_line->>'nearest_expiry_2', '')::date
    );
  end loop;

  return v_report;
end;
$$;
grant execute on function submit_stock_report(jsonb) to authenticated;
