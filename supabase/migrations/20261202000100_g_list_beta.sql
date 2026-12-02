create or replace function public.is_g_list_admin()
returns boolean language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from auth.users
    where id = auth.uid() and email = 'simone.cole2@gmail.com'
      and email_confirmed_at is not null
  );
$$;
revoke execute on function public.is_g_list_admin() from public, anon;
grant execute on function public.is_g_list_admin() to authenticated;

revoke insert, update on public.loyalty_members from anon, authenticated;
create policy g_list_admin_read_members on public.loyalty_members
  for select to authenticated using ((select public.is_g_list_admin()));
create policy g_list_admin_read_referrals on public.loyalty_referrals
  for select to authenticated using ((select public.is_g_list_admin()));
create policy g_list_admin_read_transactions on public.loyalty_transactions
  for select to authenticated using ((select public.is_g_list_admin()));

alter table public.loyalty_transactions drop constraint loyalty_transactions_type_check;
alter table public.loyalty_transactions add constraint loyalty_transactions_type_check
  check (type in ('earn_purchase','earn_signup','earn_birthday_entry','earn_review',
                  'earn_referral','earn_referred','earn_first_order','earn_birthday_bonus',
                  'redeem','admin_adjust','earn_referral_signup','earn_social','earn_gift_card'));

CREATE OR REPLACE FUNCTION public.award_points(p_member_id uuid, p_type text, p_points integer, p_desc text DEFAULT NULL::text, p_order_ref text DEFAULT NULL::text, p_order_amt integer DEFAULT NULL::integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_multiplier NUMERIC := 1.0;
  v_tier       TEXT;
  v_final      INTEGER;
  v_new_total  INTEGER;
BEGIN
  SELECT tier, total_points_earned INTO v_tier, v_new_total
  FROM loyalty_members WHERE id = p_member_id FOR UPDATE;

  IF p_type = 'earn_purchase' THEN
    IF v_tier = 'insider' THEN v_multiplier := 1.25;
    ELSIF v_tier = 'gold'  THEN v_multiplier := 1.5;
    END IF;
  END IF;

  v_final     := FLOOR(p_points * v_multiplier);
  v_new_total := v_new_total + GREATEST(v_final, 0);

  INSERT INTO loyalty_transactions
    (member_id, type, points, description, order_ref, order_amount_cents)
  VALUES
    (p_member_id, p_type, v_final, p_desc, p_order_ref, p_order_amt);

  UPDATE loyalty_members
  SET points_balance      = points_balance + v_final,
      total_points_earned = v_new_total,
      tier = CASE
        WHEN v_new_total >= 5000 THEN 'gold'
        WHEN v_new_total >= 1000 THEN 'insider'
        ELSE tier
      END
  WHERE id = p_member_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.complete_loyalty_signup(p_name text, p_phone text DEFAULT NULL::text, p_ref_code text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_member   loyalty_members;
  v_referrer loyalty_members;
  v_xmas     BOOLEAN;
  v_bonus    INTEGER;
BEGIN
  SELECT * INTO v_member FROM loyalty_members WHERE auth_user_id = auth.uid() FOR UPDATE;
  IF NOT FOUND THEN RETURN 'error:not_found'; END IF;
  IF EXISTS (SELECT 1 FROM loyalty_transactions WHERE member_id = v_member.id AND type = 'earn_signup') OR v_member.total_points_earned > 0 THEN RETURN 'error:already_completed'; END IF;

  v_xmas  := (SELECT created_at FROM auth.users WHERE id = auth.uid()) < TIMESTAMPTZ '2026-12-21 00:00:00 America/Toronto';
  v_bonus := CASE WHEN v_xmas THEN 500 ELSE 100 END;

  UPDATE loyalty_members
  SET name = coalesce(nullif(left(btrim(p_name), 120), ''), v_member.name), phone = left(p_phone, 40), xmas_promo = v_xmas
  WHERE id = v_member.id;

  PERFORM award_points(v_member.id, 'earn_signup', v_bonus,
    CASE WHEN v_xmas THEN 'Welcome to The G List — Christmas signup bonus!'
                     ELSE 'Welcome to The G List!' END);

  IF p_ref_code IS NOT NULL AND p_ref_code != '' THEN
    SELECT * INTO v_referrer
    FROM loyalty_members WHERE referral_code = upper(p_ref_code) AND id != v_member.id;
    IF FOUND THEN
      -- New member gets 100 pts for joining via referral
      UPDATE loyalty_members SET referred_by = v_referrer.id WHERE id = v_member.id;
      PERFORM award_points(v_member.id, 'earn_referred', 100, 'Joined via a friend — bonus points!');

      -- Referrer gets 100 pts immediately when their friend signs up
      PERFORM award_points(v_referrer.id, 'earn_referral_signup', 100,
        'A friend signed up using your invite link');

      -- Create pending referral (500 more pts for referrer when friend places first order)
      INSERT INTO loyalty_referrals (referrer_id, referred_id)
      VALUES (v_referrer.id, v_member.id)
      ON CONFLICT (referred_id) DO NOTHING;
    END IF;
  END IF;

  RETURN 'ok:' || v_bonus;
END;
$function$;

CREATE OR REPLACE FUNCTION public.set_member_birthday(p_birthday date)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE v_member loyalty_members;
BEGIN
  IF p_birthday IS NULL OR p_birthday > (now() AT TIME ZONE 'America/Toronto')::date
    THEN RETURN 'error:invalid_birthday'; END IF;
  SELECT * INTO v_member FROM loyalty_members WHERE auth_user_id = auth.uid() FOR UPDATE;
  IF NOT FOUND                     THEN RETURN 'error:not_found'; END IF;
  IF v_member.birthday IS NOT NULL THEN RETURN 'error:already_set'; END IF;
  UPDATE loyalty_members SET birthday = p_birthday, birthday_points_awarded = TRUE WHERE id = v_member.id;
  PERFORM award_points(v_member.id, 'earn_birthday_entry', 100, 'Birthday entered — 100 bonus points!');
  RETURN 'ok';
END;
$function$;

CREATE OR REPLACE FUNCTION public.redeem_points(p_member_id uuid, p_points integer)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_balance    INTEGER;
  v_xmas_promo BOOLEAN;
  v_min        INTEGER;
  v_code       TEXT;
BEGIN
  SELECT points_balance, xmas_promo
  INTO v_balance, v_xmas_promo
  FROM loyalty_members WHERE id = p_member_id AND auth_user_id = auth.uid() FOR UPDATE;
  IF NOT FOUND THEN RETURN 'error:not_found'; END IF;

  v_min := CASE WHEN v_xmas_promo THEN 500 ELSE 1000 END;

  IF p_points < v_min          THEN RETURN 'error:minimum_' || v_min; END IF;
  IF p_points % 500 != 0       THEN RETURN 'error:multiple_of_500'; END IF;
  IF v_balance < p_points      THEN RETURN 'error:insufficient'; END IF;

  v_code := 'G-' || upper(substring(replace(gen_random_uuid()::TEXT,'-','') FROM 1 FOR 8));

  INSERT INTO loyalty_transactions (member_id, type, points, description)
  VALUES (p_member_id, 'redeem', -p_points, 'Redeemed — code ' || v_code);

  UPDATE loyalty_members SET points_balance = points_balance - p_points WHERE id = p_member_id;

  RETURN 'ok:' || v_code;
END;
$function$;


revoke execute on function public.award_points(uuid,text,integer,text,text,integer) from public, anon, authenticated;
revoke execute on function public.redeem_points(uuid,integer) from public, anon, authenticated;
revoke execute on function public.submit_review_claim(text) from public, anon, authenticated;
revoke execute on function public.complete_loyalty_signup(text,text,text), public.set_member_birthday(date) from public, anon;
grant execute on function public.complete_loyalty_signup(text,text,text), public.set_member_birthday(date) to authenticated;

create function public.admin_award_loyalty_points(
  p_member_id uuid, p_type text, p_points integer, p_desc text default null,
  p_order_ref text default null, p_order_amt integer default null
) returns void language plpgsql security definer set search_path = ''
as $$
begin
  if not public.is_g_list_admin() then raise exception 'Admin access required'; end if;
  if p_type not in ('earn_purchase','admin_adjust','earn_gift_card') then
    raise exception 'Invalid award type';
  end if;
  if p_type in ('earn_purchase','earn_gift_card') then
    if coalesce(p_points, 0) <= 0 or nullif(btrim(p_order_ref), '') is null then
      raise exception 'Enter positive points and the order or receipt number';
    end if;
    perform pg_advisory_xact_lock(hashtextextended(p_type || ':' || lower(btrim(p_order_ref)), 0));
    if exists (select 1 from public.loyalty_transactions
      where type = p_type and lower(btrim(order_ref)) = lower(btrim(p_order_ref))) then
      raise exception 'Points have already been awarded for that order';
    end if;
  end if;
  perform public.award_points(p_member_id, p_type, p_points, p_desc, p_order_ref, p_order_amt);
end;
$$;

create function public.admin_complete_g_list_referral(p_id uuid)
returns void language plpgsql security definer set search_path = ''
as $$
declare v_claim public.loyalty_referrals;
begin
  if not public.is_g_list_admin() then raise exception 'Admin access required'; end if;
  update public.loyalty_referrals set status = 'completed', completed_at = now()
    where id = p_id and status = 'pending' returning * into v_claim;
  if not found then raise exception 'Referral has already been processed'; end if;
  perform public.award_points(v_claim.referrer_id, 'earn_referral', 500, 'A friend placed their first order');
end;
$$;

create table public.loyalty_social_claims (
  id uuid primary key default gen_random_uuid(),
  member_id uuid not null references public.loyalty_members(id) on delete cascade,
  month date not null,
  proof text not null check (length(proof) between 1 and 500),
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now(),
  unique (member_id, month)
);
alter table public.loyalty_social_claims enable row level security;
revoke all on public.loyalty_social_claims from public, anon, authenticated;
grant select on public.loyalty_social_claims to authenticated;
create policy g_list_admin_read_social_claims on public.loyalty_social_claims
  for select to authenticated using ((select public.is_g_list_admin()));

create function public.my_social_claim_status()
returns text language sql stable security definer set search_path = ''
as $$
  select c.status from public.loyalty_social_claims c join public.loyalty_members m on m.id = c.member_id
  where m.auth_user_id = auth.uid()
    and c.month = date_trunc('month', now() at time zone 'America/Toronto')::date;
$$;

create function public.submit_social_claim(p_proof text)
returns text language plpgsql security definer set search_path = ''
as $$
declare v_member uuid; v_month date := date_trunc('month', now() at time zone 'America/Toronto')::date;
begin
  select id into v_member from public.loyalty_members where auth_user_id = auth.uid();
  if not found or coalesce(length(btrim(p_proof)), 0) not between 1 and 500 then
    raise exception 'Valid proof and membership required';
  end if;
  insert into public.loyalty_social_claims (member_id, month, proof)
    values (v_member, v_month, btrim(p_proof))
  on conflict (member_id, month) do update
    set proof = excluded.proof, status = 'pending', created_at = now()
    where loyalty_social_claims.status = 'rejected';
  return public.my_social_claim_status();
end;
$$;

create function public.admin_review_social_claim(p_id uuid, p_approve boolean)
returns void language plpgsql security definer set search_path = ''
as $$
declare v_claim public.loyalty_social_claims;
begin
  if not public.is_g_list_admin() then raise exception 'Admin access required'; end if;
  update public.loyalty_social_claims set status = case when p_approve then 'approved' else 'rejected' end
    where id = p_id and status = 'pending' returning * into v_claim;
  if not found then raise exception 'Claim has already been processed'; end if;
  if p_approve then
    perform public.award_points(v_claim.member_id, 'earn_social', 500,
      'Tagged A Slice of G on social media', v_claim.month::text);
  end if;
end;
$$;

revoke execute on function public.admin_award_loyalty_points(uuid,text,integer,text,text,integer),
  public.admin_complete_g_list_referral(uuid), public.my_social_claim_status(),
  public.submit_social_claim(text), public.admin_review_social_claim(uuid,boolean) from public, anon;
grant execute on function public.admin_award_loyalty_points(uuid,text,integer,text,text,integer),
  public.admin_complete_g_list_referral(uuid), public.my_social_claim_status(),
  public.submit_social_claim(text), public.admin_review_social_claim(uuid,boolean) to authenticated;
