-- Run once in Supabase SQL Editor. Create owner account in Authentication first.
create table public.admins (user_id uuid primary key references auth.users(id) on delete cascade);
alter table public.admins enable row level security;
create policy own_admin on public.admins for select to authenticated using (user_id = auth.uid());
create function public.is_admin() returns boolean language sql stable security definer set search_path = public as $$ select exists(select 1 from public.admins where user_id=auth.uid()) $$;
create table public.products (
 id uuid primary key default gen_random_uuid(), name text not null, category text not null default 'Інше', description text not null default '', photo text not null default '', link text not null default '', price numeric(12,2) not null check(price>=0), old_price numeric(12,2) check(old_price>=0), stock integer not null default 0 check(stock>=0), active boolean not null default true, created_at timestamptz not null default now()
);
-- Costs are deliberately stored separately from public catalog data.
create table public.costs (product_id uuid primary key references public.products(id) on delete cascade, cost numeric(12,2) not null default 0 check(cost>=0), extra numeric(12,2) not null default 0 check(extra>=0));
create table public.orders (id uuid primary key default gen_random_uuid(), created_at timestamptz not null default now(), customer text not null, phone text not null, delivery text not null, items jsonb not null, total numeric(12,2) not null, cost numeric(12,2) not null default 0, status text not null default 'Новий' check(status in ('Новий','Підтверджено','Відправлено','Виконано','Скасовано','Повернення')));
create table public.expenses (id uuid primary key default gen_random_uuid(), created_at timestamptz not null default now(), name text not null, amount numeric(12,2) not null check(amount>=0));
create table public.settings (id int primary key check(id=1), shop_name text not null default 'SmartMarket UA', contact text not null default '', delivery text not null default 'Доставка Новою поштою по Україні');
insert into public.settings(id) values(1);
alter table public.products enable row level security;
alter table public.costs enable row level security;
alter table public.orders enable row level security;
alter table public.expenses enable row level security;
alter table public.settings enable row level security;
create policy catalog_read on public.products for select to anon, authenticated using(active or public.is_admin());
create policy catalog_admin on public.products for all to authenticated using(public.is_admin()) with check(public.is_admin());
create policy costs_admin on public.costs for all to authenticated using(public.is_admin()) with check(public.is_admin());
create policy orders_admin on public.orders for all to authenticated using(public.is_admin()) with check(public.is_admin());
create policy expenses_admin on public.expenses for all to authenticated using(public.is_admin()) with check(public.is_admin());
create policy settings_read on public.settings for select to anon,authenticated using(true);
create policy settings_admin on public.settings for all to authenticated using(public.is_admin()) with check(public.is_admin());
-- Orders are requests, not stock reservations. Prices and costs are calculated on the server.
create function public.place_order(p_customer text,p_phone text,p_delivery text,p_items jsonb) returns uuid language plpgsql security definer set search_path=public as $$
declare r record; p record; lines jsonb := '[]'; total_price numeric := 0; total_cost numeric := 0; order_id uuid; n integer;
begin
 if length(trim(p_customer)) not between 2 and 100 or length(trim(p_phone)) not between 7 and 30 or length(trim(p_delivery)) not between 3 and 500 then raise exception 'Перевірте контактні дані'; end if;
 if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 30 then raise exception 'Некоректний кошик'; end if;
 for r in select (v->>'id')::uuid as pid, sum((v->>'qty')::integer) as qty from jsonb_array_elements(p_items) v group by 1 loop
  if r.qty is null or r.qty not between 1 and 100 then raise exception 'Некоректна кількість'; end if;
  select a.*, coalesce(c.cost,0)+coalesce(c.extra,0) as unit_cost into p from public.products a left join public.costs c on c.product_id=a.id where a.id=r.pid and a.active;
  if not found or p.stock<r.qty then raise exception 'Товар недоступний або недостатньо залишку'; end if;
  lines := lines || jsonb_build_array(jsonb_build_object('id',p.id,'name',p.name,'qty',r.qty,'price',p.price));
  total_price := total_price+p.price*r.qty; total_cost := total_cost+p.unit_cost*r.qty;
 end loop;
 insert into public.orders(customer,phone,delivery,items,total,cost) values(trim(p_customer),trim(p_phone),trim(p_delivery),lines,total_price,total_cost) returning id into order_id;
 return order_id;
end $$;
revoke all on function public.place_order(text,text,text,jsonb) from public;
grant execute on function public.place_order(text,text,text,jsonb) to anon,authenticated;
-- Stock is deducted when an admin completes an order, restored if completion is reversed.
create function public.order_stock() returns trigger language plpgsql set search_path=public as $$
declare x jsonb; n integer;
begin
 if old.status <> 'Виконано' and new.status='Виконано' then
  for x in select value from jsonb_array_elements(new.items) order by value->>'id' loop
   update public.products set stock=stock-(x->>'qty')::integer where id=(x->>'id')::uuid and stock >= (x->>'qty')::integer;
   if not found then raise exception 'Недостатньо товару на складі'; end if;
  end loop;
 elsif old.status='Виконано' and new.status <> 'Виконано' then
  for x in select value from jsonb_array_elements(old.items) loop update public.products set stock=stock+(x->>'qty')::integer where id=(x->>'id')::uuid; end loop;
 end if;
 return new;
end $$;
create trigger order_stock_trigger before update of status on public.orders for each row execute function public.order_stock();
-- Public product image bucket. Upload restricted to administrators.
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types) values('product-images','product-images',true,5242880,array['image/jpeg','image/png','image/webp','image/gif']) on conflict(id) do nothing;
create policy product_image_admin_insert on storage.objects for insert to authenticated with check(bucket_id='product-images' and public.is_admin());
create policy product_image_admin_delete on storage.objects for delete to authenticated using(bucket_id='product-images' and public.is_admin());
-- IMPORTANT: Replace the email below, then run this separate statement in SQL Editor:
-- insert into public.admins(user_id) select id from auth.users where email='YOUR_EMAIL';
