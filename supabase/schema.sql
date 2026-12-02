-- ============================================================================
-- CK Products Ordering Portal — Supabase schema (revision 2)
-- Companion to MIGRATION_BRIEF.md.
--
-- Revision 2 changes vs the original draft (see chat history / PR notes):
--   - All writes to orders/order_lines/delivery_batches/stock_reports/
--     stock_report_lines now happen ONLY through SECURITY DEFINER RPC
--     functions (place_order, edit_order, cancel_order, record_delivery,
--     submit_stock_report, ...). Tables carry SELECT-only RLS policies for
--     outlet/operator roles — there is no direct INSERT/UPDATE/DELETE policy
--     for any client role, so a modified frontend cannot bypass the 3-day
--     edit window, the delivery-lock rule, or the reorder flow by calling
--     the REST table endpoints directly. Business rules live in one place.
--   - is_operator()/my_outlet_id() are now SECURITY DEFINER with a fixed
--     search_path — avoids the self-referencing-RLS footgun on
--     user_profiles and is the standard safe pattern for this in Supabase.
--   - order_number_counters + next_order_no(): atomic, concurrency-safe
--     CK-YYMM-### numbering (insert ... on conflict do update is a single
--     row-locking statement, safe if two outlets order at the same instant).
--   - orders.is_reorder boolean added (instead of detecting "is this a
--     reorder" by checking if `note` is non-empty) — robust regardless of
--     UI language, used by the operator badge and the PDF's reorder flag.
--   - app_settings table + is_stock_window_open()/set_stock_window_override()
--     replace the prototype's public "preview" checkbox with a real
--     admin-only override (brief section 9.5).
--
-- Still a draft — review before applying to the real Supabase project.
-- ============================================================================

create extension if not exists "pgcrypto"; -- for gen_random_uuid()

-- ---------------------------------------------------------------------------
-- outlets
-- ---------------------------------------------------------------------------
create table outlets (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,        -- e.g. 'MBG001'
  name          text not null,                -- e.g. 'MBG Putra Heights'
  active        boolean not null default true,
  created_at    timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- products
-- ---------------------------------------------------------------------------
create table products (
  id                 uuid primary key default gen_random_uuid(),
  code               text unique not null,     -- e.g. 'P01'
  name               text not null,
  category           smallint not null check (category in (1, 2)), -- 1=Dry & Nuts, 2=Funfruits
  unit_price         numeric(10,2) not null,
  units_per_carton   integer not null check (units_per_carton > 0),
  active             boolean not null default true,
  photo_url          text,
  display_order      smallint,                 -- category-grouped display order across the app
  product_line       text,                     -- finished-product line (e.g. Nuttybites); free text
  created_at         timestamptz not null default now()
);

-- carton price is derived, kept as a generated column for convenience
alter table products
  add column carton_price numeric(10,2)
  generated always as (unit_price * units_per_carton) stored;

-- ---------------------------------------------------------------------------
-- orders
-- ---------------------------------------------------------------------------
create table orders (
  id               uuid primary key default gen_random_uuid(),
  order_no         text unique not null,       -- 'CK-YYMM-###'
  outlet_id        uuid not null references outlets(id),
  order_date       date not null default current_date,
  cancelled        boolean not null default false,
  is_reorder       boolean not null default false,
  note             text,                       -- freeform, e.g. reorder reason
  completed_date   date,                       -- set when fully delivered
  total            numeric(12,2) not null default 0,  -- denormalized sum of line values, maintained by RPCs
  created_at       timestamptz not null default now(),
  created_by       uuid references auth.users(id)
);

create index idx_orders_outlet on orders(outlet_id);
create index idx_orders_date on orders(order_date);

-- 30-day rolling due date, derived per order (not stored — compute in queries/app):
--   due_date = order_date + interval '30 days'

-- ---------------------------------------------------------------------------
-- order_lines
-- price fields are SNAPSHOTS at time of ordering — never join back to
-- products.unit_price for historical value, always read these columns.
-- Written only by place_order()/edit_order() below.
-- ---------------------------------------------------------------------------
create table order_lines (
  id                        uuid primary key default gen_random_uuid(),
  order_id                  uuid not null references orders(id) on delete cascade,
  product_id                uuid not null references products(id),
  cartons_ordered           integer not null,       -- 0 only for is_extra lines (buffer item not on the order)
  is_extra                  boolean not null default false,
  unit_price_snapshot       numeric(10,2) not null,
  units_per_carton_snapshot integer not null,
  carton_price_snapshot     numeric(10,2) not null,
  line_value                numeric(12,2) not null, -- cartons_ordered * carton_price_snapshot
  created_at                timestamptz not null default now(),
  constraint order_lines_ordered_or_extra_check
    check (cartons_ordered > 0 or (is_extra and cartons_ordered = 0))
);

create index idx_order_lines_order on order_lines(order_id);
create index idx_order_lines_product on order_lines(product_id);

-- ---------------------------------------------------------------------------
-- delivery_batches
-- Up to 2 normal batches per order line in the UI (batch_no 1,2), plus any
-- number of buffer batches (is_buffer, batch_no 3+) from record_buffer_delivery().
-- Written only by record_delivery() below.
-- ---------------------------------------------------------------------------
create table delivery_batches (
  id             uuid primary key default gen_random_uuid(),
  order_line_id  uuid not null references order_lines(id) on delete cascade,
  batch_no       smallint not null check (batch_no >= 1), -- 1,2 = normal batches; 3+ = buffer batches
  is_buffer      boolean not null default false,       -- created by record_buffer_delivery()
  qty            integer not null check (qty > 0),
  expiry_date    date,
  delivered_date date not null default current_date, -- real physical delivery date, operator-entered
  recorded_at    timestamptz not null default now(),
  recorded_by    uuid references auth.users(id),
  unique (order_line_id, batch_no)
);

create index idx_delivery_batches_line on delivery_batches(order_line_id);

-- Delivered qty per order line is computed client-side (lineDelivered in
-- src/lib/orderStatus.js). A view for it was removed: views bypass RLS, so
-- it exposed delivery data to anonymous callers (supabase/fix_order_line_delivered_view.sql).

-- ---------------------------------------------------------------------------
-- stock_reports  (one per outlet per month)
-- Written only by submit_stock_report() below.
-- ---------------------------------------------------------------------------
create table stock_reports (
  id             uuid primary key default gen_random_uuid(),
  outlet_id      uuid not null references outlets(id),
  report_month   char(7) not null,             -- 'YYYY-MM'
  submitted_at   timestamptz not null default now(),
  submitted_by   uuid references auth.users(id),
  unique (outlet_id, report_month)              -- resubmission replaces, doesn't duplicate
);

create index idx_stock_reports_month on stock_reports(report_month);

-- ---------------------------------------------------------------------------
-- stock_report_lines
-- Single nearest-expiry date per product per report (FIFO encouragement).
-- ---------------------------------------------------------------------------
create table stock_report_lines (
  id                uuid primary key default gen_random_uuid(),
  stock_report_id   uuid not null references stock_reports(id) on delete cascade,
  product_id        uuid not null references products(id),
  qty_on_hand       integer not null check (qty_on_hand >= 0),  -- single units
  nearest_expiry    date,
  qty_on_hand_2     integer check (qty_on_hand_2 >= 0),         -- optional 2nd batch
  nearest_expiry_2  date,
  unique (stock_report_id, product_id)
);

-- ---------------------------------------------------------------------------
-- user_profiles
-- Links a Supabase Auth user to either an outlet (outlet role) or marks them
-- as operator/admin. Keep auth.users itself untouched; extend via this table.
-- Rows are created by the outlet-provisioning seed script (using the
-- service-role key, which bypasses RLS) — there is no client-facing INSERT
-- policy for v1.
-- ---------------------------------------------------------------------------
create table user_profiles (
  id                     uuid primary key references auth.users(id) on delete cascade,
  role                   text not null check (role in ('outlet', 'operator', 'admin', 'halal', 'delivery')),
  outlet_id              uuid references outlets(id),   -- required when role = 'outlet'
  full_name              text,
  security_question      text,           -- self-service password recovery (no outbound email configured)
  security_answer_hash   text,           -- pgcrypto bcrypt hash, never the plaintext answer
  security_fail_count    integer not null default 0,
  security_locked_until  timestamptz,
  created_at             timestamptz not null default now(),
  constraint outlet_role_requires_outlet
    check (role <> 'outlet' or outlet_id is not null)
);

-- ---------------------------------------------------------------------------
-- order_number_counters
-- Backs next_order_no() below — one row per 'YYMM', atomically incremented.
-- ---------------------------------------------------------------------------
create table order_number_counters (
  month_key   char(4) primary key,   -- 'YYMM'
  next_seq    integer not null default 1
);

-- ---------------------------------------------------------------------------
-- app_settings
-- Small key/value table for admin-only settings. First use: the stock
-- reporting window override (brief section 9.5) — replaces the prototype's
-- public "preview" checkbox. Read via is_stock_window_open(), written via
-- set_stock_window_override(); the table itself is never exposed directly.
-- ---------------------------------------------------------------------------
create table app_settings (
  key          text primary key,
  value        jsonb not null,
  updated_at   timestamptz not null default now(),
  updated_by   uuid references auth.users(id)
);

-- ============================================================================
-- Row Level Security
-- ============================================================================

alter table outlets enable row level security;
alter table products enable row level security;
alter table orders enable row level security;
alter table order_lines enable row level security;
alter table delivery_batches enable row level security;
alter table stock_reports enable row level security;
alter table stock_report_lines enable row level security;
alter table user_profiles enable row level security;
alter table order_number_counters enable row level security; -- no policies: no client access at all
alter table app_settings enable row level security;          -- no policies: no client access at all

-- Helper: is the current user an operator/admin?
-- SECURITY DEFINER so this doesn't re-trigger RLS on user_profiles when
-- evaluated from within a user_profiles policy.
create or replace function is_operator()
returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from user_profiles
    where id = auth.uid() and role in ('operator', 'admin', 'halal')
  );
$$;

-- Helper: current user's own outlet_id, if any
create or replace function my_outlet_id()
returns uuid
language sql stable security definer set search_path = public as $$
  select outlet_id from user_profiles where id = auth.uid();
$$;

grant execute on function is_operator() to authenticated;
grant execute on function my_outlet_id() to authenticated;

-- Products & outlets: readable by any authenticated user, no client writes in v1
create policy "read products" on products for select using (auth.role() = 'authenticated');
create policy "read outlets" on outlets for select using (auth.role() = 'authenticated');

-- Orders: SELECT only. All writes go through the RPC functions below.
create policy "read own orders" on orders for select
  using (is_operator() or outlet_id = my_outlet_id());

create policy "order_lines follow parent order" on order_lines for select
  using (exists (select 1 from orders o where o.id = order_id
                 and (is_operator() or o.outlet_id = my_outlet_id())));

create policy "delivery_batches follow parent order" on delivery_batches for select
  using (is_operator() or exists (
    select 1 from order_lines ol join orders o on o.id = ol.order_id
    where ol.id = order_line_id and o.outlet_id = my_outlet_id()
  ));

create policy "stock_reports own outlet" on stock_reports for select
  using (is_operator() or outlet_id = my_outlet_id());

create policy "stock_report_lines follow parent" on stock_report_lines for select
  using (exists (select 1 from stock_reports sr where sr.id = stock_report_id
                 and (is_operator() or sr.outlet_id = my_outlet_id())));

create policy "user reads own profile" on user_profiles for select
  using (id = auth.uid() or is_operator());

-- ============================================================================
-- RPC functions — the only way client roles mutate orders/deliveries/stock.
-- All are SECURITY DEFINER (bypass RLS internally, since they do their own
-- authorization + business-rule checks against auth.uid()).
-- ============================================================================

-- Atomically reserve the next CK-YYMM-### number for a given order date.
-- Internal helper, only ever called from place_order() below — not a
-- client-facing RPC, so PUBLIC's default execute grant must be revoked
-- (every other function here is either explicitly granted to `authenticated`
-- or does its own auth.uid() check; this one has neither on its own, so the
-- revoke is what keeps it from being callable directly, including anonymously).
create or replace function next_order_no(p_order_date date)
returns text
language plpgsql security definer set search_path = public as $$
declare
  v_month_key char(4) := to_char(p_order_date, 'YYMM');
  v_seq integer;
begin
  insert into order_number_counters (month_key, next_seq)
  values (v_month_key, 2)
  on conflict (month_key) do update set next_seq = order_number_counters.next_seq + 1
  returning next_seq - 1 into v_seq;
  return 'CK-' || v_month_key || '-' || lpad(v_seq::text, 3, '0');
end;
$$;

-- Supabase grants execute to anon/authenticated directly on function
-- creation (separate from the PUBLIC pseudo-role) — all three must be
-- revoked explicitly, or anon/authenticated keep their own grant regardless.
revoke execute on function next_order_no(date) from public, anon, authenticated;

-- Place a new order (or a reorder) for the caller's own outlet.
-- p_lines: jsonb array of {"product_id": uuid, "cartons": integer}
create or replace function place_order(p_lines jsonb, p_is_reorder boolean default false)
returns orders
language plpgsql security definer set search_path = public as $$
declare
  v_outlet_id uuid := my_outlet_id();
  v_order orders;
  v_order_no text;
  v_line jsonb;
  v_product products%rowtype;
  v_cartons integer;
  v_carton_price numeric(10,2);
  v_line_value numeric(12,2);
  v_total numeric(12,2) := 0;
begin
  if v_outlet_id is null then
    raise exception 'Only an outlet user can place an order';
  end if;
  if p_lines is null or jsonb_array_length(p_lines) = 0 then
    raise exception 'Order must have at least one line';
  end if;

  v_order_no := next_order_no(current_date);

  insert into orders (order_no, outlet_id, order_date, is_reorder, note, created_by)
  values (
    v_order_no, v_outlet_id, current_date, p_is_reorder,
    case when p_is_reorder then 'Re-order — items not yet received' else null end,
    auth.uid()
  )
  returning * into v_order;

  for v_line in select * from jsonb_array_elements(p_lines)
  loop
    v_cartons := (v_line->>'cartons')::integer;
    if v_cartons is null or v_cartons <= 0 then
      raise exception 'Invalid cartons for line %', v_line;
    end if;

    select * into v_product from products
      where id = (v_line->>'product_id')::uuid and active;
    if not found then
      raise exception 'Unknown or inactive product %', v_line->>'product_id';
    end if;

    v_carton_price := v_product.unit_price * v_product.units_per_carton;
    v_line_value := v_carton_price * v_cartons;
    v_total := v_total + v_line_value;

    insert into order_lines (
      order_id, product_id, cartons_ordered,
      unit_price_snapshot, units_per_carton_snapshot, carton_price_snapshot, line_value
    ) values (
      v_order.id, v_product.id, v_cartons,
      v_product.unit_price, v_product.units_per_carton, v_carton_price, v_line_value
    );
  end loop;

  update orders set total = v_total where id = v_order.id returning * into v_order;
  return v_order;
end;
$$;

-- Edit a pending order's lines. Only allowed within the 3-day window and
-- only while nothing has been delivered against it yet (brief section 6.3).
create or replace function edit_order(p_order_id uuid, p_lines jsonb)
returns orders
language plpgsql security definer set search_path = public as $$
declare
  v_outlet_id uuid := my_outlet_id();
  v_order orders;
  v_line jsonb;
  v_product products%rowtype;
  v_cartons integer;
  v_carton_price numeric(10,2);
  v_line_value numeric(12,2);
  v_total numeric(12,2) := 0;
  v_delivered integer;
begin
  select * into v_order from orders where id = p_order_id;
  if not found then raise exception 'Order not found'; end if;
  if v_outlet_id is null or v_order.outlet_id <> v_outlet_id then
    raise exception 'Not your order';
  end if;
  if v_order.cancelled then raise exception 'Order is cancelled'; end if;
  if current_date - v_order.order_date > 3 then
    raise exception 'Edit window (3 days) has passed';
  end if;

  select coalesce(sum(db.qty), 0) into v_delivered
    from delivery_batches db join order_lines ol on ol.id = db.order_line_id
    where ol.order_id = p_order_id;
  if v_delivered > 0 then
    raise exception 'Order already has deliveries recorded and can no longer be edited';
  end if;
  if p_lines is null or jsonb_array_length(p_lines) = 0 then
    raise exception 'Order must have at least one line';
  end if;

  delete from order_lines where order_id = p_order_id;

  for v_line in select * from jsonb_array_elements(p_lines)
  loop
    v_cartons := (v_line->>'cartons')::integer;
    if v_cartons is null or v_cartons <= 0 then
      raise exception 'Invalid cartons for line %', v_line;
    end if;

    select * into v_product from products
      where id = (v_line->>'product_id')::uuid and active;
    if not found then
      raise exception 'Unknown or inactive product %', v_line->>'product_id';
    end if;

    v_carton_price := v_product.unit_price * v_product.units_per_carton;
    v_line_value := v_carton_price * v_cartons;
    v_total := v_total + v_line_value;

    insert into order_lines (
      order_id, product_id, cartons_ordered,
      unit_price_snapshot, units_per_carton_snapshot, carton_price_snapshot, line_value
    ) values (
      p_order_id, v_product.id, v_cartons,
      v_product.unit_price, v_product.units_per_carton, v_carton_price, v_line_value
    );
  end loop;

  update orders set total = v_total where id = p_order_id returning * into v_order;
  return v_order;
end;
$$;

-- Cancel a pending order. Same 3-day / no-deliveries gating as edit_order().
create or replace function cancel_order(p_order_id uuid)
returns orders
language plpgsql security definer set search_path = public as $$
declare
  v_outlet_id uuid := my_outlet_id();
  v_order orders;
  v_delivered integer;
begin
  select * into v_order from orders where id = p_order_id;
  if not found then raise exception 'Order not found'; end if;
  if v_outlet_id is null or v_order.outlet_id <> v_outlet_id then
    raise exception 'Not your order';
  end if;
  if v_order.cancelled then raise exception 'Order already cancelled'; end if;
  if current_date - v_order.order_date > 3 then
    raise exception 'Edit window (3 days) has passed';
  end if;

  select coalesce(sum(db.qty), 0) into v_delivered
    from delivery_batches db join order_lines ol on ol.id = db.order_line_id
    where ol.order_id = p_order_id;
  if v_delivered > 0 then
    raise exception 'Order already has deliveries recorded and can no longer be cancelled';
  end if;

  update orders set cancelled = true where id = p_order_id returning * into v_order;
  return v_order;
end;
$$;

-- Internal helper: re-price every line, re-total the order, recompute completion.
-- Complete only when EVERY line has delivered >= ordered.
create or replace function recompute_order(p_order_id uuid)
returns orders
language plpgsql security definer set search_path = public as $$
declare
  v_order orders;
  v_all_full boolean;
  v_completed date;
begin
  update order_lines ol
    set line_value = greatest(
          ol.cartons_ordered,
          coalesce((select sum(db.qty) from delivery_batches db where db.order_line_id = ol.id), 0)
        ) * ol.carton_price_snapshot
    where ol.order_id = p_order_id;

  select not exists (
    select 1 from order_lines ol
    where ol.order_id = p_order_id
      and coalesce((select sum(db.qty) from delivery_batches db where db.order_line_id = ol.id), 0) < ol.cartons_ordered
  ) into v_all_full;

  -- The order was completed on the day its LAST ordered line reached the ordered quantity.
  -- Extra cartons delivered afterwards (buffer, Dihantar Lebih) must not move that date.
  select max(line_done) into v_completed
  from (
    select (
      select min(x.d) from (
        select db.delivered_date d,
               sum(db.qty) over (order by db.delivered_date, db.batch_no rows unbounded preceding) cum
        from delivery_batches db where db.order_line_id = ol.id
      ) x
      where x.cum >= ol.cartons_ordered
    ) as line_done
    from order_lines ol
    where ol.order_id = p_order_id and ol.cartons_ordered > 0
  ) t;

  update orders
    set total = coalesce((select sum(line_value) from order_lines where order_id = p_order_id), 0),
        -- an order with no ordered lines (auto-created for a delivery without an order) completes on its delivery day
        completed_date = case when v_all_full then coalesce(v_completed, (
                               select max(db.delivered_date) from delivery_batches db
                               join order_lines ol on ol.id = db.order_line_id where ol.order_id = p_order_id
                             )) else null end
    where id = p_order_id
    returning * into v_order;

  return v_order;
end;
$$;
revoke execute on function recompute_order(uuid) from public, anon, authenticated;

-- Operator: record delivery batches for an order's lines and recompute
-- completed_date. p_lines: jsonb array of
-- {"order_line_id": uuid, "batch1_qty": int, "batch1_expiry": date|null,
--  "batch1_delivered_date": date|null, "batch2_qty": int,
--  "batch2_expiry": date|null, "batch2_delivered_date": date|null}
-- A line may be delivered MORE than ordered ("Dihantar Lebih"); extra is
-- derived (delivered - cartons_ordered), nothing is stored for it.
-- delivered_date defaults to current_date if omitted/blank, and must fall
-- within [order_date, current_date]. completed_date is recomputed as
-- max(delivered_date) across the order's batches every call (not frozen on
-- first completion) — deliveries stay editable after completion (both
-- batches unlock once a line is fully delivered), so the completion date
-- must track corrections to it.
create or replace function record_delivery(p_order_id uuid, p_lines jsonb)
returns orders
language plpgsql security definer set search_path = public as $$
declare
  v_order orders;
  v_line jsonb;
  v_ol order_lines%rowtype;
  v_q1 integer; v_q2 integer;
  v_e1 date; v_e2 date;
  v_dd1 date; v_dd2 date;
begin
  if not is_operator() then
    raise exception 'Only operators can record deliveries';
  end if;

  select * into v_order from orders where id = p_order_id;
  if not found then raise exception 'Order not found'; end if;
  if v_order.cancelled then raise exception 'Cannot record delivery on a cancelled order'; end if;

  for v_line in select * from jsonb_array_elements(p_lines)
  loop
    select * into v_ol from order_lines
      where id = (v_line->>'order_line_id')::uuid and order_id = p_order_id;
    if not found then
      raise exception 'Order line % is not part of this order', v_line->>'order_line_id';
    end if;

    v_q1 := greatest(0, coalesce((v_line->>'batch1_qty')::integer, 0));
    v_q2 := greatest(0, coalesce((v_line->>'batch2_qty')::integer, 0));
    v_e1 := nullif(v_line->>'batch1_expiry', '')::date;
    v_e2 := nullif(v_line->>'batch2_expiry', '')::date;
    v_dd1 := coalesce(nullif(v_line->>'batch1_delivered_date', '')::date, current_date);
    v_dd2 := coalesce(nullif(v_line->>'batch2_delivered_date', '')::date, current_date);

    if v_q1 > 0 and (v_dd1 < v_order.order_date or v_dd1 > current_date) then
      raise exception 'Batch 1 delivered date for line % must be between the order date and today', v_ol.id;
    end if;
    if v_q2 > 0 and (v_dd2 < v_order.order_date or v_dd2 > current_date) then
      raise exception 'Batch 2 delivered date for line % must be between the order date and today', v_ol.id;
    end if;

    if v_q1 > 0 then
      insert into delivery_batches (order_line_id, batch_no, qty, expiry_date, delivered_date, recorded_by)
      values (v_ol.id, 1, v_q1, v_e1, v_dd1, auth.uid())
      on conflict (order_line_id, batch_no) do update
        set qty = excluded.qty, expiry_date = excluded.expiry_date,
            delivered_date = excluded.delivered_date,
            recorded_at = now(), recorded_by = excluded.recorded_by;
    else
      delete from delivery_batches where order_line_id = v_ol.id and batch_no = 1;
    end if;

    if v_q2 > 0 then
      insert into delivery_batches (order_line_id, batch_no, qty, expiry_date, delivered_date, recorded_by)
      values (v_ol.id, 2, v_q2, v_e2, v_dd2, auth.uid())
      on conflict (order_line_id, batch_no) do update
        set qty = excluded.qty, expiry_date = excluded.expiry_date,
            delivered_date = excluded.delivered_date,
            recorded_at = now(), recorded_by = excluded.recorded_by;
    else
      delete from delivery_batches where order_line_id = v_ol.id and batch_no = 2;
    end if;
  end loop;

  -- an extra line left with no deliveries at all is just clutter
  delete from order_lines ol
    where ol.order_id = p_order_id and ol.is_extra
      and not exists (select 1 from delivery_batches db where db.order_line_id = ol.id);

  v_order := recompute_order(p_order_id);
  return v_order;
end;
$$;

-- Buffer delivery (Penghantaran Extra). p_lines: [{"product_id": uuid, "cartons": int, "expiry": date|null}]
-- All-or-nothing. Returns a jsonb summary of where every carton went.
create or replace function record_buffer_delivery(p_outlet_id uuid, p_delivered_date date, p_lines jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_date date := coalesce(p_delivered_date, current_date);
  v_line jsonb;
  v_product products%rowtype;
  v_cartons integer;
  v_expiry date;
  v_left integer;
  v_owed integer;
  v_take integer;
  v_batch_no integer;
  v_ol order_lines%rowtype;
  v_latest orders;
  v_order_no text;
  v_kind text;
  v_knocked jsonb;
  v_extra jsonb;
  v_touched uuid[] := '{}';
  v_summary jsonb := '[]'::jsonb;
  v_id uuid;
begin
  if not is_operator() then
    raise exception 'Only operators can record deliveries';
  end if;
  if not exists (select 1 from outlets where id = p_outlet_id) then
    raise exception 'Outlet not found';
  end if;
  if v_date > current_date then
    raise exception 'Delivery date cannot be in the future';
  end if;
  if p_lines is null or jsonb_array_length(p_lines) = 0 then
    raise exception 'Add at least one item';
  end if;

  -- where leftover cartons land: the outlet's latest order not dated after the delivery
  select * into v_latest from orders
    where outlet_id = p_outlet_id and not cancelled and order_date <= v_date
    order by order_date desc, created_at desc
    limit 1;
  if not found then
    raise exception 'This outlet has no order on or before that date to attach the delivery to';
  end if;

  for v_line in select * from jsonb_array_elements(p_lines)
  loop
    v_cartons := (v_line->>'cartons')::integer;
    if v_cartons is null or v_cartons <= 0 then
      raise exception 'Cartons must be more than 0';
    end if;
    select * into v_product from products
      where id = (v_line->>'product_id')::uuid and active;
    if not found then
      raise exception 'Unknown or inactive product %', v_line->>'product_id';
    end if;
    v_expiry := nullif(v_line->>'expiry', '')::date;
    v_left := v_cartons;
    v_knocked := '[]'::jsonb;
    v_extra := null;

    -- knock off what is still owed: newest order first, then older
    for v_ol in
      select ol.* from order_lines ol join orders o on o.id = ol.order_id
      where o.outlet_id = p_outlet_id and not o.cancelled and o.order_date <= v_date
        and ol.product_id = v_product.id
      order by o.order_date desc, o.created_at desc, ol.created_at
    loop
      exit when v_left <= 0;
      v_owed := v_ol.cartons_ordered
        - coalesce((select sum(db.qty) from delivery_batches db where db.order_line_id = v_ol.id), 0);
      continue when v_owed <= 0;
      v_take := least(v_left, v_owed);

      select greatest(2, coalesce(max(batch_no), 0)) + 1 into v_batch_no
        from delivery_batches where order_line_id = v_ol.id;
      insert into delivery_batches (order_line_id, batch_no, qty, expiry_date, delivered_date, recorded_by, is_buffer)
      values (v_ol.id, v_batch_no, v_take, v_expiry, v_date, auth.uid(), true);

      select order_no into v_order_no from orders where id = v_ol.order_id;
      v_knocked := v_knocked || jsonb_build_object('order_no', v_order_no, 'cartons', v_take, 'was_owed', v_owed);
      if not (v_ol.order_id = any(v_touched)) then v_touched := v_touched || v_ol.order_id; end if;
      v_left := v_left - v_take;
    end loop;

    -- leftover: beyond everything owed, so it is extra on the latest order
    if v_left > 0 then
      select * into v_ol from order_lines
        where order_id = v_latest.id and product_id = v_product.id
        order by created_at limit 1;
      if found then
        v_kind := 'dihantar_lebih';
      else
        insert into order_lines (
          order_id, product_id, cartons_ordered,
          unit_price_snapshot, units_per_carton_snapshot, carton_price_snapshot, line_value, is_extra
        ) values (
          v_latest.id, v_product.id, 0,
          v_product.unit_price, v_product.units_per_carton,
          v_product.unit_price * v_product.units_per_carton, 0, true
        ) returning * into v_ol;
        v_kind := 'penghantaran_extra';
      end if;

      select greatest(2, coalesce(max(batch_no), 0)) + 1 into v_batch_no
        from delivery_batches where order_line_id = v_ol.id;
      insert into delivery_batches (order_line_id, batch_no, qty, expiry_date, delivered_date, recorded_by, is_buffer)
      values (v_ol.id, v_batch_no, v_left, v_expiry, v_date, auth.uid(), true);

      v_extra := jsonb_build_object('order_no', v_latest.order_no, 'cartons', v_left, 'kind', v_kind);
      if not (v_latest.id = any(v_touched)) then v_touched := v_touched || v_latest.id; end if;
    end if;

    v_summary := v_summary || jsonb_build_object(
      'product', v_product.name, 'cartons', v_cartons, 'knocked_off', v_knocked, 'extra', v_extra);
  end loop;

  foreach v_id in array v_touched loop
    perform recompute_order(v_id);
  end loop;

  return v_summary;
end;
$$;
grant execute on function record_buffer_delivery(uuid, date, jsonb) to authenticated;

-- Undo a buffer entry (only batches created by record_buffer_delivery).
create or replace function remove_buffer_batch(p_batch_id uuid)
returns orders
language plpgsql security definer set search_path = public as $$
declare
  v_b delivery_batches;
  v_ol order_lines%rowtype;
begin
  if not is_operator() then
    raise exception 'Only operators can record deliveries';
  end if;
  select * into v_b from delivery_batches where id = p_batch_id;
  if not found then raise exception 'Delivery not found'; end if;
  if not v_b.is_buffer then
    raise exception 'Only buffer deliveries can be removed here';
  end if;
  select * into v_ol from order_lines where id = v_b.order_line_id;

  delete from delivery_batches where id = p_batch_id;
  if v_ol.is_extra and not exists (select 1 from delivery_batches where order_line_id = v_ol.id) then
    delete from order_lines where id = v_ol.id;
  end if;

  return recompute_order(v_ol.order_id);
end;
$$;
grant execute on function remove_buffer_batch(uuid) to authenticated;

-- Is the monthly stock report window open right now? Public to any
-- authenticated user so the frontend can render the banner state.
-- Open from the 20th through the actual last day of the month, whatever
-- that is (28/29/30/31) — date arithmetic instead of a hardcoded upper
-- bound like `between 20 and 30`, which wrongly excluded the 31st in
-- every 31-day month.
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

-- Open from the 20th of a month until the END of the 4th of the next month (Malaysia time):
-- days 20..end = this month, days 1..4 = the previous month, days 5..19 closed.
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

-- Operator-only: toggle the admin override for the stock reporting window.
create or replace function set_stock_window_override(p_enabled boolean)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  insert into app_settings (key, value, updated_by)
  values ('stock_window_override', jsonb_build_object('enabled', p_enabled), auth.uid())
  on conflict (key) do update
    set value = excluded.value, updated_at = now(), updated_by = excluded.updated_by;
end;
$$;

-- Outlet: submit (or replace) this month's stock report.
-- p_lines: jsonb array of
-- {"product_id": uuid, "qty_on_hand": integer, "nearest_expiry": date|null,
--  "qty_on_hand_2": integer|null, "nearest_expiry_2": date|null}
-- The 2nd qty/expiry pair is optional — NULL means that batch wasn't used.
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

-- Operator-only: clear an outlet's stock report for a month so they can submit again.
-- Once a report is submitted, submit_stock_report() blocks resubmission for that
-- outlet/month — this is the only way to unlock it (brief: "reopen once instructed").
create or replace function reopen_stock_report(p_outlet_id uuid, p_month char(7))
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  delete from stock_reports where outlet_id = p_outlet_id and report_month = p_month;
end;
$$;

-- Operator-only: submit a stock report on an outlet's behalf. Unlike
-- submit_stock_report(), this bypasses the reporting window entirely (the
-- operator can backfill any month, anytime) but still refuses to overwrite
-- an existing report for that outlet/month — reopen_stock_report() first.
create or replace function submit_stock_report_for_outlet(p_outlet_id uuid, p_month char(7), p_lines jsonb)
returns stock_reports
language plpgsql security definer set search_path = public as $$
declare
  v_report stock_reports;
  v_line jsonb;
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  if p_lines is null or jsonb_array_length(p_lines) = 0 then
    raise exception 'Stock report must have at least one line';
  end if;
  if exists (select 1 from stock_reports where outlet_id = p_outlet_id and report_month = p_month) then
    raise exception 'Stock report already submitted for this month — reopen it first';
  end if;

  insert into stock_reports (outlet_id, report_month, submitted_by)
  values (p_outlet_id, p_month, auth.uid())
  returning * into v_report;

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

grant execute on function place_order(jsonb, boolean) to authenticated;
grant execute on function edit_order(uuid, jsonb) to authenticated;
grant execute on function cancel_order(uuid) to authenticated;
grant execute on function record_delivery(uuid, jsonb) to authenticated;
grant execute on function is_stock_window_open() to authenticated;
grant execute on function set_stock_window_override(boolean) to authenticated;
grant execute on function submit_stock_report(jsonb) to authenticated;
grant execute on function reopen_stock_report(uuid, char) to authenticated;
grant execute on function submit_stock_report_for_outlet(uuid, char, jsonb) to authenticated;

-- ============================================================================
-- Product photos — operator upload/delete (see supabase/product_photos_setup.sql
-- for the paste-able version of this block; kept here too so a fresh apply
-- of this file from scratch is complete on its own).
-- ============================================================================

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('product-photos', 'product-photos', true, 5242880, array['image/png', 'image/jpeg', 'image/webp'])
on conflict (id) do update set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "product photos public read" on storage.objects;
create policy "product photos public read" on storage.objects for select
  using (bucket_id = 'product-photos');

drop policy if exists "product photos operator insert" on storage.objects;
create policy "product photos operator insert" on storage.objects for insert
  with check (bucket_id = 'product-photos' and public.is_operator());

drop policy if exists "product photos operator update" on storage.objects;
create policy "product photos operator update" on storage.objects for update
  using (bucket_id = 'product-photos' and public.is_operator());

drop policy if exists "product photos operator delete" on storage.objects;
create policy "product photos operator delete" on storage.objects for delete
  using (bucket_id = 'product-photos' and public.is_operator());

create or replace function set_product_photo(p_product_id uuid, p_photo_url text)
returns products
language plpgsql security definer set search_path = public as $$
declare
  v_product products%rowtype;
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  update products set photo_url = p_photo_url where id = p_product_id returning * into v_product;
  if not found then
    raise exception 'Product not found';
  end if;
  return v_product;
end;
$$;

grant execute on function set_product_photo(uuid, text) to authenticated;

-- ============================================================================
-- Self-service password recovery via a security question — no outbound email
-- is configured for this project. Uses pgcrypto (already enabled) to
-- hash/verify answers and to rewrite auth.users.encrypted_password directly,
-- the same way Supabase's own Auth service stores passwords.
--
-- reset_password_with_answer() is intentionally callable anonymously (the
-- whole point is the outlet isn't logged in) — its only protection is the
-- answer check plus a 5-attempt/15-minute lockout. Error messages are
-- deliberately generic ("Incorrect answer") regardless of whether the email
-- exists, has no question set up, or the answer is wrong, so this can't be
-- used to enumerate valid outlet accounts.
-- ============================================================================

-- Any signed-in user sets/updates their own recovery question+answer.
-- search_path includes `extensions` because that's where Supabase installs
-- pgcrypto (crypt/gen_salt) by default, not `public`.
create or replace function set_security_answer(p_question text, p_answer text)
returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if auth.uid() is null then
    raise exception 'Not signed in';
  end if;
  if p_question is null or trim(p_question) = '' then
    raise exception 'Security question is required';
  end if;
  if p_answer is null or trim(p_answer) = '' then
    raise exception 'Security answer is required';
  end if;
  update user_profiles
    set security_question = p_question,
        security_answer_hash = crypt(p_answer, gen_salt('bf')),
        security_fail_count = 0,
        security_locked_until = null
    where id = auth.uid();
end;
$$;

-- Anonymous: look up the question for a login email, so the recovery UI can
-- display it. Never returns the answer/hash — just the question text (or
-- null if that email has no recovery set up).
create or replace function get_security_question(p_email text)
returns text
language plpgsql security definer set search_path = public as $$
declare
  v_user_id uuid;
  v_question text;
begin
  select id into v_user_id from auth.users where lower(email) = lower(p_email);
  if v_user_id is null then
    return null;
  end if;
  select security_question into v_question from user_profiles where id = v_user_id;
  return v_question;
end;
$$;

-- Anonymous: verify the answer and, if correct, set a new password directly.
-- search_path includes `extensions` for the same reason as set_security_answer.
--
-- Returns boolean rather than raising on a wrong answer: `raise exception`
-- rolls back everything done earlier in the same function call, which would
-- undo the fail-count increment below before it ever reached the database —
-- silently defeating the lockout. Only genuinely exceptional cases (password
-- too short, already locked out) still raise, since those paths never
-- mutate state that needs to survive the error.
create or replace function reset_password_with_answer(p_email text, p_answer text, p_new_password text)
returns boolean
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_user_id uuid;
  v_hash text;
  v_fail_count integer;
  v_locked_until timestamptz;
begin
  if p_new_password is null or length(p_new_password) < 6 then
    raise exception 'New password must be at least 6 characters';
  end if;

  select id into v_user_id from auth.users where lower(email) = lower(p_email);

  if v_user_id is not null then
    select security_answer_hash, security_fail_count, security_locked_until
      into v_hash, v_fail_count, v_locked_until
      from user_profiles where id = v_user_id;
  end if;

  if v_locked_until is not null and v_locked_until > now() then
    raise exception 'Too many attempts — try again later';
  end if;

  if v_hash is null or crypt(p_answer, v_hash) <> v_hash then
    if v_user_id is not null then
      v_fail_count := coalesce(v_fail_count, 0) + 1;
      if v_fail_count >= 5 then
        update user_profiles set security_fail_count = 0, security_locked_until = now() + interval '15 minutes' where id = v_user_id;
      else
        update user_profiles set security_fail_count = v_fail_count where id = v_user_id;
      end if;
    end if;
    return false;
  end if;

  update user_profiles set security_fail_count = 0, security_locked_until = null where id = v_user_id;
  update auth.users set encrypted_password = crypt(p_new_password, gen_salt('bf')) where id = v_user_id;
  return true;
end;
$$;

grant execute on function set_security_answer(text, text) to authenticated;
grant execute on function get_security_question(text) to anon, authenticated;
grant execute on function reset_password_with_answer(text, text, text) to anon, authenticated;

-- Operator-only: add or edit a product. p_id null -> create (p_code must be
-- unique, operator-provided); p_id set -> edit — p_code is accepted but
-- ignored on this path, the code is immutable once created (it's also the
-- product photo's storage path key, and the identifier used in CSV/PDF
-- exports).
create or replace function upsert_product(
  p_id uuid, p_code text, p_name text, p_category smallint,
  p_unit_price numeric, p_units_per_carton integer
)
returns products
language plpgsql security definer set search_path = public as $$
declare
  v_product products%rowtype;
  v_display_order smallint;
  v_old_category smallint;
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  if p_name is null or trim(p_name) = '' then
    raise exception 'Product name is required';
  end if;
  if p_category not in (1, 2) then
    raise exception 'Invalid category';
  end if;
  if p_unit_price is null or p_unit_price <= 0 then
    raise exception 'Unit price must be greater than 0';
  end if;
  if p_units_per_carton is null or p_units_per_carton <= 0 then
    raise exception 'Units per carton must be greater than 0';
  end if;

  if p_id is null then
    if p_code is null or trim(p_code) = '' then
      raise exception 'Product code is required';
    end if;
    if exists (select 1 from products where code = p_code) then
      raise exception 'Product code % is already in use', p_code;
    end if;

    select coalesce(max(display_order), 0) + 1 into v_display_order
      from products where category = p_category;

    insert into products (code, name, category, unit_price, units_per_carton, display_order)
    values (p_code, p_name, p_category, p_unit_price, p_units_per_carton, v_display_order)
    returning * into v_product;
  else
    select category into v_old_category from products where id = p_id;
    if not found then
      raise exception 'Product not found';
    end if;

    if p_category <> v_old_category then
      select coalesce(max(display_order), 0) + 1 into v_display_order
        from products where category = p_category;
      update products
        set name = p_name, category = p_category, display_order = v_display_order,
            unit_price = p_unit_price, units_per_carton = p_units_per_carton
        where id = p_id
        returning * into v_product;
    else
      update products
        set name = p_name, category = p_category,
            unit_price = p_unit_price, units_per_carton = p_units_per_carton
        where id = p_id
        returning * into v_product;
    end if;
  end if;

  return v_product;
end;
$$;

grant execute on function upsert_product(uuid, text, text, smallint, numeric, integer) to authenticated;

-- ============================================================================
-- Halal Management System (HMS) — daily production/traceability records.
-- New `halal` role (see is_operator() above) lands on the HMS tab first
-- (frontend-only logic) but is otherwise a full operator.
-- ============================================================================

-- One row per document (HM9-F4b..f). products/materials empty arrays mean
-- "open-ended, typed in each time" (Seasonal & R&D only). qa_label is the
-- second sensory sign-off column's label ("LD/QA" normally, "R&D" for
-- Seasonal & R&D).
create table hms_forms (
  id             uuid primary key default gen_random_uuid(),
  code           text unique not null,
  name           text not null,
  version        text,
  display_order  smallint not null default 0,
  active         boolean not null default true,
  products       jsonb not null default '[]'::jsonb,
  materials      jsonb not null default '[]'::jsonb,
  qa_label       text not null default 'LD/QA',
  created_at     timestamptz not null default now()
);

-- One row per form per work_date. status 'nil' = "no production today"
-- (explicit, so it never looks the same as "forgot"). submitted_at defaults
-- to now() and is only ever set by submit_hms_form()/mark_hms_nil(), never
-- client-supplied — this is what on-time/late is measured against.
create table hms_submissions (
  id                   uuid primary key default gen_random_uuid(),
  form_id              uuid not null references hms_forms(id),
  work_date            date not null,
  status               text not null check (status in ('submitted', 'nil')),
  production_date      date,
  product_weight       text,
  products             jsonb,
  materials            jsonb,
  sensory              jsonb,
  packing_date         date,
  product_expiry_date  date,
  total_pcs            integer,
  total_ctn            integer,
  prepared_by          text,
  checked_by           text,
  submitted_at         timestamptz not null default now(),
  submitted_by         uuid references auth.users(id),
  updated_at           timestamptz not null default now(),
  unique (form_id, work_date)
);

create index idx_hms_submissions_date on hms_submissions(work_date);

-- Operator-maintained; a working day that falls here is never counted as missed.
create table hms_holidays (
  date  date primary key,
  name  text
);

alter table hms_forms enable row level security;
alter table hms_submissions enable row level security;
alter table hms_holidays enable row level security;

create policy "hms_forms operator read" on hms_forms for select using (is_operator());
create policy "hms_submissions operator read" on hms_submissions for select using (is_operator());
create policy "hms_holidays operator read" on hms_holidays for select using (is_operator());

create or replace function submit_hms_form(p_form_id uuid, p_work_date date, p_payload jsonb)
returns hms_submissions
language plpgsql security definer set search_path = public as $$
declare
  v_submission hms_submissions;
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  if exists (select 1 from hms_submissions where form_id = p_form_id and work_date = p_work_date) then
    raise exception 'A record already exists for this form and date — reopen it first';
  end if;

  insert into hms_submissions (
    form_id, work_date, status, production_date, product_weight, products, materials,
    sensory, packing_date, product_expiry_date, total_pcs, total_ctn, prepared_by, checked_by,
    submitted_by
  ) values (
    p_form_id, p_work_date, 'submitted',
    nullif(p_payload->>'production_date', '')::date,
    p_payload->>'product_weight',
    coalesce(p_payload->'products', '[]'::jsonb),
    coalesce(p_payload->'materials', '[]'::jsonb),
    p_payload->'sensory',
    nullif(p_payload->>'packing_date', '')::date,
    nullif(p_payload->>'product_expiry_date', '')::date,
    nullif(p_payload->>'total_pcs', '')::integer,
    nullif(p_payload->>'total_ctn', '')::integer,
    p_payload->>'prepared_by',
    p_payload->>'checked_by',
    auth.uid()
  )
  returning * into v_submission;

  return v_submission;
end;
$$;

create or replace function mark_hms_nil(p_form_id uuid, p_work_date date)
returns hms_submissions
language plpgsql security definer set search_path = public as $$
declare
  v_submission hms_submissions;
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  if exists (select 1 from hms_submissions where form_id = p_form_id and work_date = p_work_date) then
    raise exception 'A record already exists for this form and date — reopen it first';
  end if;

  insert into hms_submissions (form_id, work_date, status, submitted_by)
  values (p_form_id, p_work_date, 'nil', auth.uid())
  returning * into v_submission;

  return v_submission;
end;
$$;

-- Corrects an already-submitted record's content without touching
-- submitted_at, so fixing a typo can't retroactively change on-time/late.
create or replace function update_hms_submission(p_id uuid, p_payload jsonb)
returns hms_submissions
language plpgsql security definer set search_path = public as $$
declare
  v_submission hms_submissions;
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;

  update hms_submissions set
    production_date = nullif(p_payload->>'production_date', '')::date,
    product_weight = p_payload->>'product_weight',
    products = coalesce(p_payload->'products', products),
    materials = coalesce(p_payload->'materials', materials),
    sensory = coalesce(p_payload->'sensory', sensory),
    packing_date = nullif(p_payload->>'packing_date', '')::date,
    product_expiry_date = nullif(p_payload->>'product_expiry_date', '')::date,
    total_pcs = nullif(p_payload->>'total_pcs', '')::integer,
    total_ctn = nullif(p_payload->>'total_ctn', '')::integer,
    prepared_by = p_payload->>'prepared_by',
    checked_by = p_payload->>'checked_by',
    updated_at = now()
  where id = p_id
  returning * into v_submission;

  if not found then
    raise exception 'Submission not found';
  end if;

  return v_submission;
end;
$$;

-- Deletes a submission so the day can be redone — mirrors reopen_stock_report.
-- This does reset the on-time/late record for that day; use sparingly.
create or replace function reopen_hms_submission(p_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  delete from hms_submissions where id = p_id;
end;
$$;

create or replace function upsert_hms_holiday(p_date date, p_name text)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  insert into hms_holidays (date, name) values (p_date, p_name)
  on conflict (date) do update set name = excluded.name;
end;
$$;

create or replace function delete_hms_holiday(p_date date)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  delete from hms_holidays where date = p_date;
end;
$$;

grant execute on function submit_hms_form(uuid, date, jsonb) to authenticated;
grant execute on function mark_hms_nil(uuid, date) to authenticated;
grant execute on function update_hms_submission(uuid, jsonb) to authenticated;
grant execute on function reopen_hms_submission(uuid) to authenticated;
grant execute on function upsert_hms_holiday(date, text) to authenticated;
grant execute on function delete_hms_holiday(date) to authenticated;

-- HM9-F4b..f seed data lives only in supabase/hms_setup.sql, matching how
-- the product catalogue's seed data is kept separate from this file.

-- ============================================================================
-- Raw Material Planning — how much raw material (ingredients + packaging) is
-- needed to fulfil outstanding outlet orders. Each product's recipe is a
-- batch_yield plus lines, each measured per batch, per unit, or per carton.
-- The calculation itself is client-side (src/lib/materialPlan.js); this is
-- schema + RPCs only. Nuttybites seed data lives in
-- supabase/raw_materials_setup.sql, not mirrored here.
-- ============================================================================

create table raw_materials (
  id             uuid primary key default gen_random_uuid(),
  code           text unique not null,
  name           text not null,
  unit           text not null check (unit in ('kg', 'g', 'L', 'ml', 'pcs')),
  pack_size      numeric(10,3) not null default 1 check (pack_size > 0),
  stock_on_hand  numeric(12,3) not null default 0 check (stock_on_hand >= 0),
  unit_cost      numeric(12,4) check (unit_cost is null or unit_cost >= 0), -- RM per ONE unit of use (e.g. per kg); null = not entered
  active         boolean not null default true,
  created_at     timestamptz not null default now()
);

create table product_recipes (
  product_id   uuid primary key references products(id),
  batch_yield  integer not null check (batch_yield > 0)
);

create table product_recipe_lines (
  id               uuid primary key default gen_random_uuid(),
  product_id       uuid not null references products(id),
  raw_material_id  uuid not null references raw_materials(id),
  qty              numeric(12,4) not null check (qty > 0),
  basis            text not null check (basis in ('batch', 'unit', 'carton')),
  unique (product_id, raw_material_id)
);

alter table raw_materials enable row level security;
alter table product_recipes enable row level security;
alter table product_recipe_lines enable row level security;

create policy "raw_materials operator read" on raw_materials for select using (is_operator());
create policy "product_recipes operator read" on product_recipes for select using (is_operator());
create policy "product_recipe_lines operator read" on product_recipe_lines for select using (is_operator());

create or replace function upsert_raw_material(p_id uuid, p_code text, p_name text, p_unit text, p_pack_size numeric)
returns raw_materials
language plpgsql security definer set search_path = public as $$
declare
  v_row raw_materials;
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  if p_name is null or trim(p_name) = '' then
    raise exception 'Raw material name is required';
  end if;
  if p_unit not in ('kg', 'g', 'L', 'ml', 'pcs') then
    raise exception 'Invalid unit';
  end if;
  if p_pack_size is null or p_pack_size <= 0 then
    raise exception 'Pack size must be greater than 0';
  end if;

  if p_id is null then
    if p_code is null or trim(p_code) = '' then
      raise exception 'Raw material code is required';
    end if;
    if exists (select 1 from raw_materials where code = p_code) then
      raise exception 'Raw material code % is already in use', p_code;
    end if;
    insert into raw_materials (code, name, unit, pack_size)
    values (p_code, p_name, p_unit, p_pack_size)
    returning * into v_row;
  else
    update raw_materials
      set name = p_name, unit = p_unit, pack_size = p_pack_size
      where id = p_id
      returning * into v_row;
    if not found then
      raise exception 'Raw material not found';
    end if;
  end if;

  return v_row;
end;
$$;

create or replace function set_raw_material_stock(p_id uuid, p_qty numeric)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  if p_qty is null or p_qty < 0 then
    raise exception 'Stock quantity must be 0 or greater';
  end if;
  update raw_materials set stock_on_hand = p_qty where id = p_id;
end;
$$;

-- Replaces a product's whole recipe in one call (batch_yield + every line).
create or replace function save_product_recipe(p_product_id uuid, p_batch_yield integer, p_lines jsonb)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_line jsonb;
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  if p_batch_yield is null or p_batch_yield <= 0 then
    raise exception 'Batch yield must be greater than 0';
  end if;

  insert into product_recipes (product_id, batch_yield)
  values (p_product_id, p_batch_yield)
  on conflict (product_id) do update set batch_yield = excluded.batch_yield;

  delete from product_recipe_lines where product_id = p_product_id;

  for v_line in select * from jsonb_array_elements(p_lines)
  loop
    insert into product_recipe_lines (product_id, raw_material_id, qty, basis)
    values (
      p_product_id,
      (v_line->>'raw_material_id')::uuid,
      (v_line->>'qty')::numeric,
      v_line->>'basis'
    );
  end loop;
end;
$$;

grant execute on function upsert_raw_material(uuid, text, text, text, numeric) to authenticated;
grant execute on function set_raw_material_stock(uuid, numeric) to authenticated;
grant execute on function set_raw_material_cost(uuid, numeric) to authenticated;
grant execute on function set_product_line(uuid, text) to authenticated;

-- Operator: set (or clear with null) a raw material's cost per unit of use.
create or replace function set_raw_material_cost(p_id uuid, p_cost numeric)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  if p_cost is not null and p_cost < 0 then
    raise exception 'Cost cannot be negative';
  end if;
  update raw_materials set unit_cost = p_cost where id = p_id;
  if not found then
    raise exception 'Raw material not found';
  end if;
end;
$$;

-- Operator: set (or clear with empty text) a product's line.
create or replace function set_product_line(p_id uuid, p_line text)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_operator() then
    raise exception 'Operator only';
  end if;
  update products set product_line = nullif(trim(p_line), '') where id = p_id;
  if not found then
    raise exception 'Product not found';
  end if;
end;
$$;
grant execute on function save_product_recipe(uuid, integer, jsonb) to authenticated;


-- ============================================================================
-- Delivery staff ("delivery" role): daily delivery-out entry with a photo,
-- corrections limited to the current Mon-Sun week for staff. Mirror of
-- supabase/delivery_staff_setup.sql (undo: rollback_delivery_staff.sql).
-- NOTE: user_profiles.role above lists the original four roles; the setup
-- file replaces that check with one that also allows 'delivery'.
-- ============================================================================

-- 1. The new role
do $$
declare c record;
begin
  for c in
    select conname from pg_constraint
    where conrelid = 'public.user_profiles'::regclass and contype = 'c'
      and pg_get_constraintdef(oid) ilike '%halal%'
  loop
    execute format('alter table public.user_profiles drop constraint %I', c.conname);
  end loop;
end $$;
alter table user_profiles add constraint user_profiles_role_check
  check (role in ('outlet', 'operator', 'admin', 'halal', 'delivery'));

create or replace function is_delivery()
returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from user_profiles where id = auth.uid() and role = 'delivery');
$$;
grant execute on function is_delivery() to authenticated;

-- Today in Malaysia (the database clock is UTC; an entry at 7 am must not be dated yesterday)
create or replace function kl_today()
returns date
language sql stable as $$
  select (now() at time zone 'Asia/Kuala_Lumpur')::date;
$$;
grant execute on function kl_today() to authenticated;

-- Monday of the current week in Malaysia (weeks run Monday to Sunday)
create or replace function kl_week_start()
returns date
language sql stable as $$
  select kl_today() - (extract(isodow from kl_today())::int - 1);
$$;
grant execute on function kl_week_start() to authenticated;

-- 2. Drops (one per outlet visit / photo) + batch columns
create table if not exists delivery_drops (
  id              uuid primary key default gen_random_uuid(),
  outlet_id       uuid not null references outlets(id),
  delivered_date  date not null,
  photo_path      text,
  created_by      uuid references auth.users(id),
  created_at      timestamptz not null default now()
);
alter table delivery_drops enable row level security; -- no policies: reached only through the functions below

alter table delivery_batches add column if not exists drop_id uuid references delivery_drops(id);
alter table delivery_batches add column if not exists is_extra_part boolean not null default false;
create index if not exists idx_delivery_batches_drop on delivery_batches(drop_id);
create index if not exists idx_delivery_drops_date on delivery_drops(delivered_date);
create index if not exists idx_delivery_drops_outlet on delivery_drops(outlet_id, delivered_date);

-- Orders created automatically for a delivery to an outlet that has no order
alter table orders add column if not exists auto_extra boolean not null default false;

-- Internal: where extra cartons go. The outlet's latest non-cancelled order dated on/before
-- the delivery date. If there is none, or the latest is an auto-created order from an
-- EARLIER day (so a past day's total never changes), a new auto order is created for the
-- delivery day (normal CK-YYMM-### number, charged like any extra).
create or replace function _extra_target_order(p_outlet_id uuid, p_date date)
returns orders
language plpgsql security definer set search_path = public as $$
declare
  v_order orders;
begin
  select * into v_order from orders
    where outlet_id = p_outlet_id and not cancelled and order_date <= p_date
    order by order_date desc, created_at desc
    limit 1;
  if found and not (v_order.auto_extra and v_order.order_date < p_date) then
    return v_order;
  end if;

  insert into orders (order_no, outlet_id, order_date, note, auto_extra, created_by)
  values (next_order_no(p_date), p_outlet_id, p_date, 'Delivery without an order (auto-created)', true, auth.uid())
  returning * into v_order;
  return v_order;
end;
$$;
revoke execute on function _extra_target_order(uuid, date) from public, anon, authenticated;

-- 3. Internal: allocate ONE product entry. Returns where the cartons went + touched orders.
create or replace function _allocate_staff_entry(
  p_outlet_id uuid, p_product_id uuid, p_cartons integer, p_expiry date, p_date date, p_drop_id uuid
)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_product products%rowtype;
  v_left integer := p_cartons;
  v_owed integer;
  v_take integer;
  v_batch_no integer;
  v_ol order_lines%rowtype;
  v_latest orders;
  v_order_no text;
  v_kind text;
  v_knocked jsonb := '[]'::jsonb;
  v_extra jsonb := null;
  v_touched jsonb := '[]'::jsonb;
begin
  select * into v_product from products where id = p_product_id and active;
  if not found then raise exception 'Unknown or inactive product'; end if;

  -- knock off what is still owed: OLDEST order first
  for v_ol in
    select ol.* from order_lines ol join orders o on o.id = ol.order_id
    where o.outlet_id = p_outlet_id and not o.cancelled and o.order_date <= p_date
      and ol.product_id = p_product_id
    order by o.order_date, o.created_at, ol.created_at
  loop
    exit when v_left <= 0;
    v_owed := v_ol.cartons_ordered
      - coalesce((select sum(db.qty) from delivery_batches db where db.order_line_id = v_ol.id), 0);
    continue when v_owed <= 0;
    v_take := least(v_left, v_owed);

    select greatest(2, coalesce(max(batch_no), 0)) + 1 into v_batch_no
      from delivery_batches where order_line_id = v_ol.id;
    insert into delivery_batches (order_line_id, batch_no, qty, expiry_date, delivered_date, recorded_by, drop_id)
    values (v_ol.id, v_batch_no, v_take, p_expiry, p_date, auth.uid(), p_drop_id);

    select order_no into v_order_no from orders where id = v_ol.order_id;
    v_knocked := v_knocked || jsonb_build_object('order_no', v_order_no, 'cartons', v_take, 'was_owed', v_owed);
    v_touched := v_touched || to_jsonb(v_ol.order_id::text);
    v_left := v_left - v_take;
  end loop;

  -- leftover: beyond everything owed -> extra on the latest order (or a new auto order if the outlet has none)
  if v_left > 0 then
    v_latest := _extra_target_order(p_outlet_id, p_date);
    select * into v_ol from order_lines
      where order_id = v_latest.id and product_id = p_product_id
      order by created_at limit 1;
    if found then
      v_kind := case when v_ol.is_extra then 'penghantaran_extra' else 'dihantar_lebih' end;
    else
      insert into order_lines (
        order_id, product_id, cartons_ordered,
        unit_price_snapshot, units_per_carton_snapshot, carton_price_snapshot, line_value, is_extra
      ) values (
        v_latest.id, p_product_id, 0,
        v_product.unit_price, v_product.units_per_carton,
        v_product.unit_price * v_product.units_per_carton, 0, true
      ) returning * into v_ol;
      v_kind := 'penghantaran_extra';
    end if;

    select greatest(2, coalesce(max(batch_no), 0)) + 1 into v_batch_no
      from delivery_batches where order_line_id = v_ol.id;
    insert into delivery_batches (order_line_id, batch_no, qty, expiry_date, delivered_date, recorded_by, drop_id, is_extra_part)
    values (v_ol.id, v_batch_no, v_left, p_expiry, p_date, auth.uid(), p_drop_id, true);

    v_extra := jsonb_build_object(
      'order_no', v_latest.order_no, 'cartons', v_left, 'kind', v_kind,
      'new_order', (v_latest.auto_extra and v_latest.created_at = now()));
    v_touched := v_touched || to_jsonb(v_latest.id::text);
  end if;

  return jsonb_build_object(
    'product', v_product.name, 'cartons', p_cartons,
    'knocked_off', v_knocked, 'extra', v_extra, 'touched', v_touched);
end;
$$;
revoke execute on function _allocate_staff_entry(uuid, uuid, integer, date, date, uuid) from public, anon, authenticated;

-- 4. Save a delivery drop. p_lines: [{"product_id": uuid, "cartons": int, "expiry": "YYYY-MM-DD"}]
-- p_drop_id is generated by the app; the photo is uploaded to delivery-photos/<drop_id>.jpg first.
create or replace function record_staff_delivery(p_outlet_id uuid, p_lines jsonb, p_drop_id uuid, p_photo_path text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_date date := kl_today();
  v_line jsonb;
  v_cartons integer;
  v_expiry date;
  v_res jsonb;
  v_summary jsonb := '[]'::jsonb;
  v_seen uuid[] := '{}';
  v_pid uuid;
  v_oid text;
begin
  if not (is_delivery() or is_operator()) then
    raise exception 'Only delivery staff and operators can record deliveries';
  end if;
  if p_drop_id is null then raise exception 'Missing delivery id'; end if;
  if exists (select 1 from delivery_drops where id = p_drop_id) then
    raise exception 'This delivery was already saved';
  end if;
  if not exists (select 1 from outlets where id = p_outlet_id) then
    raise exception 'Outlet not found';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Add at least one product';
  end if;
  if jsonb_array_length(p_lines) > 60 then
    raise exception 'Too many products in one delivery';
  end if;
  if p_photo_path is distinct from (p_drop_id::text || '.jpg') then
    raise exception 'A photo of the delivery is required';
  end if;

  -- one delivery per outlet at a time, so two people cannot knock off the same owed cartons twice
  perform pg_advisory_xact_lock(hashtextextended('outlet-delivery:' || p_outlet_id::text, 0));

  insert into delivery_drops (id, outlet_id, delivered_date, photo_path, created_by)
  values (p_drop_id, p_outlet_id, v_date, p_photo_path, auth.uid());

  for v_line in select * from jsonb_array_elements(p_lines)
  loop
    v_pid := (v_line->>'product_id')::uuid;
    if v_pid = any(v_seen) then
      raise exception 'Each product can only be listed once per delivery';
    end if;
    v_seen := v_seen || v_pid;

    v_cartons := (v_line->>'cartons')::integer;
    if v_cartons is null or v_cartons <= 0 then
      raise exception 'Cartons must be more than 0';
    end if;
    v_expiry := nullif(v_line->>'expiry', '')::date;
    if v_expiry is null then raise exception 'Enter the expiry date'; end if;
    if v_expiry < v_date then raise exception 'Expiry date is already past'; end if;

    v_res := _allocate_staff_entry(p_outlet_id, v_pid, v_cartons, v_expiry, v_date, p_drop_id);
    v_summary := v_summary || (v_res - 'touched');
    for v_oid in select jsonb_array_elements_text(v_res->'touched') loop
      perform recompute_order(v_oid::uuid);
    end loop;
  end loop;

  return jsonb_build_object('drop_id', p_drop_id, 'delivered_date', v_date, 'lines', v_summary);
end;
$$;
grant execute on function record_staff_delivery(uuid, jsonb, uuid, text) to authenticated;

-- 5. Correct one product entry of a drop (p_cartons = 0 removes it).
create or replace function correct_delivery_entry(p_drop_id uuid, p_product_id uuid, p_cartons integer, p_expiry date)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_drop delivery_drops%rowtype;
  v_orders uuid[];
  v_res jsonb := null;
  v_oid text;
  v_id uuid;
begin
  if not (is_delivery() or is_operator()) then
    raise exception 'Only delivery staff and operators can change deliveries';
  end if;
  select * into v_drop from delivery_drops where id = p_drop_id;
  if not found then raise exception 'Delivery not found'; end if;
  if not is_operator() and v_drop.delivered_date < kl_week_start() then
    raise exception 'This delivery is from an earlier week. Ask an operator to change it.';
  end if;
  if p_cartons is null or p_cartons < 0 then raise exception 'Cartons cannot be negative'; end if;
  perform pg_advisory_xact_lock(hashtextextended('outlet-delivery:' || v_drop.outlet_id::text, 0));

  select array_agg(distinct ol.order_id) into v_orders
    from delivery_batches db join order_lines ol on ol.id = db.order_line_id
    where db.drop_id = p_drop_id and ol.product_id = p_product_id;
  if v_orders is null then raise exception 'That product is not part of this delivery'; end if;

  delete from delivery_batches db
    using order_lines ol
    where ol.id = db.order_line_id and db.drop_id = p_drop_id and ol.product_id = p_product_id;
  -- an extra line left with nothing delivered is just clutter
  delete from order_lines ol
    where ol.order_id = any(v_orders) and ol.product_id = p_product_id and ol.is_extra
      and not exists (select 1 from delivery_batches db where db.order_line_id = ol.id);

  if p_cartons > 0 then
    if p_expiry is null then raise exception 'Enter the expiry date'; end if;
    if p_expiry < v_drop.delivered_date then raise exception 'Expiry date is already past'; end if;
    v_res := _allocate_staff_entry(v_drop.outlet_id, p_product_id, p_cartons, p_expiry, v_drop.delivered_date, p_drop_id);
    for v_oid in select jsonb_array_elements_text(v_res->'touched') loop
      if not (v_oid::uuid = any(v_orders)) then v_orders := v_orders || v_oid::uuid; end if;
    end loop;
  end if;

  -- an auto-created order left with no lines is just clutter (its number is skipped)
  delete from orders o
    where o.id = any(v_orders) and o.auto_extra
      and not exists (select 1 from order_lines ol where ol.order_id = o.id);

  foreach v_id in array v_orders loop
    perform recompute_order(v_id);
  end loop;

  return coalesce(v_res - 'touched', jsonb_build_object('removed', true));
end;
$$;
grant execute on function correct_delivery_entry(uuid, uuid, integer, date) to authenticated;

-- 6. The delivery log (screen + Excel/PDF). One row per batch; an entry that
-- knocked off several orders appears as several rows.
create or replace function list_deliveries(p_from date, p_to date, p_outlet_id uuid default null)
returns table (
  batch_id uuid, drop_id uuid, delivered_date date,
  outlet_code text, outlet_name text,
  product_id uuid, product_code text, product_name text,
  cartons integer, expiry_date date, order_no text,
  kind text, entered_by text, photo_path text, created_at timestamptz, can_correct boolean
)
language plpgsql stable security definer set search_path = public as $$
begin
  if not (is_delivery() or is_operator()) then
    raise exception 'Only delivery staff and operators can view deliveries';
  end if;
  if p_from is null or p_to is null or p_to < p_from then raise exception 'Choose a valid date range'; end if;
  if p_to - p_from > 92 then raise exception 'Choose a range of 3 months or less'; end if;

  return query
  select db.id, d.id, d.delivered_date,
         o2.code, o2.name,
         pr.id, pr.code, pr.name,
         db.qty, db.expiry_date, od.order_no,
         case when db.is_extra_part then (case when ol.is_extra then 'penghantaran_extra' else 'dihantar_lebih' end)
              else 'normal' end,
         coalesce(up.full_name, 'Staff'), d.photo_path, db.recorded_at,
         (is_operator() or d.delivered_date >= kl_week_start())
  from delivery_batches db
  join delivery_drops d on d.id = db.drop_id
  join outlets o2 on o2.id = d.outlet_id
  join order_lines ol on ol.id = db.order_line_id
  join orders od on od.id = ol.order_id
  join products pr on pr.id = ol.product_id
  left join user_profiles up on up.id = d.created_by
  where d.delivered_date between p_from and p_to
    and (p_outlet_id is null or d.outlet_id = p_outlet_id)
  order by d.delivered_date desc, o2.code, pr.code, db.batch_no, db.id;
end;
$$;
grant execute on function list_deliveries(date, date, uuid) to authenticated;

-- 7. Private photo bucket: one compressed JPEG per drop, named <drop_id>.jpg
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('delivery-photos', 'delivery-photos', false, 1048576, array['image/jpeg'])
on conflict (id) do update set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "delivery photos staff insert" on storage.objects;
create policy "delivery photos staff insert" on storage.objects for insert
  with check (
    bucket_id = 'delivery-photos' and (public.is_delivery() or public.is_operator())
    and name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.jpg$'
  );

drop policy if exists "delivery photos staff read" on storage.objects;
create policy "delivery photos staff read" on storage.objects for select
  using (bucket_id = 'delivery-photos' and (public.is_delivery() or public.is_operator()));

drop policy if exists "delivery photos operator delete" on storage.objects;
create policy "delivery photos operator delete" on storage.objects for delete
  using (bucket_id = 'delivery-photos' and public.is_operator());

-- 8. Penghantaran Extra (operator button): same, but an outlet with no order gets an auto-created
-- extra order instead of an error. Replaces the function from buffer_delivery_setup.sql; the only
-- changes are where leftover cartons land (_extra_target_order) and the new_order flag.
create or replace function record_buffer_delivery(p_outlet_id uuid, p_delivered_date date, p_lines jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_date date := coalesce(p_delivered_date, current_date);
  v_line jsonb;
  v_product products%rowtype;
  v_cartons integer;
  v_expiry date;
  v_left integer;
  v_owed integer;
  v_take integer;
  v_batch_no integer;
  v_ol order_lines%rowtype;
  v_latest orders;
  v_order_no text;
  v_kind text;
  v_knocked jsonb;
  v_extra jsonb;
  v_touched uuid[] := '{}';
  v_summary jsonb := '[]'::jsonb;
  v_id uuid;
begin
  if not is_operator() then
    raise exception 'Only operators can record deliveries';
  end if;
  if not exists (select 1 from outlets where id = p_outlet_id) then
    raise exception 'Outlet not found';
  end if;
  if v_date > current_date then
    raise exception 'Delivery date cannot be in the future';
  end if;
  if p_lines is null or jsonb_array_length(p_lines) = 0 then
    raise exception 'Add at least one item';
  end if;

  for v_line in select * from jsonb_array_elements(p_lines)
  loop
    v_cartons := (v_line->>'cartons')::integer;
    if v_cartons is null or v_cartons <= 0 then
      raise exception 'Cartons must be more than 0';
    end if;
    select * into v_product from products
      where id = (v_line->>'product_id')::uuid and active;
    if not found then
      raise exception 'Unknown or inactive product %', v_line->>'product_id';
    end if;
    v_expiry := nullif(v_line->>'expiry', '')::date;
    v_left := v_cartons;
    v_knocked := '[]'::jsonb;
    v_extra := null;

    -- knock off what is still owed: newest order first, then older
    for v_ol in
      select ol.* from order_lines ol join orders o on o.id = ol.order_id
      where o.outlet_id = p_outlet_id and not o.cancelled and o.order_date <= v_date
        and ol.product_id = v_product.id
      order by o.order_date desc, o.created_at desc, ol.created_at
    loop
      exit when v_left <= 0;
      v_owed := v_ol.cartons_ordered
        - coalesce((select sum(db.qty) from delivery_batches db where db.order_line_id = v_ol.id), 0);
      continue when v_owed <= 0;
      v_take := least(v_left, v_owed);

      select greatest(2, coalesce(max(batch_no), 0)) + 1 into v_batch_no
        from delivery_batches where order_line_id = v_ol.id;
      insert into delivery_batches (order_line_id, batch_no, qty, expiry_date, delivered_date, recorded_by, is_buffer)
      values (v_ol.id, v_batch_no, v_take, v_expiry, v_date, auth.uid(), true);

      select order_no into v_order_no from orders where id = v_ol.order_id;
      v_knocked := v_knocked || jsonb_build_object('order_no', v_order_no, 'cartons', v_take, 'was_owed', v_owed);
      if not (v_ol.order_id = any(v_touched)) then v_touched := v_touched || v_ol.order_id; end if;
      v_left := v_left - v_take;
    end loop;

    -- leftover: beyond everything owed, so it is extra on the latest order
    if v_left > 0 then
      -- the outlet's latest order, or a new auto order when it has none
      v_latest := _extra_target_order(p_outlet_id, v_date);
      select * into v_ol from order_lines
        where order_id = v_latest.id and product_id = v_product.id
        order by created_at limit 1;
      if found then
        v_kind := case when v_ol.is_extra then 'penghantaran_extra' else 'dihantar_lebih' end;
      else
        insert into order_lines (
          order_id, product_id, cartons_ordered,
          unit_price_snapshot, units_per_carton_snapshot, carton_price_snapshot, line_value, is_extra
        ) values (
          v_latest.id, v_product.id, 0,
          v_product.unit_price, v_product.units_per_carton,
          v_product.unit_price * v_product.units_per_carton, 0, true
        ) returning * into v_ol;
        v_kind := 'penghantaran_extra';
      end if;

      select greatest(2, coalesce(max(batch_no), 0)) + 1 into v_batch_no
        from delivery_batches where order_line_id = v_ol.id;
      insert into delivery_batches (order_line_id, batch_no, qty, expiry_date, delivered_date, recorded_by, is_buffer)
      values (v_ol.id, v_batch_no, v_left, v_expiry, v_date, auth.uid(), true);

      v_extra := jsonb_build_object(
        'order_no', v_latest.order_no, 'cartons', v_left, 'kind', v_kind,
        'new_order', (v_latest.auto_extra and v_latest.created_at = now()));
      if not (v_latest.id = any(v_touched)) then v_touched := v_touched || v_latest.id; end if;
    end if;

    v_summary := v_summary || jsonb_build_object(
      'product', v_product.name, 'cartons', v_cartons, 'knocked_off', v_knocked, 'extra', v_extra);
  end loop;

  foreach v_id in array v_touched loop
    perform recompute_order(v_id);
  end loop;

  return v_summary;
end;
$$;
grant execute on function record_buffer_delivery(uuid, date, jsonb) to authenticated;

-- 9. Removing a Penghantaran Extra entry also removes an auto-created order that ends up empty.
create or replace function remove_buffer_batch(p_batch_id uuid)
returns orders
language plpgsql security definer set search_path = public as $$
declare
  v_b delivery_batches;
  v_ol order_lines%rowtype;
begin
  if not is_operator() then
    raise exception 'Only operators can record deliveries';
  end if;
  select * into v_b from delivery_batches where id = p_batch_id;
  if not found then raise exception 'Delivery not found'; end if;
  if not v_b.is_buffer then
    raise exception 'Only buffer deliveries can be removed here';
  end if;
  select * into v_ol from order_lines where id = v_b.order_line_id;

  delete from delivery_batches where id = p_batch_id;
  if v_ol.is_extra and not exists (select 1 from delivery_batches where order_line_id = v_ol.id) then
    delete from order_lines where id = v_ol.id;
  end if;

  -- an auto-created order left with no lines is just clutter (its number is skipped)
  delete from orders o
    where o.id = v_ol.order_id and o.auto_extra
      and not exists (select 1 from order_lines x where x.order_id = o.id);

  return recompute_order(v_ol.order_id);
end;
$$;
grant execute on function remove_buffer_batch(uuid) to authenticated;

-- 10. Gallery switch: may delivery staff pick a photo from the phone gallery (instead of taking one)?
-- One switch for everyone, stored in app_settings (no row = On). Only an operator or admin can change it.
create or replace function delivery_gallery_enabled()
returns boolean
language plpgsql stable security definer set search_path = public as $$
begin
  if not (is_delivery() or is_operator()) then
    raise exception 'Only delivery staff and operators can read this setting';
  end if;
  return coalesce((select (value->>'enabled')::boolean from app_settings where key = 'delivery_gallery'), true);
end;
$$;
grant execute on function delivery_gallery_enabled() to authenticated;

create or replace function set_delivery_gallery(p_enabled boolean)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from user_profiles where id = auth.uid() and role in ('operator', 'admin')) then
    raise exception 'Only an operator can change this';
  end if;
  insert into app_settings (key, value, updated_by)
  values ('delivery_gallery', jsonb_build_object('enabled', p_enabled), auth.uid())
  on conflict (key) do update
    set value = excluded.value, updated_at = now(), updated_by = excluded.updated_by;
end;
$$;
grant execute on function set_delivery_gallery(boolean) to authenticated;

-- 11. Read-only check shown BEFORE saving: which of these cartons are extra (not ordered, or more
-- than the outlet still owes)? Same rules as record_staff_delivery(), writes nothing.
-- p_lines: [{"product_id": uuid, "cartons": int}]. Returns one object per line:
-- {product_id, product, cartons, ordered, owed, extra, kind}; kind is null when nothing is extra,
-- else 'no_order' (outlet has no order: a new one will be created), 'penghantaran_extra'
-- (product not on the order) or 'dihantar_lebih' (more than ordered).
create or replace function preview_staff_delivery(p_outlet_id uuid, p_lines jsonb)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_date date := kl_today();
  v_line jsonb;
  v_pid uuid;
  v_cartons integer;
  v_product products%rowtype;
  v_latest orders;
  v_has_order boolean;
  v_ordered integer;
  v_owed integer;
  v_extra integer;
  v_kind text;
  v_on_latest order_lines%rowtype;
  v_result jsonb := '[]'::jsonb;
begin
  if not (is_delivery() or is_operator()) then
    raise exception 'Only delivery staff and operators can check deliveries';
  end if;
  if not exists (select 1 from outlets where id = p_outlet_id) then
    raise exception 'Outlet not found';
  end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Add at least one product';
  end if;
  if jsonb_array_length(p_lines) > 60 then
    raise exception 'Too many products in one delivery';
  end if;

  select * into v_latest from orders
    where outlet_id = p_outlet_id and not cancelled and order_date <= v_date
    order by order_date desc, created_at desc
    limit 1;
  v_has_order := found;

  for v_line in select * from jsonb_array_elements(p_lines)
  loop
    v_pid := (v_line->>'product_id')::uuid;
    v_cartons := (v_line->>'cartons')::integer;
    if v_cartons is null or v_cartons <= 0 then
      raise exception 'Cartons must be more than 0';
    end if;
    select * into v_product from products where id = v_pid and active;
    if not found then raise exception 'Unknown or inactive product'; end if;

    select coalesce(sum(ol.cartons_ordered), 0),
           coalesce(sum(greatest(0, ol.cartons_ordered
             - coalesce((select sum(db.qty) from delivery_batches db where db.order_line_id = ol.id), 0))), 0)
      into v_ordered, v_owed
      from order_lines ol join orders o on o.id = ol.order_id
      where o.outlet_id = p_outlet_id and not o.cancelled and o.order_date <= v_date
        and ol.product_id = v_pid;

    v_extra := greatest(0, v_cartons - v_owed);
    v_kind := null;
    if v_extra > 0 then
      if not v_has_order or (v_latest.auto_extra and v_latest.order_date < v_date) then
        v_kind := 'no_order';
      else
        select * into v_on_latest from order_lines
          where order_id = v_latest.id and product_id = v_pid
          order by created_at limit 1;
        if found and not v_on_latest.is_extra then
          v_kind := 'dihantar_lebih';
        else
          v_kind := 'penghantaran_extra';
        end if;
      end if;
    end if;

    v_result := v_result || jsonb_build_object(
      'product_id', v_pid, 'product', v_product.name, 'cartons', v_cartons,
      'ordered', v_ordered, 'owed', v_owed, 'extra', v_extra, 'kind', v_kind);
  end loop;

  return v_result;
end;
$$;
grant execute on function preview_staff_delivery(uuid, jsonb) to authenticated;
