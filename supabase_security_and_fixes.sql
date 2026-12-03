-- =============================================================================
-- KOTIZZ — CORRECTIF GLOBAL SÉCURITÉ, RLS, RPC & INTÉGRITÉ (IDEMPOTENT)
-- =============================================================================
-- À exécuter dans : Supabase Dashboard → SQL Editor → RUN
-- Compatible avec le schéma actuel (profiles, groups, group_members,
-- contributions, payouts, alerts, subscriptions, push_subscriptions, penalty_log).
-- =============================================================================

-- ─── 1. FONCTIONS HELPERS RLS (SECURITY DEFINER, sans récursion) ──────────────

CREATE OR REPLACE FUNCTION public.is_group_member(p_group_id UUID, p_user_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.group_members
    WHERE group_id = p_group_id
      AND user_id  = p_user_id
      AND status  <> 'left'
  );
$$;

CREATE OR REPLACE FUNCTION public.is_group_organizer(p_group_id UUID, p_user_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.groups
    WHERE id           = p_group_id
      AND organizer_id = p_user_id
  );
$$;

-- ─── 2. PROTECTION DES COLONNES SENSIBLES DE `profiles` ──────────────────────
-- Empêche un utilisateur authentifié de modifier son propre `plan`, `trust_score`,
-- `completed_cycles`, `disputes_count`, `phone_verified` ou `plan_expires_at` via REST.
-- Les triggers SECURITY DEFINER (owner postgres) et service_role ne sont pas bloqués.

CREATE OR REPLACE FUNCTION public.protect_profile_sensitive_columns()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF current_user IN ('authenticated', 'anon') THEN
    IF NEW.plan IS DISTINCT FROM OLD.plan
       OR NEW.plan_expires_at IS DISTINCT FROM OLD.plan_expires_at
       OR NEW.trust_score IS DISTINCT FROM OLD.trust_score
       OR NEW.completed_cycles IS DISTINCT FROM OLD.completed_cycles
       OR NEW.disputes_count IS DISTINCT FROM OLD.disputes_count
       OR NEW.phone_verified IS DISTINCT FROM OLD.phone_verified THEN
      RAISE EXCEPTION 'forbidden: protected profile columns cannot be modified directly';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_protect_profile_sensitive_columns ON public.profiles;
CREATE TRIGGER trg_protect_profile_sensitive_columns
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW
  EXECUTE FUNCTION public.protect_profile_sensitive_columns();

-- ─── 3. RLS STRICTE SUR `groups` & `group_members` ───────────────────────────
-- Supprime les failles `OR invite_code IS NOT NULL` et `user_id = auth.uid()` sur INSERT.

ALTER TABLE public.groups ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.group_members ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "groups_select" ON public.groups;
DROP POLICY IF EXISTS "Users can view groups they are part of or organize" ON public.groups;
CREATE POLICY "groups_select" ON public.groups
  FOR SELECT
  TO authenticated
  USING (
    organizer_id = auth.uid()
    OR public.is_group_member(id, auth.uid())
  );

DROP POLICY IF EXISTS "groups_insert" ON public.groups;
DROP POLICY IF EXISTS "Organizers can create groups" ON public.groups;
CREATE POLICY "groups_insert" ON public.groups
  FOR INSERT
  TO authenticated
  WITH CHECK (organizer_id = auth.uid());

DROP POLICY IF EXISTS "groups_update" ON public.groups;
DROP POLICY IF EXISTS "Organizers can update their groups" ON public.groups;
CREATE POLICY "groups_update" ON public.groups
  FOR UPDATE
  TO authenticated
  USING (organizer_id = auth.uid())
  WITH CHECK (organizer_id = auth.uid());

DROP POLICY IF EXISTS "groups_delete" ON public.groups;
CREATE POLICY "groups_delete" ON public.groups
  FOR DELETE
  TO authenticated
  USING (organizer_id = auth.uid());

DROP POLICY IF EXISTS "group_members_select" ON public.group_members;
DROP POLICY IF EXISTS "Members can view participants of their groups" ON public.group_members;
CREATE POLICY "group_members_select" ON public.group_members
  FOR SELECT
  TO authenticated
  USING (
    user_id = auth.uid()
    OR public.is_group_organizer(group_id, auth.uid())
    OR public.is_group_member(group_id, auth.uid())
  );

DROP POLICY IF EXISTS "group_members_insert" ON public.group_members;
DROP POLICY IF EXISTS "Organizers or users can add members" ON public.group_members;
-- Seul l'organisateur (ou la RPC join_group_by_code SECURITY DEFINER) peut ajouter des membres
CREATE POLICY "group_members_insert" ON public.group_members
  FOR INSERT
  TO authenticated
  WITH CHECK (
    public.is_group_organizer(group_id, auth.uid())
  );

DROP POLICY IF EXISTS "group_members_update" ON public.group_members;
CREATE POLICY "group_members_update" ON public.group_members
  FOR UPDATE
  TO authenticated
  USING (public.is_group_organizer(group_id, auth.uid()))
  WITH CHECK (public.is_group_organizer(group_id, auth.uid()));

DROP POLICY IF EXISTS "group_members_delete" ON public.group_members;
CREATE POLICY "group_members_delete" ON public.group_members
  FOR DELETE
  TO authenticated
  USING (
    user_id = auth.uid()
    OR public.is_group_organizer(group_id, auth.uid())
  );

-- ─── 4. RPC `join_group_by_code` CORRIGÉE ────────────────────────────────────
-- • Bloque les groupes terminés/annulés
-- • Distingue un membre banni (`status = 'left'`) avec 'banned'
-- • Exclut les membres bannis du décompte des places occupées
-- • Vérifie le quota FREE/PRO via `can_add_member`
-- • Attribue le plus petit `turn_order` disponible sans trous

CREATE OR REPLACE FUNCTION public.join_group_by_code(p_code TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_group         RECORD;
  v_user_id       UUID := auth.uid();
  v_existing      RECORD;
  v_member_count  INT;
  v_max_members   INT;
  v_next_turn     INT;
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'unauthenticated');
  END IF;

  SELECT id, name, max_members, organizer_id, status
  INTO v_group
  FROM public.groups
  WHERE UPPER(TRIM(invite_code)) = UPPER(TRIM(p_code))
  LIMIT 1;

  IF v_group.id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'invalid_code');
  END IF;

  IF v_group.status IN ('completed', 'cancelled') THEN
    RETURN jsonb_build_object('success', false, 'error', 'group_closed');
  END IF;

  SELECT id, status
  INTO v_existing
  FROM public.group_members
  WHERE group_id = v_group.id AND user_id = v_user_id
  LIMIT 1;

  IF v_existing.id IS NOT NULL THEN
    IF v_existing.status = 'left' THEN
      RETURN jsonb_build_object('success', false, 'error', 'banned');
    END IF;
    RETURN jsonb_build_object('success', false, 'error', 'already_member');
  END IF;

  v_max_members := COALESCE(v_group.max_members, 5);

  SELECT COUNT(*)
  INTO v_member_count
  FROM public.group_members
  WHERE group_id = v_group.id
    AND status <> 'left';

  IF v_member_count >= v_max_members THEN
    RETURN jsonb_build_object('success', false, 'error', 'group_full');
  END IF;

  IF NOT public.can_add_member(v_group.id, v_group.organizer_id) THEN
    RETURN jsonb_build_object('success', false, 'error', 'member_limit_reached');
  END IF;

  SELECT COALESCE(
    (
      SELECT s.t
      FROM generate_series(1, v_max_members) AS s(t)
      WHERE NOT EXISTS (
        SELECT 1 FROM public.group_members gm
        WHERE gm.group_id = v_group.id
          AND gm.status <> 'left'
          AND gm.turn_order = s.t
      )
      ORDER BY s.t ASC
      LIMIT 1
    ),
    v_member_count + 1
  )
  INTO v_next_turn;

  INSERT INTO public.group_members (id, group_id, user_id, turn_order, status, joined_at)
  VALUES (gen_random_uuid(), v_group.id, v_user_id, v_next_turn, 'confirmed', NOW());

  -- Passe automatiquement le groupe à 'active' dès qu'il est complet ou rejoint
  IF v_group.status = 'draft' AND (v_member_count + 1) >= v_max_members THEN
    UPDATE public.groups SET status = 'active' WHERE id = v_group.id;
  END IF;

  RETURN jsonb_build_object(
    'success',      true,
    'group_id',     v_group.id,
    'group_name',   v_group.name,
    'turn_order',   v_next_turn,
    'organizer_id', v_group.organizer_id,
    'max_members',  v_max_members
  );
END;
$$;

GRANT EXECUTE ON FUNCTION public.join_group_by_code(TEXT) TO authenticated;

-- ─── 5. RLS & TRIGGER DE PROTECTION SUR `contributions` ────────────────────────
-- Empêche un membre simple de s'auto-confirmer ('confirmed' / 'late') ou de modifier le montant.

ALTER TABLE public.contributions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view contributions in their groups" ON public.contributions;
DROP POLICY IF EXISTS "Users can submit their contributions" ON public.contributions;
DROP POLICY IF EXISTS "contributions_select" ON public.contributions;
DROP POLICY IF EXISTS "contributions_insert" ON public.contributions;
DROP POLICY IF EXISTS "contributions_update" ON public.contributions;
DROP POLICY IF EXISTS "contributions_delete" ON public.contributions;

CREATE POLICY "contributions_select" ON public.contributions
  FOR SELECT
  TO authenticated
  USING (
    user_id = auth.uid()
    OR public.is_group_organizer(group_id, auth.uid())
    OR public.is_group_member(group_id, auth.uid())
  );

CREATE POLICY "contributions_insert" ON public.contributions
  FOR INSERT
  TO authenticated
  WITH CHECK (
    (user_id = auth.uid() AND public.is_group_member(group_id, auth.uid()))
    OR public.is_group_organizer(group_id, auth.uid())
  );

CREATE POLICY "contributions_update" ON public.contributions
  FOR UPDATE
  TO authenticated
  USING (
    (user_id = auth.uid() AND public.is_group_member(group_id, auth.uid()))
    OR public.is_group_organizer(group_id, auth.uid())
  );

CREATE POLICY "contributions_delete" ON public.contributions
  FOR DELETE
  TO authenticated
  USING (public.is_group_organizer(group_id, auth.uid()));

CREATE OR REPLACE FUNCTION public.protect_contribution_status()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF current_user IN ('authenticated', 'anon') THEN
    IF NOT public.is_group_organizer(NEW.group_id, auth.uid()) THEN
      IF TG_OP = 'INSERT' THEN
        NEW.payment_status := 'pending';
      ELSIF TG_OP = 'UPDATE' THEN
        IF OLD.payment_status IN ('confirmed', 'late') THEN
          RAISE EXCEPTION 'forbidden: confirmed contribution cannot be modified by member';
        END IF;
        NEW.payment_status := 'pending';
        NEW.amount := OLD.amount;
      END IF;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_protect_contribution_status ON public.contributions;
CREATE TRIGGER trg_protect_contribution_status
  BEFORE INSERT OR UPDATE ON public.contributions
  FOR EACH ROW
  EXECUTE FUNCTION public.protect_contribution_status();

-- ─── 6. SÉCURISATION DE `alerts` & DE LA RPC `create_alert` ───────────────────
-- Supprime toute insertion directe arbitraire et restreint `create_alert` aux membres du même groupe.

ALTER TABLE public.alerts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view their own alerts" ON public.alerts;
DROP POLICY IF EXISTS "alerts_select_own" ON public.alerts;
CREATE POLICY "alerts_select_own" ON public.alerts
  FOR SELECT
  TO authenticated
  USING (user_id = auth.uid());

DROP POLICY IF EXISTS "Users can update their own alerts (mark read)" ON public.alerts;
DROP POLICY IF EXISTS "alerts_update_own" ON public.alerts;
CREATE POLICY "alerts_update_own" ON public.alerts
  FOR UPDATE
  TO authenticated
  USING (user_id = auth.uid())
  WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "alerts_delete_own" ON public.alerts;
CREATE POLICY "alerts_delete_own" ON public.alerts
  FOR DELETE
  TO authenticated
  USING (user_id = auth.uid());

DROP INDEX IF EXISTS public.idx_alerts_dedupe_key;
CREATE UNIQUE INDEX IF NOT EXISTS alerts_dedupe_key_unique
  ON public.alerts (dedupe_key);

CREATE OR REPLACE FUNCTION public.create_alert(
  p_user_id UUID,
  p_group_id UUID DEFAULT NULL,
  p_type TEXT DEFAULT 'system',
  p_title TEXT DEFAULT 'Notification Kotizz',
  p_body TEXT DEFAULT NULL,
  p_dedupe_key TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_caller_id UUID := auth.uid();
  v_alert_id  UUID;
BEGIN
  IF current_user IN ('authenticated', 'anon') THEN
    IF v_caller_id IS NULL THEN
      RAISE EXCEPTION 'unauthenticated';
    END IF;

    IF p_user_id IS DISTINCT FROM v_caller_id THEN
      IF p_group_id IS NULL THEN
        RAISE EXCEPTION 'forbidden: group_id required to notify another user';
      END IF;

      IF NOT (
        (public.is_group_member(p_group_id, v_caller_id) OR public.is_group_organizer(p_group_id, v_caller_id))
        AND
        (public.is_group_member(p_group_id, p_user_id) OR public.is_group_organizer(p_group_id, p_user_id))
      ) THEN
        RAISE EXCEPTION 'forbidden: caller and recipient must belong to the same group';
      END IF;
    END IF;
  END IF;

  INSERT INTO public.alerts (
    user_id,
    group_id,
    type,
    title,
    body,
    is_read,
    dedupe_key
  )
  VALUES (
    p_user_id,
    p_group_id,
    COALESCE(p_type, 'system'),
    COALESCE(p_title, 'Notification Kotizz'),
    p_body,
    FALSE,
    p_dedupe_key
  )
  ON CONFLICT (dedupe_key) DO NOTHING
  RETURNING id INTO v_alert_id;

  RETURN jsonb_build_object(
    'success',  TRUE,
    'alert_id', v_alert_id
  );
END;
$$;

GRANT EXECUTE ON FUNCTION public.create_alert(UUID, UUID, TEXT, TEXT, TEXT, TEXT) TO authenticated;

-- ─── 7. RLS SUR `payouts` & CONTRAINTES D'UNICITÉ ────────────────────────────

ALTER TABLE public.payouts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view payouts of their groups" ON public.payouts;
DROP POLICY IF EXISTS "payouts_select" ON public.payouts;
CREATE POLICY "payouts_select" ON public.payouts
  FOR SELECT
  TO authenticated
  USING (
    recipient_id = auth.uid()
    OR public.is_group_member(group_id, auth.uid())
    OR public.is_group_organizer(group_id, auth.uid())
  );

DROP POLICY IF EXISTS "payouts_insert" ON public.payouts;
CREATE POLICY "payouts_insert" ON public.payouts
  FOR INSERT
  TO authenticated
  WITH CHECK (public.is_group_organizer(group_id, auth.uid()));

DROP POLICY IF EXISTS "payouts_update" ON public.payouts;
CREATE POLICY "payouts_update" ON public.payouts
  FOR UPDATE
  TO authenticated
  USING (public.is_group_organizer(group_id, auth.uid()))
  WITH CHECK (public.is_group_organizer(group_id, auth.uid()));

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'payouts_group_turn_unique'
      AND conrelid = 'public.payouts'::regclass
  ) THEN
    ALTER TABLE public.payouts
      ADD CONSTRAINT payouts_group_turn_unique UNIQUE (group_id, turn_number);
  END IF;
EXCEPTION WHEN others THEN
  RAISE NOTICE 'payouts_group_turn_unique skipped: %', SQLERRM;
END;
$$;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'unique_group_user'
      AND conrelid = 'public.group_members'::regclass
  ) THEN
    ALTER TABLE public.group_members
      ADD CONSTRAINT unique_group_user UNIQUE (group_id, user_id);
  END IF;
EXCEPTION WHEN others THEN
  RAISE NOTICE 'unique_group_user skipped: %', SQLERRM;
END;
$$;

-- ─── 8. UNIFICATION DE LA RPC DE RAPPEL POUR L'EDGE FUNCTION ─────────────────

DROP FUNCTION IF EXISTS public.get_unpaid_members_for_reminder();
CREATE OR REPLACE FUNCTION public.get_unpaid_members_for_reminder()
RETURNS TABLE (
  user_id             UUID,
  group_id            UUID,
  fcm_token           TEXT,
  full_name           TEXT,
  group_name          TEXT,
  current_turn        INT,
  contribution_amount NUMERIC,
  currency            TEXT,
  days_until_turn     INT
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    p.id AS user_id,
    g.id AS group_id,
    p.fcm_token,
    COALESCE(p.full_name, p.username, 'Membre')::TEXT AS full_name,
    g.name::TEXT AS group_name,
    g.current_turn::INT AS current_turn,
    g.contribution_amount::NUMERIC AS contribution_amount,
    g.currency::TEXT AS currency,
    GREATEST(0,
      EXTRACT(day FROM
        (COALESCE(g.start_date::date, NOW()::date) + ((g.current_turn - 1) * interval '30 days'))
        - NOW()::date
      )::INT
    ) AS days_until_turn
  FROM public.group_members gm
  JOIN public.profiles p ON p.id = gm.user_id
  JOIN public.groups g   ON g.id = gm.group_id
  WHERE g.status = 'active'
    AND gm.status = 'confirmed'
    AND p.push_enabled IS DISTINCT FROM false
    AND NOT EXISTS (
      SELECT 1 FROM public.contributions c
      WHERE c.group_id = g.id
        AND c.user_id  = gm.user_id
        AND c.turn_number = g.current_turn
        AND c.payment_status IN ('confirmed', 'late')
    );
$$;

DROP FUNCTION IF EXISTS public.get_late_unpaid_members();
CREATE OR REPLACE FUNCTION public.get_late_unpaid_members()
RETURNS TABLE (
  user_id             UUID,
  group_id            UUID,
  fcm_token           TEXT,
  full_name           TEXT,
  group_name          TEXT,
  current_turn        INT,
  contribution_amount NUMERIC,
  currency            TEXT
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    p.id AS user_id,
    g.id AS group_id,
    p.fcm_token,
    COALESCE(p.full_name, p.username, 'Membre')::TEXT AS full_name,
    g.name::TEXT AS group_name,
    g.current_turn::INT AS current_turn,
    g.contribution_amount::NUMERIC AS contribution_amount,
    g.currency::TEXT AS currency
  FROM public.group_members gm
  JOIN public.profiles p ON p.id = gm.user_id
  JOIN public.groups g   ON g.id = gm.group_id
  WHERE g.status = 'active'
    AND gm.status = 'confirmed'
    AND p.push_enabled IS DISTINCT FROM false
    AND NOT EXISTS (
      SELECT 1 FROM public.contributions c
      WHERE c.group_id = g.id
        AND c.user_id  = gm.user_id
        AND c.turn_number = g.current_turn
        AND c.payment_status IN ('confirmed', 'late')
    )
    AND (
      COALESCE(g.start_date::date, NOW()::date)
      + ((g.current_turn - 1) * interval '30 days')
    ) <= NOW()::date - interval '2 days';
$$;

-- ─── 9. SUPPRESSION DE COMPTE ROBUSTE (SANS ÉCHEC DE FK) ──────────────────────

CREATE OR REPLACE FUNCTION public.delete_user_account()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'unauthenticated';
  END IF;

  -- Nettoie explicitement les tables dépendantes si les FK ne sont pas en CASCADE
  DELETE FROM public.penalty_log WHERE user_id = v_uid;
  DELETE FROM public.push_subscriptions WHERE user_id = v_uid;
  DELETE FROM public.alerts WHERE user_id = v_uid;
  DELETE FROM public.subscriptions WHERE user_id = v_uid;
  DELETE FROM public.payouts WHERE recipient_id = v_uid;
  DELETE FROM public.contributions WHERE user_id = v_uid;
  DELETE FROM public.group_members WHERE user_id = v_uid;
  DELETE FROM public.groups WHERE organizer_id = v_uid;
  DELETE FROM public.profiles WHERE id = v_uid;
  DELETE FROM auth.users WHERE id = v_uid;
END;
$$;
