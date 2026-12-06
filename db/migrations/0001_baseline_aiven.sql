-- ============================================================================
-- 0001_baseline_aiven.sql — Deterministically Transformed for Aiven PostgreSQL
-- Source: JetBatu/docamin (0001_baseline.sql)
-- DO NOT EDIT MANUALLY. Regenerate via: npm run transform
-- ============================================================================
-- ============================================================================
-- 0001_baseline.sql — Docamin Consolidated Schema Baseline
-- Generated via PostgreSQL (pg_dump (PostgreSQL) 17.12 (Homebrew)) from QFE migration chain 0001..0063.
-- Verified with zero catalog diff across pg_policies, pg_proc, relacl, constraints, indexes, and triggers.
-- ============================================================================


-- Lock default privileges upfront so tables/functions receive ONLY explicit grants below
-- (matches 0062/0063 default privilege state even when target host pre-sets default grants).
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM public, anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON SEQUENCES FROM public, anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON FUNCTIONS FROM public, anon, authenticated;

--
-- PostgreSQL database dump
--


-- Dumped from database version 17.12 (Homebrew)
-- Dumped by pg_dump version 17.12 (Homebrew)

SET check_function_bodies = false;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA IF NOT EXISTS public;


--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--



--
-- Name: claim_translation_job(text, timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.claim_translation_job(p_worker text, p_stale_before timestamp with time zone) RETURNS TABLE(id uuid, course_id uuid, target_language text, status text, total_items integer)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  return query
  with claimed as (
    select j.id
    from public.translation_jobs j
    where j.status in ('queued', 'retrying')
       or (j.status = 'processing' and j.updated_at < p_stale_before)
    order by j.created_at asc, j.id asc
    for update of j skip locked
    limit 1
  )
  update public.translation_jobs j
  set status = 'processing',
      current_step = 'Claimed by worker ' || p_worker,
      updated_at = now()
  from claimed
  where j.id = claimed.id
  returning j.id, j.course_id, j.target_language, j.status, j.total_items;
end;
$$;


--
-- Name: delete_my_account(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_my_account() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_user uuid := (SELECT auth.uid());
  v_email text;
  v_redacted_email text;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  IF EXISTS (SELECT 1 FROM public.dm_platform_admins WHERE user_id = v_user) THEN
    RAISE EXCEPTION 'Platform administrator accounts cannot be self-deleted';
  END IF;

  SELECT lower(btrim(email)) INTO v_email FROM auth.users WHERE id = v_user;

  UPDATE public.dm_organizations o
     SET is_deleted = true, deleted_at = now(), updated_at = now()
   WHERE o.is_deleted = false
     AND EXISTS (
       SELECT 1 FROM public.dm_memberships m
        WHERE m.organization_id = o.id AND m.user_id = v_user AND 'Owner' = ANY (m.roles)
     )
     AND NOT EXISTS (
       SELECT 1 FROM public.dm_memberships m
        WHERE m.organization_id = o.id AND m.user_id <> v_user AND 'Owner' = ANY (m.roles)
     );

  UPDATE public.dm_audit_logs
     SET user_name = 'Deleted user', ip_address = NULL
   WHERE user_id = v_user;

  IF v_email IS NOT NULL AND v_email <> '' THEN
    v_redacted_email := 'deleted-' || encode(extensions.digest(convert_to(v_email, 'UTF8'), 'sha256'), 'hex') || '@deleted.invalid';
  END IF;

  IF v_redacted_email IS NOT NULL THEN
    DELETE FROM public.dm_invitations
     WHERE lower(btrim(email)) = v_email
       AND accepted_at IS NULL;

    UPDATE public.dm_invitations
       SET email = v_redacted_email,
           updated_at = now()
     WHERE lower(btrim(email)) = v_email
       AND accepted_at IS NOT NULL;
  END IF;

  DELETE FROM public.dm_user_profiles WHERE user_id = v_user;
  DELETE FROM auth.users WHERE id = v_user;
END;
$$;


--
-- Name: dm_accept_invitation(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_accept_invitation(p_token_hash text, p_display_name text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_inv public.dm_invitations;
  v_email text;
begin
  if auth.uid() is null then
    raise exception 'not authenticated' using errcode = '42501';
  end if;
  select email into v_email from auth.users where id = auth.uid();
  select * into v_inv from public.dm_invitations
   where token_hash = p_token_hash and accepted_at is null and expires_at > now()
   for update;
  if v_inv.id is null then
    raise exception 'invitation not found or expired' using errcode = 'P0002';
  end if;
  if lower(v_inv.email) <> lower(coalesce(v_email, '')) then
    raise exception 'invitation is for another email address' using errcode = '42501';
  end if;
  insert into public.dm_memberships (user_id, organization_id, roles, is_default, display_name, email)
  values (auth.uid(), v_inv.organization_id, v_inv.roles,
          not exists (select 1 from public.dm_memberships where user_id = auth.uid()),
          coalesce(p_display_name, ''), v_email)
  on conflict (user_id, organization_id) do update
    set roles = (select array(select distinct unnest(public.dm_memberships.roles || excluded.roles))),
        updated_at = now();
  update public.dm_invitations set accepted_at = now(), updated_at = now() where id = v_inv.id;
  return v_inv.organization_id;
end;
$$;


--
-- Name: dm_audit_block_deletes(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_audit_block_deletes() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  -- Permit cascade cleanup ONLY when the parent dm_organizations row has already been deleted.
  if exists (select 1 from public.dm_organizations where id = old.organization_id) then
    raise exception 'Audit log entries are append-only and cannot be deleted'
      using errcode = '42501';
  end if;
  return old;
end;
$$;


--
-- Name: dm_audit_block_edits(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_audit_block_edits() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if new.id is distinct from old.id
     or new.organization_id is distinct from old.organization_id
     or new.entity_name is distinct from old.entity_name
     or new.entity_id is distinct from old.entity_id
     or new.action is distinct from old.action
     or new.details is distinct from old.details
     or new.created_at is distinct from old.created_at
     or new.prev_hash is distinct from old.prev_hash
     or new.row_hash is distinct from old.row_hash
     or (new.user_id is not null and new.user_id is distinct from old.user_id) then
    raise exception 'Audit log entries are immutable' using errcode = '42501';
  end if;
  return new;
end;
$$;


--
-- Name: dm_audit_chain_before_insert(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_audit_chain_before_insert() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform pg_advisory_xact_lock(hashtextextended('dm_audit:' || new.organization_id::text, 0));
  new.id := coalesce(new.id, gen_random_uuid());
  new.created_at := clock_timestamp();  -- distinct per row even within one transaction
  new.updated_at := new.created_at;
  select a.row_hash into new.prev_hash
    from public.dm_audit_logs a
   where a.organization_id = new.organization_id and a.row_hash is not null
   order by a.created_at desc, a.id desc
   limit 1;
  new.row_hash := public.dm_audit_row_hash(new.prev_hash, new.id, new.organization_id, new.entity_name,
    new.entity_id, new.action, new.details, new.created_at);
  return new;
end;
$$;


--
-- Name: dm_audit_document_delete(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_audit_document_delete() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  -- Prevent deletion of controlled documents (saved revisions or non-draft status)
  if old.status <> 'Draft' or old.current_revision >= 0 then
    raise exception 'Controlled documents cannot be deleted. Use withdraw instead.' using errcode = '42501';
  end if;

  insert into public.dm_audit_logs (
    organization_id,
    user_id,
    user_name,
    entity_name,
    entity_id,
    action,
    details
  ) values (
    old.organization_id,
    auth.uid(),
    coalesce(
      (select display_name from public.dm_memberships where organization_id = old.organization_id and user_id = auth.uid() limit 1),
      'System'
    ),
    'document',
    old.id,
    'deleted',
    jsonb_build_object(
      'number', old.document_number,
      'title', old.title,
      'status', old.status,
      'revision', old.current_revision
    )
  );

  return old;
end;
$$;


--
-- Name: dm_audit_row_hash(text, uuid, uuid, text, uuid, text, jsonb, timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_audit_row_hash(p_prev text, p_id uuid, p_org uuid, p_entity_name text, p_entity_id uuid, p_action text, p_details jsonb, p_created_at timestamp with time zone) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select encode(sha256(convert_to(
    coalesce(p_prev, '') || '|' || p_id::text || '|' || p_org::text || '|' || coalesce(p_entity_name, '') || '|' ||
    coalesce(p_entity_id::text, '') || '|' || coalesce(p_action, '') || '|' || coalesce(p_details::text, '{}') || '|' ||
    to_char(p_created_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US'),
    'UTF8')), 'hex');
$$;


--
-- Name: dm_can_edit_document(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_can_edit_document(p_org uuid, p_doc uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.dm_is_member(p_org)
    and exists (
      select 1
      from public.dm_documents d
      where d.id = p_doc
        and d.organization_id = p_org
        and (
          public.dm_has_role(p_org, array['Owner', 'Admin'])
          or (
            (
              not d.confidential
              or exists (
                select 1 from public.dm_document_acl a
                where a.document_id = d.id
                  and a.organization_id = p_org
                  and a.access = 'edit'
                  and (
                    (a.subject_type = 'user' and a.subject_user_id = (select auth.uid()))
                    or (a.subject_type = 'role' and public.dm_has_role(p_org, array[a.subject_role]))
                  )
              )
            )
            and (
              not exists (
                select 1 from public.dm_document_acl a
                where a.document_id = d.id
                  and a.organization_id = p_org
              )
              or exists (
                select 1 from public.dm_document_acl a
                where a.document_id = d.id
                  and a.organization_id = p_org
                  and a.access = 'edit'
                  and (
                    (a.subject_type = 'user' and a.subject_user_id = (select auth.uid()))
                    or (a.subject_type = 'role' and public.dm_has_role(p_org, array[a.subject_role]))
                  )
              )
            )
          )
        )
    );
$$;


--
-- Name: dm_check_approval_step_immutable(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_check_approval_step_immutable() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if old.decision <> 'Pending' then
    raise exception 'Completed approval steps cannot be modified (control of documented information)' using errcode = '42501';
  end if;
  return new;
end;
$$;


--
-- Name: dm_check_notification_immutable(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_check_notification_immutable() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if new.id <> old.id or new.organization_id <> old.organization_id or new.user_id <> old.user_id or new.type <> old.type or new.payload is distinct from old.payload or new.created_at <> old.created_at then
    raise exception 'Notification content cannot be altered' using errcode = '42501';
  end if;
  return new;
end;
$$;


--
-- Name: dm_consume_quota(uuid, text, text, integer, integer, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_consume_quota(p_user uuid, p_kind text, p_period text, p_limit integer, p_floor integer DEFAULT 0, p_tool text DEFAULT NULL::text) RETURNS TABLE(allowed boolean, new_used integer)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_current integer;
BEGIN
  IF p_kind NOT IN ('document', 'revision') THEN
    RAISE EXCEPTION 'invalid quota kind: %', p_kind;
  END IF;
  IF p_limit <= 0 THEN
    RETURN QUERY SELECT false, greatest(coalesce(p_floor, 0), 0);
    RETURN;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('dm_quota:' || p_user::text || ':' || p_kind || ':' || p_period));

  SELECT q.used INTO v_current
  FROM public.dm_quota_claims q
  WHERE q.user_id = p_user
    AND q.kind = p_kind
    AND q.period_start = p_period;

  v_current := greatest(coalesce(v_current, 0), coalesce(p_floor, 0), 0);

  IF v_current >= p_limit THEN
    INSERT INTO public.dm_quota_claims (user_id, kind, period_start, used, updated_at)
    VALUES (p_user, p_kind, p_period, v_current, now())
    ON CONFLICT (user_id, kind, period_start) DO UPDATE
      SET used = greatest(public.dm_quota_claims.used, excluded.used),
          updated_at = now();
    RETURN QUERY SELECT false, v_current;
    RETURN;
  END IF;

  v_current := v_current + 1;

  INSERT INTO public.dm_quota_claims (user_id, kind, period_start, used, updated_at)
  VALUES (p_user, p_kind, p_period, v_current, now())
  ON CONFLICT (user_id, kind, period_start) DO UPDATE
    SET used = v_current,
        updated_at = now();

  RETURN QUERY SELECT true, v_current;
END;
$$;


--
-- Name: dm_create_organization(text, text, text, integer, text, text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_create_organization(p_name text, p_sector text, p_country text, p_employee_count integer, p_default_language text, p_primary_standard_code text, p_display_name text, p_email text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_org uuid;
  v_first boolean;
begin
  if auth.uid() is null then
    raise exception 'not authenticated' using errcode = '42501';
  end if;
  insert into public.dm_organizations (name, sector, country, employee_count, default_language, primary_standard_code, created_by)
  values (p_name, coalesce(p_sector, ''), coalesce(p_country, ''), greatest(coalesce(p_employee_count, 10), 1),
          p_default_language, coalesce(p_primary_standard_code, 'ISO9001'), auth.uid())
  returning id into v_org;
  select not exists (select 1 from public.dm_memberships where user_id = auth.uid()) into v_first;
  insert into public.dm_memberships (user_id, organization_id, roles, is_default, display_name, email)
  values (auth.uid(), v_org, array['Owner', 'Admin', 'Editor', 'Reviewer', 'Approver'], v_first,
          coalesce(p_display_name, ''), coalesce(p_email, ''));
  return v_org;
end;
$$;


--
-- Name: dm_document_has_any_acl(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_document_has_any_acl(p_org uuid, p_doc uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1
    from public.dm_document_acl a
    where a.organization_id = p_org
      and a.document_id = p_doc
      and public.dm_is_member(p_org)
  );
$$;


--
-- Name: dm_execute_retention_purge(text, integer, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_execute_retention_purge(p_category text, p_days integer DEFAULT 60, p_confirm boolean DEFAULT false) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_deleted int := 0;
  v_cutoff timestamptz;
  v_claim_role text := coalesce(nullif(current_setting('request.jwt.claim.role', true), ''), '');
  v_claims_raw text := nullif(current_setting('request.jwt.claims', true), '');
begin
  if v_claim_role = '' and v_claims_raw is not null then
    begin
      v_claim_role := coalesce(v_claims_raw::jsonb ->> 'role', '');
    exception when others then
      v_claim_role := 'invalid';
    end;
  end if;

  if v_claim_role <> '' and v_claim_role <> 'service_role' then
    raise exception 'forbidden: service_role required' using errcode = '42501';
  end if;

  if not p_confirm then
    raise exception 'Safety guard: p_confirm must be explicitly TRUE to execute retention purge.'
      using errcode = '28000';
  end if;

  if p_days < 7 then
    raise exception 'Safety guard: minimum retention window is 7 days.'
      using errcode = '22023';
  end if;

  v_cutoff := now() - (p_days || ' days')::interval;

  case p_category
    when 'rate_limits' then
      delete from public.rate_limit_counters where window_start < now() - interval '1 day';
      get diagnostics v_deleted = row_count;

    when 'read_notifications' then
      delete from public.dm_notifications where read_at is not null and created_at < v_cutoff;
      get diagnostics v_deleted = row_count;

    when 'generation_jobs' then
      delete from public.dm_generation_jobs
      where status in ('Completed', 'Failed', 'Cancelled') and created_at < v_cutoff;
      get diagnostics v_deleted = row_count;

    when 'ephemeral_exports' then
      delete from public.dm_exports where created_at < v_cutoff;
      get diagnostics v_deleted = row_count;

    else
      raise exception 'Unknown purge category: %. Allowed: rate_limits, read_notifications, generation_jobs, ephemeral_exports', p_category
        using errcode = '22023';
  end case;

  return v_deleted;
end;
$$;


--
-- Name: dm_export_document_id(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_export_document_id(p_key text) RETURNS uuid
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $$
declare
  v_doc text;
begin
  v_doc := substring(p_key from '(?i)^[^/]+/exports/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})-');
  if v_doc is not null then
    return v_doc::uuid;
  end if;
  return null;
end;
$$;


--
-- Name: dm_guard_membership_mutation(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_guard_membership_mutation() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  -- Migrations, service_role operations, and SECURITY DEFINER RPCs (such as
  -- dm_create_organization, dm_accept_invitation, delete_my_account) run as
  -- table-owner/service roles rather than `authenticated`.
  if current_user <> 'authenticated' then
    return case when tg_op = 'DELETE' then old else new end;
  end if;

  if tg_op = 'DELETE' then
    if not public.dm_has_role(old.organization_id, array['Owner', 'Admin']) then
      raise exception 'Forbidden' using errcode = '42501';
    end if;
    if 'Owner' = any(old.roles) then
      if not public.dm_has_role(old.organization_id, array['Owner']) then
        raise exception 'Only an Owner can remove an Owner' using errcode = '42501';
      end if;
      if not public.dm_has_other_owner(old.organization_id, old.user_id) then
        raise exception 'An organization needs at least one Owner' using errcode = '42501';
      end if;
    end if;
    return old;
  end if;

  if new.id is distinct from old.id
     or new.user_id is distinct from old.user_id
     or new.organization_id is distinct from old.organization_id
     or new.email is distinct from old.email then
    raise exception 'Membership identity and organization cannot be changed' using errcode = '42501';
  end if;

  if new.roles is distinct from old.roles then
    if not public.dm_has_role(old.organization_id, array['Owner', 'Admin']) then
      raise exception 'Only an Owner or Admin can modify member roles' using errcode = '42501';
    end if;
    if 'Owner' = any(old.roles) or 'Owner' = any(new.roles) then
      if not public.dm_has_role(old.organization_id, array['Owner']) then
        raise exception 'Only an Owner can grant or modify the Owner role' using errcode = '42501';
      end if;
    end if;
    if 'Owner' = any(old.roles) and not ('Owner' = any(new.roles)) then
      if not public.dm_has_other_owner(old.organization_id, old.user_id) then
        raise exception 'An organization needs at least one Owner' using errcode = '42501';
      end if;
    end if;
  end if;

  return new;
end;
$$;


--
-- Name: dm_has_other_owner(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_has_other_owner(p_org uuid, p_exclude_user uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.dm_memberships m
    where m.organization_id = p_org
      and m.user_id <> p_exclude_user
      and 'Owner' = any(m.roles)
  );
$$;


--
-- Name: dm_has_role(uuid, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_has_role(p_org uuid, p_roles text[]) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.dm_memberships m
    join public.dm_organizations o on o.id = m.organization_id
    where m.organization_id = p_org and m.user_id = auth.uid() and not o.is_deleted
      and m.roles && p_roles
  );
$$;


--
-- Name: dm_is_member(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_is_member(p_org uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from public.dm_memberships m
    join public.dm_organizations o on o.id = m.organization_id
    where m.organization_id = p_org and m.user_id = auth.uid() and not o.is_deleted
  );
$$;


--
-- Name: dm_is_platform_admin(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_is_platform_admin() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.dm_platform_admins WHERE user_id = (SELECT auth.uid())
  )
  OR coalesce(((SELECT auth.jwt()) -> 'app_metadata' ->> 'platform_admin')::boolean, false);
$$;


--
-- Name: dm_next_document_sequence(uuid, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_next_document_sequence(p_org uuid, p_type text, p_department text) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  v_next int;
  v_max_existing int := 0;
begin
  if not public.dm_has_role(p_org, array['Owner', 'Admin', 'Editor']) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  -- Find highest sequence number currently in use for this type & department in the org
  select coalesce(max(nullif(regexp_replace(document_number, '^.*-0*([0-9]+)$', '\1'), '')::int), 0)
  into v_max_existing
  from public.dm_documents
  where organization_id = p_org
    and (
      document_number like (p_type || '-' || p_department || '-%')
      or document_number like (p_type || '-%-' || p_department || '-%')
      or document_number like (p_type || '-%')
    );

  insert into public.dm_document_sequences (organization_id, type_code, department_code, last_value)
  values (p_org, p_type, p_department, greatest(1, v_max_existing + 1))
  on conflict (organization_id, type_code, department_code)
  do update set
    last_value = greatest(public.dm_document_sequences.last_value + 1, v_max_existing + 1),
    updated_at = now()
  returning last_value into v_next;

  return v_next;
end;
$_$;


--
-- Name: dm_notify(uuid, uuid, text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_notify(p_org uuid, p_user uuid, p_type text, p_payload jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.dm_is_member(p_org) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not exists (select 1 from public.dm_memberships where organization_id = p_org and user_id = p_user) then
    return;
  end if;
  insert into public.dm_notifications (organization_id, user_id, type, payload)
  values (p_org, p_user, p_type, coalesce(p_payload, '{}'::jsonb));
end;
$$;


--
-- Name: dm_preview_retention_purge(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_preview_retention_purge() RETURNS TABLE(category text, table_name text, candidate_count bigint, retention_rule text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_claim_role text := coalesce(nullif(current_setting('request.jwt.claim.role', true), ''), '');
  v_claims_raw text := nullif(current_setting('request.jwt.claims', true), '');
begin
  if v_claim_role = '' and v_claims_raw is not null then
    begin
      v_claim_role := coalesce(v_claims_raw::jsonb ->> 'role', '');
    exception when others then
      v_claim_role := 'invalid';
    end;
  end if;

  if v_claim_role <> '' and v_claim_role <> 'service_role' then
    raise exception 'forbidden: service_role required' using errcode = '42501';
  end if;

  -- Expired rate limits (> 1 day)
  return query
  select
    'rate_limits'::text,
    'public.rate_limit_counters'::text,
    count(*)::bigint,
    'window_start < now() - 1 day'::text
  from public.rate_limit_counters
  where window_start < now() - interval '1 day';

  -- Read notifications older than 90 days
  return query
  select
    'read_notifications'::text,
    'public.dm_notifications'::text,
    count(*)::bigint,
    'read_at is not null and created_at < now() - 90 days'::text
  from public.dm_notifications
  where read_at is not null and created_at < now() - interval '90 days';

  -- Old unread notifications older than 180 days
  return query
  select
    'unread_notifications_stale'::text,
    'public.dm_notifications'::text,
    count(*)::bigint,
    'read_at is null and created_at < now() - 180 days'::text
  from public.dm_notifications
  where read_at is null and created_at < now() - interval '180 days';

  -- Completed / Failed generation jobs older than 60 days
  return query
  select
    'generation_jobs_terminal'::text,
    'public.dm_generation_jobs'::text,
    count(*)::bigint,
    'status in (Completed, Failed, Cancelled) and created_at < now() - 60 days'::text
  from public.dm_generation_jobs
  where status in ('Completed', 'Failed', 'Cancelled')
    and created_at < now() - interval '60 days';

  -- Ephemeral exports older than 60 days
  return query
  select
    'ephemeral_exports'::text,
    'public.dm_exports'::text,
    count(*)::bigint,
    'created_at < now() - 60 days'::text
  from public.dm_exports
  where created_at < now() - interval '60 days';
end;
$$;


--
-- Name: dm_prune_rate_limits(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_prune_rate_limits() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_count int;
  v_claim_role text := coalesce(nullif(current_setting('request.jwt.claim.role', true), ''), '');
  v_claims_raw text := nullif(current_setting('request.jwt.claims', true), '');
begin
  if v_claim_role = '' and v_claims_raw is not null then
    begin
      v_claim_role := coalesce(v_claims_raw::jsonb ->> 'role', '');
    exception when others then
      v_claim_role := 'invalid';
    end;
  end if;

  if v_claim_role <> '' and v_claim_role <> 'service_role' then
    raise exception 'forbidden: service_role required' using errcode = '42501';
  end if;

  delete from public.rate_limit_counters
  where window_start < now() - interval '1 day';
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;


--
-- Name: dm_record_generation(uuid, integer, integer, numeric); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_record_generation(p_org uuid, p_prompt_tokens integer, p_completion_tokens integer, p_cost numeric) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not public.dm_has_role(p_org, array['Owner', 'Admin', 'Editor']) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  insert into public.dm_usage_records (organization_id, period, generations, prompt_tokens, completion_tokens, estimated_cost)
  values (p_org, to_char(now() at time zone 'utc', 'YYYY-MM'), 1, greatest(p_prompt_tokens, 0), greatest(p_completion_tokens, 0), greatest(p_cost, 0))
  on conflict (organization_id, period) do update set
    generations = public.dm_usage_records.generations + 1,
    prompt_tokens = public.dm_usage_records.prompt_tokens + excluded.prompt_tokens,
    completion_tokens = public.dm_usage_records.completion_tokens + excluded.completion_tokens,
    estimated_cost = public.dm_usage_records.estimated_cost + excluded.estimated_cost,
    updated_at = now();
end;
$$;


--
-- Name: dm_release_quota(uuid, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_release_quota(p_user uuid, p_kind text, p_period text) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_next integer;
BEGIN
  IF p_kind NOT IN ('document', 'revision') THEN
    RAISE EXCEPTION 'invalid quota kind: %', p_kind;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('dm_quota:' || p_user::text || ':' || p_kind || ':' || p_period));

  UPDATE public.dm_quota_claims
  SET used = greatest(used - 1, 0),
      updated_at = now()
  WHERE user_id = p_user
    AND kind = p_kind
    AND period_start = p_period
  RETURNING used INTO v_next;

  RETURN coalesce(v_next, 0);
END;
$$;


--
-- Name: dm_storage_org_id(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_storage_org_id(p_name text) RETURNS uuid
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $_$
declare
  v_folder text;
begin
  v_folder := (storage.foldername(p_name))[1];
  if v_folder is not null and v_folder ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    return v_folder::uuid;
  end if;
  return null;
end;
$_$;


--
-- Name: dm_verify_audit_chain(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dm_verify_audit_chain(p_org uuid) RETURNS TABLE(valid boolean, checked bigint, first_broken_id uuid)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  r record;
  v_prev text;
  v_n bigint := 0;
begin
  if not (public.dm_has_role(p_org, array['Owner', 'Admin']) or public.dm_is_platform_admin()) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  for r in
    select * from public.dm_audit_logs where organization_id = p_org order by created_at, id
  loop
    v_n := v_n + 1;
    if r.prev_hash is distinct from v_prev
       or r.row_hash is distinct from public.dm_audit_row_hash(v_prev, r.id, r.organization_id, r.entity_name,
            r.entity_id, r.action, r.details, r.created_at) then
      return query select false, v_n, r.id;
      return;
    end if;
    v_prev := r.row_hash;
  end loop;
  return query select true, v_n, null::uuid;
end;
$$;


--
-- Name: handle_new_user(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.handle_new_user() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_locale text := lower(coalesce(new.raw_user_meta_data->>'locale', ''));
  v_terms_locale text := lower(coalesce(new.raw_user_meta_data->>'terms_locale', ''));
begin
  if v_locale not in ('en', 'id', 'ja', 'it', 'es', 'pt', 'ar', 'vi', 'fr') then
    v_locale := 'en';
  end if;
  if v_terms_locale not in ('en', 'id', 'ja', 'it', 'es', 'pt', 'ar', 'vi', 'fr') then
    v_terms_locale := v_locale;
  end if;

  insert into public.profiles (id, email, full_name, role, locale)
  values (new.id, lower(trim(coalesce(new.email, ''))), new.raw_user_meta_data->>'full_name', 'learner', v_locale)
  on conflict (id) do nothing;

  if lower(coalesce(new.raw_user_meta_data->>'terms_accepted', '')) = 'true'
     and nullif(new.raw_user_meta_data->>'terms_version', '') is not null then
    insert into public.legal_acceptances (user_id, document_type, version, locale, accepted_at)
    values (new.id, 'terms_of_use', left(new.raw_user_meta_data->>'terms_version', 32), v_terms_locale, now())
    on conflict (user_id, document_type, version) do nothing;

    if nullif(new.raw_user_meta_data->>'privacy_version', '') is not null then
      insert into public.legal_acceptances (user_id, document_type, version, locale, accepted_at)
      values (new.id, 'privacy_policy', left(new.raw_user_meta_data->>'privacy_version', 32), v_terms_locale, now())
      on conflict (user_id, document_type, version) do nothing;
    end if;

    if nullif(new.raw_user_meta_data->>'age_confirmed_at', '') is not null then
      insert into public.legal_acceptances (user_id, document_type, version, locale, accepted_at)
      values (new.id, 'age_confirmation', '16+', v_terms_locale, now())
      on conflict (user_id, document_type, version) do nothing;
    end if;
  end if;

  return new;
end;
$$;


--
-- Name: is_admin(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_admin() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT public.dm_is_platform_admin();
$$;




--
-- Name: seo_metadata; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.seo_metadata (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    content_type text NOT NULL,
    content_id uuid NOT NULL,
    locale text NOT NULL,
    meta_title text NOT NULL,
    meta_description text NOT NULL,
    focus_keyword text NOT NULL,
    secondary_keywords text[] DEFAULT '{}'::text[] NOT NULL,
    og_title text,
    og_description text,
    robots_directive text DEFAULT 'index, follow'::text NOT NULL,
    source text DEFAULT 'manual'::text NOT NULL,
    live_revision_id uuid,
    active_content_hash text,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT seo_metadata_content_type_check CHECK ((content_type = ANY (ARRAY['course'::text, 'lesson'::text, 'page'::text]))),
    CONSTRAINT seo_metadata_locale_check CHECK ((locale = ANY (ARRAY['en'::text, 'id'::text, 'ja'::text, 'es'::text, 'it'::text, 'pt'::text, 'ar'::text, 'vi'::text, 'fr'::text]))),
    CONSTRAINT seo_metadata_source_check CHECK ((source = ANY (ARRAY['ai'::text, 'manual'::text])))
);

ALTER TABLE ONLY public.seo_metadata FORCE ROW LEVEL SECURITY;


--
-- Name: promote_seo_revision(uuid, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.promote_seo_revision(p_revision_id uuid, p_rollback boolean DEFAULT false) RETURNS public.seo_metadata
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  rev public.seo_revisions;
  existing public.seo_metadata;
begin
  if not (public.is_admin() or coalesce(auth.role(), '') = 'service_role') then
    raise exception 'Admin privileges required' using errcode = '42501';
  end if;

  select * into rev from public.seo_revisions where id = p_revision_id for update;
  if not found then
    raise exception 'SEO revision % not found', p_revision_id;
  end if;
  if p_rollback then
    if rev.status not in ('superseded', 'approved') then
      raise exception 'Revision % (status %) was never live and cannot be rolled back to', p_revision_id, rev.status;
    end if;
  elsif rev.status = 'superseded' then
    raise exception 'Revision % is superseded and cannot be promoted', p_revision_id;
  end if;

  update public.seo_revisions
    set status = 'superseded', approved_at = null
    where content_type = rev.content_type
      and content_id = rev.content_id
      and locale = rev.locale
      and status = 'approved'
      and id <> rev.id;

  update public.seo_revisions
    set status = 'approved', approved_by = auth.uid(), approved_at = now(), error_message = null
    where id = rev.id
    returning * into rev;

  insert into public.seo_metadata (
    content_type, content_id, locale,
    meta_title, meta_description, focus_keyword, secondary_keywords,
    og_title, og_description, robots_directive, source, live_revision_id, active_content_hash
  ) values (
    rev.content_type, rev.content_id, rev.locale,
    rev.meta_title, rev.meta_description, rev.focus_keyword, rev.secondary_keywords,
    rev.og_title, rev.og_description, 'index, follow', rev.source, rev.id, rev.input_hash
  )
  on conflict (content_type, content_id, locale) do update
    set meta_title = excluded.meta_title,
        meta_description = excluded.meta_description,
        focus_keyword = excluded.focus_keyword,
        secondary_keywords = excluded.secondary_keywords,
        og_title = excluded.og_title,
        og_description = excluded.og_description,
        source = excluded.source,
        live_revision_id = excluded.live_revision_id,
        active_content_hash = excluded.active_content_hash,
        updated_at = now()
  returning * into existing;

  return existing;
end;
$$;


--
-- Name: rate_limit_hit(text, integer, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.rate_limit_hit(p_key text, p_limit integer, p_window_ms integer) RETURNS TABLE(allowed boolean, retry_after_ms integer)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  v_window interval := make_interval(secs => p_window_ms / 1000.0);
  v_row public.rate_limit_counters;
begin
  insert into public.rate_limit_counters as rl (key, window_start, hits)
  values (p_key, now(), 1)
  on conflict (key) do update
    set hits = case when rl.window_start <= now() - v_window then 1 else rl.hits + 1 end,
        window_start = case when rl.window_start <= now() - v_window then now() else rl.window_start end
  returning * into v_row;

  -- Opportunistic cleanup of long-expired windows (~1% of calls).
  if random() < 0.01 then
    delete from public.rate_limit_counters where window_start < now() - interval '1 day';
  end if;

  allowed := v_row.hits <= p_limit;
  retry_after_ms := case
    when allowed then 0
    else greatest(1000, (extract(epoch from (v_row.window_start + v_window - now())) * 1000)::int)
  end;
  return next;
end;
$$;


--
-- Name: sync_profile_email(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.sync_profile_email() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if new.email is distinct from old.email and new.email is not null then
    update public.profiles
      set email = lower(trim(new.email))
    where id = new.id
      and email is distinct from lower(trim(new.email));
  end if;
  return new;
end;
$$;


--
-- Name: touch_seo_metadata_updated_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.touch_seo_metadata_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  new.updated_at = now();
  return new;
end;
$$;


--
-- Name: trg_dm_revision_content_hash(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.trg_dm_revision_content_hash() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if new.content_hash is null or new.content_hash = '' then
    new.content_hash := md5(new.content_snapshot);
  end if;
  return new;
end;
$$;


--
-- Name: dm_approval_steps; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_approval_steps (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    document_id uuid NOT NULL,
    revision_no integer NOT NULL,
    role text NOT NULL,
    assigned_user_id uuid NOT NULL,
    assigned_name text DEFAULT ''::text NOT NULL,
    decision text DEFAULT 'Pending'::text NOT NULL,
    comment text DEFAULT ''::text NOT NULL,
    decided_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_approval_steps_decision_check CHECK ((decision = ANY (ARRAY['Pending'::text, 'Approved'::text, 'Rejected'::text]))),
    CONSTRAINT dm_approval_steps_role_check CHECK ((role = ANY (ARRAY['Prepare'::text, 'Review'::text, 'Approve'::text])))
);

ALTER TABLE ONLY public.dm_approval_steps FORCE ROW LEVEL SECURITY;


--
-- Name: dm_audit_logs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_audit_logs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    user_id uuid,
    user_name text DEFAULT ''::text NOT NULL,
    entity_name text NOT NULL,
    entity_id uuid,
    action text NOT NULL,
    details jsonb DEFAULT '{}'::jsonb NOT NULL,
    ip_address text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    prev_hash text,
    row_hash text
);

ALTER TABLE ONLY public.dm_audit_logs FORCE ROW LEVEL SECURITY;


--
-- Name: dm_change_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_change_requests (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    document_id uuid,
    kind text NOT NULL,
    title text NOT NULL,
    reason text NOT NULL,
    status text DEFAULT 'Open'::text NOT NULL,
    requested_by_user_id uuid NOT NULL,
    assigned_to_user_id uuid,
    resolution text DEFAULT ''::text NOT NULL,
    closed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_change_requests_kind_check CHECK ((kind = ANY (ARRAY['new'::text, 'change'::text]))),
    CONSTRAINT dm_change_requests_reason_check CHECK (((char_length(reason) >= 1) AND (char_length(reason) <= 4000))),
    CONSTRAINT dm_change_requests_status_check CHECK ((status = ANY (ARRAY['Open'::text, 'InProgress'::text, 'Done'::text, 'Rejected'::text]))),
    CONSTRAINT dm_change_requests_title_check CHECK (((char_length(title) >= 2) AND (char_length(title) <= 200)))
);

ALTER TABLE ONLY public.dm_change_requests FORCE ROW LEVEL SECURITY;


--
-- Name: dm_comments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_comments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    document_id uuid NOT NULL,
    revision_no integer NOT NULL,
    user_id uuid NOT NULL,
    author_name text DEFAULT ''::text NOT NULL,
    section_anchor text,
    text text NOT NULL,
    resolved_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_comments_text_check CHECK (((char_length(text) >= 1) AND (char_length(text) <= 4000)))
);

ALTER TABLE ONLY public.dm_comments FORCE ROW LEVEL SECURITY;


--
-- Name: dm_departments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_departments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    manager_name text DEFAULT ''::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_departments_code_check CHECK ((code ~ '^[A-Z]{2,5}$'::text))
);

ALTER TABLE ONLY public.dm_departments FORCE ROW LEVEL SECURITY;


--
-- Name: dm_distribution_acks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_distribution_acks (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    document_id uuid NOT NULL,
    revision_no integer NOT NULL,
    user_id uuid NOT NULL,
    acknowledged_at timestamp with time zone DEFAULT now() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_distribution_acks_revision_no_check CHECK ((revision_no >= 0))
);

ALTER TABLE ONLY public.dm_distribution_acks FORCE ROW LEVEL SECURITY;


--
-- Name: dm_distribution_rules; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_distribution_rules (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    document_id uuid NOT NULL,
    scope text NOT NULL,
    subject_role text,
    subject_user_id uuid,
    created_by_user_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_distribution_rules_scope_check CHECK ((scope = ANY (ARRAY['all'::text, 'role'::text, 'user'::text]))),
    CONSTRAINT dm_distribution_rules_subject_check CHECK ((((scope = 'all'::text) AND (subject_role IS NULL) AND (subject_user_id IS NULL)) OR ((scope = 'role'::text) AND (subject_role IS NOT NULL) AND (subject_user_id IS NULL)) OR ((scope = 'user'::text) AND (subject_role IS NULL) AND (subject_user_id IS NOT NULL)))),
    CONSTRAINT dm_distribution_rules_subject_role_check CHECK (((subject_role IS NULL) OR (subject_role = ANY (ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text, 'Reviewer'::text, 'Approver'::text, 'Viewer'::text]))))
);

ALTER TABLE ONLY public.dm_distribution_rules FORCE ROW LEVEL SECURITY;


--
-- Name: dm_document_acl; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_document_acl (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    document_id uuid NOT NULL,
    subject_type text NOT NULL,
    subject_user_id uuid,
    subject_role text,
    access text DEFAULT 'read'::text NOT NULL,
    created_by_user_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_document_acl_access_check CHECK ((access = ANY (ARRAY['read'::text, 'edit'::text]))),
    CONSTRAINT dm_document_acl_subject_check CHECK ((((subject_type = 'user'::text) AND (subject_user_id IS NOT NULL) AND (subject_role IS NULL)) OR ((subject_type = 'role'::text) AND (subject_role IS NOT NULL) AND (subject_user_id IS NULL)))),
    CONSTRAINT dm_document_acl_subject_role_check CHECK (((subject_role IS NULL) OR (subject_role = ANY (ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text, 'Reviewer'::text, 'Approver'::text, 'Viewer'::text])))),
    CONSTRAINT dm_document_acl_subject_type_check CHECK ((subject_type = ANY (ARRAY['user'::text, 'role'::text])))
);

ALTER TABLE ONLY public.dm_document_acl FORCE ROW LEVEL SECURITY;


--
-- Name: dm_document_locks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_document_locks (
    document_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    user_id uuid NOT NULL,
    user_name text DEFAULT ''::text NOT NULL,
    acquired_at timestamp with time zone DEFAULT now() NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.dm_document_locks FORCE ROW LEVEL SECURITY;


--
-- Name: dm_document_sequences; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_document_sequences (
    organization_id uuid NOT NULL,
    type_code text NOT NULL,
    department_code text NOT NULL,
    last_value integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.dm_document_sequences FORCE ROW LEVEL SECURITY;


--
-- Name: dm_document_templates; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_document_templates (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    name text NOT NULL,
    description text DEFAULT ''::text NOT NULL,
    document_type_id uuid NOT NULL,
    content_markdown text NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_by_user_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_document_templates_name_check CHECK (((char_length(name) >= 2) AND (char_length(name) <= 120))),
    CONSTRAINT dm_document_templates_version_check CHECK ((version >= 1))
);

ALTER TABLE ONLY public.dm_document_templates FORCE ROW LEVEL SECURITY;


--
-- Name: dm_document_types; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_document_types (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    code text NOT NULL,
    names jsonb DEFAULT '{}'::jsonb NOT NULL,
    descriptions jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_document_types_code_check CHECK ((code = ANY (ARRAY['POL'::text, 'PRO'::text, 'WI'::text, 'FRM'::text])))
);

ALTER TABLE ONLY public.dm_document_types FORCE ROW LEVEL SECURITY;


--
-- Name: dm_documents; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_documents (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    document_number text NOT NULL,
    title text NOT NULL,
    document_type_id uuid NOT NULL,
    standard_id uuid NOT NULL,
    department_id uuid NOT NULL,
    language text NOT NULL,
    process_name text DEFAULT ''::text NOT NULL,
    scope text DEFAULT ''::text NOT NULL,
    responsibilities text DEFAULT ''::text NOT NULL,
    additional_notes text DEFAULT ''::text NOT NULL,
    employee_count integer,
    content_markdown text DEFAULT ''::text NOT NULL,
    draft_markdown text,
    status text DEFAULT 'Draft'::text NOT NULL,
    current_revision integer DEFAULT '-1'::integer NOT NULL,
    effective_date date,
    next_review_date date,
    owner_user_id uuid,
    related_clause_ids uuid[] DEFAULT '{}'::uuid[] NOT NULL,
    search tsvector GENERATED ALWAYS AS (to_tsvector('simple'::regconfig, ((((COALESCE(title, ''::text) || ' '::text) || COALESCE(document_number, ''::text)) || ' '::text) || COALESCE(content_markdown, ''::text)))) STORED,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    confidential boolean DEFAULT false NOT NULL,
    verify_token text DEFAULT replace((gen_random_uuid())::text, '-'::text, ''::text) NOT NULL,
    withdrawn_reason text DEFAULT ''::text NOT NULL,
    superseded_by_document_id uuid,
    obsoleted_at timestamp with time zone,
    last_reviewed_at date,
    last_review_outcome text,
    source_request_id uuid,
    CONSTRAINT dm_documents_language_check CHECK ((language = ANY (ARRAY['en'::text, 'tr'::text, 'id'::text, 'ja'::text, 'es'::text, 'it'::text, 'pt'::text, 'ar'::text, 'vi'::text, 'fr'::text]))),
    CONSTRAINT dm_documents_last_review_outcome_check CHECK (((last_review_outcome IS NULL) OR (last_review_outcome = ANY (ARRAY['Confirmed'::text, 'Revised'::text, 'Withdrawn'::text])))),
    CONSTRAINT dm_documents_status_check CHECK ((status = ANY (ARRAY['Draft'::text, 'InReview'::text, 'PendingApproval'::text, 'Approved'::text, 'Obsolete'::text]))),
    CONSTRAINT dm_documents_title_check CHECK (((char_length(title) >= 2) AND (char_length(title) <= 200)))
);

ALTER TABLE ONLY public.dm_documents FORCE ROW LEVEL SECURITY;


--
-- Name: dm_export_labels; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_export_labels (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    language text NOT NULL,
    key text NOT NULL,
    text text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.dm_export_labels FORCE ROW LEVEL SECURITY;


--
-- Name: dm_exports; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_exports (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    document_id uuid,
    revision_no integer,
    format text NOT NULL,
    file_id uuid,
    created_by_user_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_exports_format_check CHECK ((format = ANY (ARRAY['docx'::text, 'pdf'::text, 'zip'::text])))
);

ALTER TABLE ONLY public.dm_exports FORCE ROW LEVEL SECURITY;


--
-- Name: dm_generation_jobs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_generation_jobs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    document_id uuid NOT NULL,
    provider text NOT NULL,
    model text NOT NULL,
    status text DEFAULT 'Queued'::text NOT NULL,
    prompt_tokens integer DEFAULT 0 NOT NULL,
    completion_tokens integer DEFAULT 0 NOT NULL,
    duration_ms integer DEFAULT 0 NOT NULL,
    error_code text,
    created_by_user_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_generation_jobs_status_check CHECK ((status = ANY (ARRAY['Queued'::text, 'Streaming'::text, 'Completed'::text, 'Cancelled'::text, 'Failed'::text])))
);

ALTER TABLE ONLY public.dm_generation_jobs FORCE ROW LEVEL SECURITY;


--
-- Name: dm_invitations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_invitations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    email text NOT NULL,
    roles text[] NOT NULL,
    token_hash text NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    accepted_at timestamp with time zone,
    invited_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_invitations_roles_check CHECK (((roles <@ ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text, 'Reviewer'::text, 'Approver'::text, 'Viewer'::text]) AND (cardinality(roles) > 0)))
);

ALTER TABLE ONLY public.dm_invitations FORCE ROW LEVEL SECURITY;


--
-- Name: dm_long_jobs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_long_jobs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    type text DEFAULT 'http_request'::text NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    status text NOT NULL,
    result jsonb,
    owner_kind text,
    owner_id text,
    expires_at timestamp with time zone NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_long_jobs_owner_kind_check CHECK (((owner_kind IS NULL) OR (owner_kind = ANY (ARRAY['user'::text, 'bearer'::text])))),
    CONSTRAINT dm_long_jobs_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'done'::text, 'failed'::text])))
);

ALTER TABLE ONLY public.dm_long_jobs FORCE ROW LEVEL SECURITY;


--
-- Name: dm_memberships; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_memberships (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    organization_id uuid NOT NULL,
    roles text[] DEFAULT ARRAY['Viewer'::text] NOT NULL,
    is_default boolean DEFAULT false NOT NULL,
    display_name text DEFAULT ''::text NOT NULL,
    email text DEFAULT ''::text NOT NULL,
    email_notifications boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_memberships_roles_check CHECK (((roles <@ ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text, 'Reviewer'::text, 'Approver'::text, 'Viewer'::text]) AND (cardinality(roles) > 0)))
);

ALTER TABLE ONLY public.dm_memberships FORCE ROW LEVEL SECURITY;


--
-- Name: dm_notifications; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_notifications (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid,
    user_id uuid NOT NULL,
    type text NOT NULL,
    payload jsonb DEFAULT '{}'::jsonb NOT NULL,
    read_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.dm_notifications FORCE ROW LEVEL SECURITY;


--
-- Name: dm_organizations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_organizations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    sector text DEFAULT ''::text NOT NULL,
    country text DEFAULT ''::text NOT NULL,
    address text DEFAULT ''::text NOT NULL,
    employee_count integer DEFAULT 10 NOT NULL,
    default_language text DEFAULT 'en'::text NOT NULL,
    primary_standard_code text DEFAULT 'ISO9001'::text NOT NULL,
    logo_storage_key text,
    quality_policy_summary text DEFAULT ''::text NOT NULL,
    document_number_pattern text DEFAULT '{TYPE}-{DEPT}-{SEQ:000}'::text NOT NULL,
    separation_of_duties boolean DEFAULT true NOT NULL,
    review_interval_months integer DEFAULT 12 NOT NULL,
    paper_size text DEFAULT 'A4'::text NOT NULL,
    ai_notice text DEFAULT ''::text NOT NULL,
    created_by uuid,
    is_deleted boolean DEFAULT false NOT NULL,
    deleted_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_organizations_default_language_check CHECK ((default_language = ANY (ARRAY['en'::text, 'tr'::text, 'id'::text, 'ja'::text, 'es'::text, 'it'::text, 'pt'::text, 'ar'::text, 'vi'::text, 'fr'::text]))),
    CONSTRAINT dm_organizations_employee_count_check CHECK ((employee_count > 0)),
    CONSTRAINT dm_organizations_name_check CHECK (((char_length(name) >= 2) AND (char_length(name) <= 160))),
    CONSTRAINT dm_organizations_paper_size_check CHECK ((paper_size = ANY (ARRAY['A4'::text, 'Letter'::text]))),
    CONSTRAINT dm_organizations_review_interval_months_check CHECK (((review_interval_months >= 1) AND (review_interval_months <= 60)))
);

ALTER TABLE ONLY public.dm_organizations FORCE ROW LEVEL SECURITY;


--
-- Name: dm_platform_admins; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_platform_admins (
    user_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.dm_platform_admins FORCE ROW LEVEL SECURITY;


--
-- Name: dm_prompt_templates; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_prompt_templates (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid,
    standard_id uuid,
    document_type_id uuid NOT NULL,
    language text,
    system_prompt text NOT NULL,
    user_prompt_template text NOT NULL,
    version integer DEFAULT 1 NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.dm_prompt_templates FORCE ROW LEVEL SECURITY;


--
-- Name: dm_quota_claims; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_quota_claims (
    user_id uuid NOT NULL,
    kind text NOT NULL,
    period_start text NOT NULL,
    used integer DEFAULT 0 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_quota_claims_kind_check CHECK ((kind = ANY (ARRAY['document'::text, 'revision'::text, 'jetpdca'::text]))),
    CONSTRAINT dm_quota_claims_used_check CHECK ((used >= 0))
);

ALTER TABLE ONLY public.dm_quota_claims FORCE ROW LEVEL SECURITY;


--
-- Name: dm_revisions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_revisions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    document_id uuid NOT NULL,
    revision_no integer NOT NULL,
    change_description text NOT NULL,
    created_by_user_id uuid,
    created_by_name text DEFAULT ''::text NOT NULL,
    content_snapshot text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    content_hash text,
    CONSTRAINT dm_revisions_change_description_check CHECK (((char_length(change_description) >= 1) AND (char_length(change_description) <= 1000))),
    CONSTRAINT dm_revisions_revision_no_check CHECK ((revision_no >= 0))
);

ALTER TABLE ONLY public.dm_revisions FORCE ROW LEVEL SECURITY;


--
-- Name: dm_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_settings (
    key text NOT NULL,
    value jsonb NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_settings_key_check CHECK (((char_length(key) >= 1) AND (char_length(key) <= 80)))
);

ALTER TABLE ONLY public.dm_settings FORCE ROW LEVEL SECURITY;


--
-- Name: dm_standard_clause_translations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_standard_clause_translations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    clause_id uuid NOT NULL,
    language text NOT NULL,
    title text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.dm_standard_clause_translations FORCE ROW LEVEL SECURITY;


--
-- Name: dm_standard_clauses; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_standard_clauses (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    standard_id uuid NOT NULL,
    clause_number text NOT NULL,
    title text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.dm_standard_clauses FORCE ROW LEVEL SECURITY;


--
-- Name: dm_standards; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_standards (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    code text NOT NULL,
    edition text NOT NULL,
    title text NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.dm_standards FORCE ROW LEVEL SECURITY;


--
-- Name: dm_stored_files; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_stored_files (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    storage_key text NOT NULL,
    file_name text NOT NULL,
    content_type text NOT NULL,
    size_bytes bigint DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by_user_id uuid DEFAULT auth.uid()
);

ALTER TABLE ONLY public.dm_stored_files FORCE ROW LEVEL SECURITY;


--
-- Name: dm_usage_records; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_usage_records (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    organization_id uuid NOT NULL,
    period text NOT NULL,
    generations integer DEFAULT 0 NOT NULL,
    prompt_tokens bigint DEFAULT 0 NOT NULL,
    completion_tokens bigint DEFAULT 0 NOT NULL,
    estimated_cost numeric(12,4) DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dm_usage_records_period_check CHECK ((period ~ '^\d{4}-\d{2}$'::text))
);

ALTER TABLE ONLY public.dm_usage_records FORCE ROW LEVEL SECURITY;


--
-- Name: dm_user_profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_user_profiles (
    user_id uuid NOT NULL,
    full_name text,
    avatar_url text,
    deleted_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.dm_user_profiles FORCE ROW LEVEL SECURITY;


--
-- Name: dm_workflow_defaults; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dm_workflow_defaults (
    organization_id uuid NOT NULL,
    document_type_id uuid NOT NULL,
    reviewer_ids uuid[] DEFAULT '{}'::uuid[] NOT NULL,
    approver_ids uuid[] DEFAULT '{}'::uuid[] NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.dm_workflow_defaults FORCE ROW LEVEL SECURITY;


--
-- Name: rate_limit_counters; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rate_limit_counters (
    key text NOT NULL,
    window_start timestamp with time zone NOT NULL,
    hits integer NOT NULL
);

ALTER TABLE ONLY public.rate_limit_counters FORCE ROW LEVEL SECURITY;


--
-- Name: seo_revisions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.seo_revisions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    content_type text NOT NULL,
    content_id uuid NOT NULL,
    locale text NOT NULL,
    meta_title text NOT NULL,
    meta_description text NOT NULL,
    focus_keyword text NOT NULL,
    secondary_keywords text[] DEFAULT '{}'::text[] NOT NULL,
    og_title text,
    og_description text,
    source text DEFAULT 'ai'::text NOT NULL,
    status text DEFAULT 'queued'::text NOT NULL,
    readiness_score integer,
    audit_findings jsonb DEFAULT '[]'::jsonb NOT NULL,
    advisory_notes jsonb DEFAULT '[]'::jsonb NOT NULL,
    internal_link_suggestions jsonb DEFAULT '[]'::jsonb NOT NULL,
    input_hash text NOT NULL,
    prompt_version text,
    model text,
    token_usage integer,
    latency_ms integer,
    attempt_count integer DEFAULT 0 NOT NULL,
    next_retry_at timestamp with time zone,
    locked_at timestamp with time zone,
    error_message text,
    approved_by uuid,
    approved_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT seo_revisions_content_type_check CHECK ((content_type = ANY (ARRAY['course'::text, 'lesson'::text, 'page'::text]))),
    CONSTRAINT seo_revisions_locale_check CHECK ((locale = ANY (ARRAY['en'::text, 'id'::text, 'ja'::text, 'es'::text, 'it'::text, 'pt'::text, 'ar'::text, 'vi'::text, 'fr'::text]))),
    CONSTRAINT seo_revisions_readiness_score_check CHECK (((readiness_score >= 0) AND (readiness_score <= 100))),
    CONSTRAINT seo_revisions_source_check CHECK ((source = ANY (ARRAY['ai'::text, 'manual'::text]))),
    CONSTRAINT seo_revisions_status_check CHECK ((status = ANY (ARRAY['queued'::text, 'generating'::text, 'pending'::text, 'approved'::text, 'rejected'::text, 'failed'::text, 'superseded'::text])))
);

ALTER TABLE ONLY public.seo_revisions FORCE ROW LEVEL SECURITY;


--
-- Name: translation_audits; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.translation_audits (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    course_id uuid NOT NULL,
    language_code text NOT NULL,
    job_id uuid,
    score integer NOT NULL,
    status text NOT NULL,
    model_used text,
    summary text NOT NULL,
    issues jsonb DEFAULT '[]'::jsonb NOT NULL,
    audited_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT translation_audits_language_code_check CHECK ((language_code = ANY (ARRAY['id'::text, 'ja'::text, 'it'::text, 'es'::text, 'pt'::text, 'ar'::text, 'vi'::text, 'fr'::text]))),
    CONSTRAINT translation_audits_score_check CHECK (((score >= 0) AND (score <= 100))),
    CONSTRAINT translation_audits_status_check CHECK ((status = ANY (ARRAY['passed'::text, 'flagged'::text, 'rejected'::text])))
);

ALTER TABLE ONLY public.translation_audits FORCE ROW LEVEL SECURITY;


--
-- Name: translation_glossaries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.translation_glossaries (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    course_id uuid NOT NULL,
    terms jsonb DEFAULT '[]'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.translation_glossaries FORCE ROW LEVEL SECURITY;


--
-- Name: translation_items; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.translation_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    job_id uuid NOT NULL,
    item_type text NOT NULL,
    item_id text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    source_text text NOT NULL,
    translated_text text,
    translated_data jsonb,
    error_message text,
    attempts integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT translation_items_item_type_check CHECK ((item_type = ANY (ARRAY['glossary'::text, 'course_meta'::text, 'lesson'::text, 'question'::text, 'ui_string'::text]))),
    CONSTRAINT translation_items_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'processing'::text, 'completed'::text, 'failed'::text, 'skipped'::text])))
);

ALTER TABLE ONLY public.translation_items FORCE ROW LEVEL SECURITY;


--
-- Name: translation_jobs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.translation_jobs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    course_id uuid,
    target_language text NOT NULL,
    status text DEFAULT 'queued'::text NOT NULL,
    progress_pct integer DEFAULT 0 NOT NULL,
    current_step text,
    total_items integer DEFAULT 0 NOT NULL,
    completed_items integer DEFAULT 0 NOT NULL,
    failed_items integer DEFAULT 0 NOT NULL,
    error_message text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT translation_jobs_progress_pct_check CHECK (((progress_pct >= 0) AND (progress_pct <= 100))),
    CONSTRAINT translation_jobs_status_check CHECK ((status = ANY (ARRAY['queued'::text, 'processing'::text, 'completed'::text, 'failed'::text, 'retrying'::text]))),
    CONSTRAINT translation_jobs_target_language_check CHECK ((target_language = ANY (ARRAY['id'::text, 'ja'::text, 'it'::text, 'es'::text, 'pt'::text, 'ar'::text, 'vi'::text, 'fr'::text])))
);

ALTER TABLE ONLY public.translation_jobs FORCE ROW LEVEL SECURITY;


--
-- Name: ui_string_translations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ui_string_translations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    key text NOT NULL,
    locale text NOT NULL,
    value text NOT NULL,
    status text DEFAULT 'draft'::text NOT NULL,
    quality_score integer,
    audit_summary text,
    audited_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ui_string_translations_locale_check CHECK ((locale = ANY (ARRAY['id'::text, 'ja'::text, 'it'::text, 'es'::text, 'pt'::text, 'ar'::text, 'vi'::text, 'fr'::text]))),
    CONSTRAINT ui_string_translations_quality_score_check CHECK (((quality_score >= 0) AND (quality_score <= 100))),
    CONSTRAINT ui_string_translations_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'review_pending'::text, 'approved'::text, 'published'::text])))
);

ALTER TABLE ONLY public.ui_string_translations FORCE ROW LEVEL SECURITY;


--
-- Name: dm_approval_steps dm_approval_steps_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_approval_steps
    ADD CONSTRAINT dm_approval_steps_pkey PRIMARY KEY (id);


--
-- Name: dm_audit_logs dm_audit_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_audit_logs
    ADD CONSTRAINT dm_audit_logs_pkey PRIMARY KEY (id);


--
-- Name: dm_change_requests dm_change_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_change_requests
    ADD CONSTRAINT dm_change_requests_pkey PRIMARY KEY (id);


--
-- Name: dm_comments dm_comments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_comments
    ADD CONSTRAINT dm_comments_pkey PRIMARY KEY (id);


--
-- Name: dm_departments dm_departments_organization_id_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_departments
    ADD CONSTRAINT dm_departments_organization_id_code_key UNIQUE (organization_id, code);


--
-- Name: dm_departments dm_departments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_departments
    ADD CONSTRAINT dm_departments_pkey PRIMARY KEY (id);


--
-- Name: dm_distribution_acks dm_distribution_acks_document_id_revision_no_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_distribution_acks
    ADD CONSTRAINT dm_distribution_acks_document_id_revision_no_user_id_key UNIQUE (document_id, revision_no, user_id);


--
-- Name: dm_distribution_acks dm_distribution_acks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_distribution_acks
    ADD CONSTRAINT dm_distribution_acks_pkey PRIMARY KEY (id);


--
-- Name: dm_distribution_rules dm_distribution_rules_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_distribution_rules
    ADD CONSTRAINT dm_distribution_rules_pkey PRIMARY KEY (id);


--
-- Name: dm_document_acl dm_document_acl_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_acl
    ADD CONSTRAINT dm_document_acl_pkey PRIMARY KEY (id);


--
-- Name: dm_document_locks dm_document_locks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_locks
    ADD CONSTRAINT dm_document_locks_pkey PRIMARY KEY (document_id);


--
-- Name: dm_document_sequences dm_document_sequences_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_sequences
    ADD CONSTRAINT dm_document_sequences_pkey PRIMARY KEY (organization_id, type_code, department_code);


--
-- Name: dm_document_templates dm_document_templates_organization_id_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_templates
    ADD CONSTRAINT dm_document_templates_organization_id_name_key UNIQUE (organization_id, name);


--
-- Name: dm_document_templates dm_document_templates_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_templates
    ADD CONSTRAINT dm_document_templates_pkey PRIMARY KEY (id);


--
-- Name: dm_document_types dm_document_types_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_types
    ADD CONSTRAINT dm_document_types_code_key UNIQUE (code);


--
-- Name: dm_document_types dm_document_types_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_types
    ADD CONSTRAINT dm_document_types_pkey PRIMARY KEY (id);


--
-- Name: dm_documents dm_documents_organization_id_document_number_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_documents
    ADD CONSTRAINT dm_documents_organization_id_document_number_key UNIQUE (organization_id, document_number);


--
-- Name: dm_documents dm_documents_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_documents
    ADD CONSTRAINT dm_documents_pkey PRIMARY KEY (id);


--
-- Name: dm_export_labels dm_export_labels_language_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_export_labels
    ADD CONSTRAINT dm_export_labels_language_key_key UNIQUE (language, key);


--
-- Name: dm_export_labels dm_export_labels_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_export_labels
    ADD CONSTRAINT dm_export_labels_pkey PRIMARY KEY (id);


--
-- Name: dm_exports dm_exports_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_exports
    ADD CONSTRAINT dm_exports_pkey PRIMARY KEY (id);


--
-- Name: dm_generation_jobs dm_generation_jobs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_generation_jobs
    ADD CONSTRAINT dm_generation_jobs_pkey PRIMARY KEY (id);


--
-- Name: dm_invitations dm_invitations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_invitations
    ADD CONSTRAINT dm_invitations_pkey PRIMARY KEY (id);


--
-- Name: dm_invitations dm_invitations_token_hash_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_invitations
    ADD CONSTRAINT dm_invitations_token_hash_key UNIQUE (token_hash);


--
-- Name: dm_long_jobs dm_long_jobs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_long_jobs
    ADD CONSTRAINT dm_long_jobs_pkey PRIMARY KEY (id);


--
-- Name: dm_memberships dm_memberships_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_memberships
    ADD CONSTRAINT dm_memberships_pkey PRIMARY KEY (id);


--
-- Name: dm_memberships dm_memberships_user_id_organization_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_memberships
    ADD CONSTRAINT dm_memberships_user_id_organization_id_key UNIQUE (user_id, organization_id);


--
-- Name: dm_notifications dm_notifications_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_notifications
    ADD CONSTRAINT dm_notifications_pkey PRIMARY KEY (id);


--
-- Name: dm_organizations dm_organizations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_organizations
    ADD CONSTRAINT dm_organizations_pkey PRIMARY KEY (id);


--
-- Name: dm_platform_admins dm_platform_admins_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_platform_admins
    ADD CONSTRAINT dm_platform_admins_pkey PRIMARY KEY (user_id);


--
-- Name: dm_prompt_templates dm_prompt_templates_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_prompt_templates
    ADD CONSTRAINT dm_prompt_templates_pkey PRIMARY KEY (id);


--
-- Name: dm_quota_claims dm_quota_claims_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_quota_claims
    ADD CONSTRAINT dm_quota_claims_pkey PRIMARY KEY (user_id, kind, period_start);


--
-- Name: dm_revisions dm_revisions_document_id_revision_no_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_revisions
    ADD CONSTRAINT dm_revisions_document_id_revision_no_key UNIQUE (document_id, revision_no);


--
-- Name: dm_revisions dm_revisions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_revisions
    ADD CONSTRAINT dm_revisions_pkey PRIMARY KEY (id);


--
-- Name: dm_settings dm_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_settings
    ADD CONSTRAINT dm_settings_pkey PRIMARY KEY (key);


--
-- Name: dm_standard_clause_translations dm_standard_clause_translations_clause_id_language_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_standard_clause_translations
    ADD CONSTRAINT dm_standard_clause_translations_clause_id_language_key UNIQUE (clause_id, language);


--
-- Name: dm_standard_clause_translations dm_standard_clause_translations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_standard_clause_translations
    ADD CONSTRAINT dm_standard_clause_translations_pkey PRIMARY KEY (id);


--
-- Name: dm_standard_clauses dm_standard_clauses_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_standard_clauses
    ADD CONSTRAINT dm_standard_clauses_pkey PRIMARY KEY (id);


--
-- Name: dm_standard_clauses dm_standard_clauses_standard_id_clause_number_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_standard_clauses
    ADD CONSTRAINT dm_standard_clauses_standard_id_clause_number_key UNIQUE (standard_id, clause_number);


--
-- Name: dm_standards dm_standards_code_edition_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_standards
    ADD CONSTRAINT dm_standards_code_edition_key UNIQUE (code, edition);


--
-- Name: dm_standards dm_standards_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_standards
    ADD CONSTRAINT dm_standards_pkey PRIMARY KEY (id);


--
-- Name: dm_stored_files dm_stored_files_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_stored_files
    ADD CONSTRAINT dm_stored_files_pkey PRIMARY KEY (id);


--
-- Name: dm_stored_files dm_stored_files_storage_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_stored_files
    ADD CONSTRAINT dm_stored_files_storage_key_key UNIQUE (storage_key);


--
-- Name: dm_usage_records dm_usage_records_organization_id_period_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_usage_records
    ADD CONSTRAINT dm_usage_records_organization_id_period_key UNIQUE (organization_id, period);


--
-- Name: dm_usage_records dm_usage_records_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_usage_records
    ADD CONSTRAINT dm_usage_records_pkey PRIMARY KEY (id);


--
-- Name: dm_user_profiles dm_user_profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_user_profiles
    ADD CONSTRAINT dm_user_profiles_pkey PRIMARY KEY (user_id);


--
-- Name: dm_workflow_defaults dm_workflow_defaults_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_workflow_defaults
    ADD CONSTRAINT dm_workflow_defaults_pkey PRIMARY KEY (organization_id, document_type_id);


--
-- Name: rate_limit_counters rate_limit_counters_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rate_limit_counters
    ADD CONSTRAINT rate_limit_counters_pkey PRIMARY KEY (key);


--
-- Name: seo_metadata seo_metadata_content_type_content_id_locale_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.seo_metadata
    ADD CONSTRAINT seo_metadata_content_type_content_id_locale_key UNIQUE (content_type, content_id, locale);


--
-- Name: seo_metadata seo_metadata_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.seo_metadata
    ADD CONSTRAINT seo_metadata_pkey PRIMARY KEY (id);


--
-- Name: seo_revisions seo_revisions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.seo_revisions
    ADD CONSTRAINT seo_revisions_pkey PRIMARY KEY (id);


--
-- Name: translation_audits translation_audits_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.translation_audits
    ADD CONSTRAINT translation_audits_pkey PRIMARY KEY (id);


--
-- Name: translation_glossaries translation_glossaries_course_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.translation_glossaries
    ADD CONSTRAINT translation_glossaries_course_id_key UNIQUE (course_id);


--
-- Name: translation_glossaries translation_glossaries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.translation_glossaries
    ADD CONSTRAINT translation_glossaries_pkey PRIMARY KEY (id);


--
-- Name: translation_items translation_items_job_id_item_type_item_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.translation_items
    ADD CONSTRAINT translation_items_job_id_item_type_item_id_key UNIQUE (job_id, item_type, item_id);


--
-- Name: translation_items translation_items_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.translation_items
    ADD CONSTRAINT translation_items_pkey PRIMARY KEY (id);


--
-- Name: translation_jobs translation_jobs_course_id_target_language_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.translation_jobs
    ADD CONSTRAINT translation_jobs_course_id_target_language_key UNIQUE (course_id, target_language);


--
-- Name: translation_jobs translation_jobs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.translation_jobs
    ADD CONSTRAINT translation_jobs_pkey PRIMARY KEY (id);


--
-- Name: ui_string_translations ui_string_translations_key_locale_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ui_string_translations
    ADD CONSTRAINT ui_string_translations_key_locale_key UNIQUE (key, locale);


--
-- Name: ui_string_translations ui_string_translations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ui_string_translations
    ADD CONSTRAINT ui_string_translations_pkey PRIMARY KEY (id);


--
-- Name: idx_dm_approval_steps_doc; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_approval_steps_doc ON public.dm_approval_steps USING btree (document_id, revision_no);


--
-- Name: idx_dm_approval_steps_lookup; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_approval_steps_lookup ON public.dm_approval_steps USING btree (organization_id, assigned_user_id, decision);


--
-- Name: idx_dm_approval_steps_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_approval_steps_user ON public.dm_approval_steps USING btree (assigned_user_id, decision);


--
-- Name: idx_dm_audit_logs_org; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_audit_logs_org ON public.dm_audit_logs USING btree (organization_id, created_at DESC);


--
-- Name: idx_dm_audit_logs_quota_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_audit_logs_quota_user ON public.dm_audit_logs USING btree (user_id, created_at DESC) WHERE ((entity_name = 'document'::text) AND (action = ANY (ARRAY['created'::text, 'revision_saved'::text])));


--
-- Name: idx_dm_change_requests_org_assigned; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_change_requests_org_assigned ON public.dm_change_requests USING btree (organization_id, assigned_to_user_id) WHERE (assigned_to_user_id IS NOT NULL);


--
-- Name: idx_dm_change_requests_org_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_change_requests_org_status ON public.dm_change_requests USING btree (organization_id, status, created_at DESC);


--
-- Name: idx_dm_comments_doc; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_comments_doc ON public.dm_comments USING btree (document_id);


--
-- Name: idx_dm_comments_org; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_comments_org ON public.dm_comments USING btree (organization_id);


--
-- Name: idx_dm_distribution_acks_org_doc_rev; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_distribution_acks_org_doc_rev ON public.dm_distribution_acks USING btree (organization_id, document_id, revision_no);


--
-- Name: idx_dm_distribution_acks_org_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_distribution_acks_org_user ON public.dm_distribution_acks USING btree (organization_id, user_id);


--
-- Name: idx_dm_distribution_rules_org_doc; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_distribution_rules_org_doc ON public.dm_distribution_rules USING btree (organization_id, document_id);


--
-- Name: idx_dm_document_acl_doc_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_document_acl_doc_user ON public.dm_document_acl USING btree (document_id, subject_user_id) WHERE (subject_user_id IS NOT NULL);


--
-- Name: idx_dm_document_acl_org_doc; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_document_acl_org_doc ON public.dm_document_acl USING btree (organization_id, document_id);


--
-- Name: idx_dm_document_locks_org_exp; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_document_locks_org_exp ON public.dm_document_locks USING btree (organization_id, expires_at);


--
-- Name: idx_dm_document_templates_org_active; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_document_templates_org_active ON public.dm_document_templates USING btree (organization_id, is_active, document_type_id);


--
-- Name: idx_dm_documents_dept; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_documents_dept ON public.dm_documents USING btree (organization_id, department_id) WHERE (department_id IS NOT NULL);


--
-- Name: idx_dm_documents_org_confidential; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_documents_org_confidential ON public.dm_documents USING btree (organization_id, confidential) WHERE (confidential = true);


--
-- Name: idx_dm_documents_org_created; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_documents_org_created ON public.dm_documents USING btree (organization_id, created_at DESC);


--
-- Name: idx_dm_documents_org_review_due; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_documents_org_review_due ON public.dm_documents USING btree (organization_id, next_review_date) WHERE (status = 'Approved'::text);


--
-- Name: idx_dm_documents_org_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_documents_org_status ON public.dm_documents USING btree (organization_id, status);


--
-- Name: idx_dm_documents_org_updated; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_documents_org_updated ON public.dm_documents USING btree (organization_id, updated_at DESC);


--
-- Name: idx_dm_documents_owner; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_documents_owner ON public.dm_documents USING btree (owner_user_id) WHERE (owner_user_id IS NOT NULL);


--
-- Name: idx_dm_documents_owner_created; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_documents_owner_created ON public.dm_documents USING btree (owner_user_id, created_at DESC) WHERE (owner_user_id IS NOT NULL);


--
-- Name: idx_dm_documents_review; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_documents_review ON public.dm_documents USING btree (next_review_date) WHERE (status = 'Approved'::text);


--
-- Name: idx_dm_documents_search; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_documents_search ON public.dm_documents USING gin (search);


--
-- Name: idx_dm_documents_source_request; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_documents_source_request ON public.dm_documents USING btree (organization_id, source_request_id) WHERE (source_request_id IS NOT NULL);


--
-- Name: idx_dm_documents_standard; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_documents_standard ON public.dm_documents USING btree (organization_id, standard_id) WHERE (standard_id IS NOT NULL);


--
-- Name: idx_dm_documents_type; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_documents_type ON public.dm_documents USING btree (organization_id, document_type_id) WHERE (document_type_id IS NOT NULL);


--
-- Name: idx_dm_documents_verify_token; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX idx_dm_documents_verify_token ON public.dm_documents USING btree (verify_token);


--
-- Name: idx_dm_exports_document_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_exports_document_id ON public.dm_exports USING btree (document_id) WHERE (document_id IS NOT NULL);


--
-- Name: idx_dm_exports_org; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_exports_org ON public.dm_exports USING btree (organization_id, created_at DESC);


--
-- Name: idx_dm_generation_jobs_doc; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_generation_jobs_doc ON public.dm_generation_jobs USING btree (document_id);


--
-- Name: idx_dm_generation_jobs_failed; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_generation_jobs_failed ON public.dm_generation_jobs USING btree (status, created_at) WHERE (status = 'Failed'::text);


--
-- Name: idx_dm_generation_jobs_org; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_generation_jobs_org ON public.dm_generation_jobs USING btree (organization_id, created_at DESC);


--
-- Name: idx_dm_invitations_org; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_invitations_org ON public.dm_invitations USING btree (organization_id);


--
-- Name: idx_dm_long_jobs_expires_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_long_jobs_expires_at ON public.dm_long_jobs USING btree (expires_at);


--
-- Name: idx_dm_memberships_org; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_memberships_org ON public.dm_memberships USING btree (organization_id);


--
-- Name: idx_dm_notifications_due_lookup; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_notifications_due_lookup ON public.dm_notifications USING btree (user_id, type, created_at DESC);


--
-- Name: idx_dm_notifications_org; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_notifications_org ON public.dm_notifications USING btree (organization_id) WHERE (organization_id IS NOT NULL);


--
-- Name: idx_dm_notifications_unread_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_notifications_unread_user ON public.dm_notifications USING btree (user_id) WHERE (read_at IS NULL);


--
-- Name: idx_dm_notifications_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_notifications_user ON public.dm_notifications USING btree (user_id, read_at, created_at DESC);


--
-- Name: idx_dm_org_is_deleted; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_org_is_deleted ON public.dm_organizations USING btree (is_deleted, deleted_at);


--
-- Name: idx_dm_prompt_templates_lookup; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_prompt_templates_lookup ON public.dm_prompt_templates USING btree (document_type_id, organization_id, standard_id, language);


--
-- Name: idx_dm_revisions_doc_hash; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_revisions_doc_hash ON public.dm_revisions USING btree (document_id, content_hash);


--
-- Name: idx_dm_revisions_org_created; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_revisions_org_created ON public.dm_revisions USING btree (organization_id, created_at DESC);


--
-- Name: idx_dm_revisions_quota_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_revisions_quota_user ON public.dm_revisions USING btree (created_by_user_id, created_at DESC) WHERE (revision_no >= 1);


--
-- Name: idx_dm_stored_files_org; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_dm_stored_files_org ON public.dm_stored_files USING btree (organization_id);


--
-- Name: idx_rate_limit_counters_window; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_rate_limit_counters_window ON public.rate_limit_counters USING btree (window_start);


--
-- Name: idx_rate_limit_counters_window_start; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_rate_limit_counters_window_start ON public.rate_limit_counters USING btree (window_start);


--
-- Name: idx_seo_metadata_content; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_seo_metadata_content ON public.seo_metadata USING btree (content_type, content_id);


--
-- Name: idx_seo_metadata_locale; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_seo_metadata_locale ON public.seo_metadata USING btree (locale);


--
-- Name: idx_seo_metadata_updated_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_seo_metadata_updated_at ON public.seo_metadata USING btree (updated_at DESC);


--
-- Name: idx_seo_revisions_approved_by; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_seo_revisions_approved_by ON public.seo_revisions USING btree (approved_by) WHERE (approved_by IS NOT NULL);


--
-- Name: idx_seo_revisions_content_locale; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_seo_revisions_content_locale ON public.seo_revisions USING btree (content_type, content_id, locale);


--
-- Name: idx_seo_revisions_drain_active; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_seo_revisions_drain_active ON public.seo_revisions USING btree (created_at) WHERE (status = ANY (ARRAY['queued'::text, 'generating'::text]));


--
-- Name: idx_seo_revisions_input_hash; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_seo_revisions_input_hash ON public.seo_revisions USING btree (input_hash);


--
-- Name: idx_seo_revisions_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_seo_revisions_status ON public.seo_revisions USING btree (status);


--
-- Name: idx_seo_revisions_status_created; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_seo_revisions_status_created ON public.seo_revisions USING btree (status, created_at);


--
-- Name: idx_seo_revisions_status_source_created; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_seo_revisions_status_source_created ON public.seo_revisions USING btree (status, source, created_at);


--
-- Name: idx_translation_audits_course_lang; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_translation_audits_course_lang ON public.translation_audits USING btree (course_id, language_code);


--
-- Name: idx_translation_audits_job_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_translation_audits_job_id ON public.translation_audits USING btree (job_id);


--
-- Name: idx_translation_items_job_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_translation_items_job_status ON public.translation_items USING btree (job_id, status);


--
-- Name: idx_translation_jobs_course_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_translation_jobs_course_status ON public.translation_jobs USING btree (course_id, status);


--
-- Name: idx_translation_jobs_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_translation_jobs_status ON public.translation_jobs USING btree (status);


--
-- Name: idx_translation_jobs_status_updated; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_translation_jobs_status_updated ON public.translation_jobs USING btree (status, updated_at);


--
-- Name: idx_ui_string_translations_locale_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_ui_string_translations_locale_status ON public.ui_string_translations USING btree (locale, status);


--
-- Name: uq_dm_distribution_rules_all; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX uq_dm_distribution_rules_all ON public.dm_distribution_rules USING btree (document_id) WHERE (scope = 'all'::text);


--
-- Name: uq_dm_distribution_rules_role; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX uq_dm_distribution_rules_role ON public.dm_distribution_rules USING btree (document_id, subject_role) WHERE (scope = 'role'::text);


--
-- Name: uq_dm_distribution_rules_user; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX uq_dm_distribution_rules_user ON public.dm_distribution_rules USING btree (document_id, subject_user_id) WHERE (scope = 'user'::text);


--
-- Name: uq_dm_document_acl_role; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX uq_dm_document_acl_role ON public.dm_document_acl USING btree (document_id, subject_role) WHERE (subject_type = 'role'::text);


--
-- Name: uq_dm_document_acl_user; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX uq_dm_document_acl_user ON public.dm_document_acl USING btree (document_id, subject_user_id) WHERE (subject_type = 'user'::text);


--
-- Name: seo_metadata on_seo_metadata_update_touch; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER on_seo_metadata_update_touch BEFORE UPDATE ON public.seo_metadata FOR EACH ROW EXECUTE FUNCTION public.touch_seo_metadata_updated_at();


--
-- Name: dm_approval_steps trg_dm_approval_step_immutable; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_dm_approval_step_immutable BEFORE UPDATE ON public.dm_approval_steps FOR EACH ROW EXECUTE FUNCTION public.dm_check_approval_step_immutable();


--
-- Name: dm_audit_logs trg_dm_audit_block_deletes; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_dm_audit_block_deletes BEFORE DELETE ON public.dm_audit_logs FOR EACH ROW EXECUTE FUNCTION public.dm_audit_block_deletes();


--
-- Name: dm_audit_logs trg_dm_audit_block_edits; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_dm_audit_block_edits BEFORE UPDATE ON public.dm_audit_logs FOR EACH ROW EXECUTE FUNCTION public.dm_audit_block_edits();


--
-- Name: dm_audit_logs trg_dm_audit_chain; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_dm_audit_chain BEFORE INSERT ON public.dm_audit_logs FOR EACH ROW EXECUTE FUNCTION public.dm_audit_chain_before_insert();


--
-- Name: dm_documents trg_dm_document_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_dm_document_delete BEFORE DELETE ON public.dm_documents FOR EACH ROW EXECUTE FUNCTION public.dm_audit_document_delete();


--
-- Name: dm_memberships trg_dm_guard_membership_mutation; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_dm_guard_membership_mutation BEFORE DELETE OR UPDATE ON public.dm_memberships FOR EACH ROW EXECUTE FUNCTION public.dm_guard_membership_mutation();


--
-- Name: dm_notifications trg_dm_notification_immutable; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_dm_notification_immutable BEFORE UPDATE ON public.dm_notifications FOR EACH ROW EXECUTE FUNCTION public.dm_check_notification_immutable();


--
-- Name: dm_revisions trg_dm_revision_hash_calc; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER trg_dm_revision_hash_calc BEFORE INSERT OR UPDATE ON public.dm_revisions FOR EACH ROW EXECUTE FUNCTION public.trg_dm_revision_content_hash();


--
-- Name: dm_approval_steps dm_approval_steps_assigned_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_approval_steps
    ADD CONSTRAINT dm_approval_steps_assigned_user_id_fkey FOREIGN KEY (assigned_user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: dm_approval_steps dm_approval_steps_document_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_approval_steps
    ADD CONSTRAINT dm_approval_steps_document_id_fkey FOREIGN KEY (document_id) REFERENCES public.dm_documents(id) ON DELETE CASCADE;


--
-- Name: dm_approval_steps dm_approval_steps_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_approval_steps
    ADD CONSTRAINT dm_approval_steps_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_audit_logs dm_audit_logs_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_audit_logs
    ADD CONSTRAINT dm_audit_logs_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_audit_logs dm_audit_logs_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_audit_logs
    ADD CONSTRAINT dm_audit_logs_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: dm_change_requests dm_change_requests_assigned_to_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_change_requests
    ADD CONSTRAINT dm_change_requests_assigned_to_user_id_fkey FOREIGN KEY (assigned_to_user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: dm_change_requests dm_change_requests_document_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_change_requests
    ADD CONSTRAINT dm_change_requests_document_id_fkey FOREIGN KEY (document_id) REFERENCES public.dm_documents(id) ON DELETE SET NULL;


--
-- Name: dm_change_requests dm_change_requests_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_change_requests
    ADD CONSTRAINT dm_change_requests_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_change_requests dm_change_requests_requested_by_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_change_requests
    ADD CONSTRAINT dm_change_requests_requested_by_user_id_fkey FOREIGN KEY (requested_by_user_id) REFERENCES auth.users(id);


--
-- Name: dm_comments dm_comments_document_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_comments
    ADD CONSTRAINT dm_comments_document_id_fkey FOREIGN KEY (document_id) REFERENCES public.dm_documents(id) ON DELETE CASCADE;


--
-- Name: dm_comments dm_comments_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_comments
    ADD CONSTRAINT dm_comments_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_comments dm_comments_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_comments
    ADD CONSTRAINT dm_comments_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: dm_departments dm_departments_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_departments
    ADD CONSTRAINT dm_departments_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_distribution_acks dm_distribution_acks_document_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_distribution_acks
    ADD CONSTRAINT dm_distribution_acks_document_id_fkey FOREIGN KEY (document_id) REFERENCES public.dm_documents(id) ON DELETE CASCADE;


--
-- Name: dm_distribution_acks dm_distribution_acks_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_distribution_acks
    ADD CONSTRAINT dm_distribution_acks_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_distribution_acks dm_distribution_acks_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_distribution_acks
    ADD CONSTRAINT dm_distribution_acks_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: dm_distribution_rules dm_distribution_rules_created_by_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_distribution_rules
    ADD CONSTRAINT dm_distribution_rules_created_by_user_id_fkey FOREIGN KEY (created_by_user_id) REFERENCES auth.users(id);


--
-- Name: dm_distribution_rules dm_distribution_rules_document_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_distribution_rules
    ADD CONSTRAINT dm_distribution_rules_document_id_fkey FOREIGN KEY (document_id) REFERENCES public.dm_documents(id) ON DELETE CASCADE;


--
-- Name: dm_distribution_rules dm_distribution_rules_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_distribution_rules
    ADD CONSTRAINT dm_distribution_rules_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_distribution_rules dm_distribution_rules_subject_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_distribution_rules
    ADD CONSTRAINT dm_distribution_rules_subject_user_id_fkey FOREIGN KEY (subject_user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: dm_document_acl dm_document_acl_created_by_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_acl
    ADD CONSTRAINT dm_document_acl_created_by_user_id_fkey FOREIGN KEY (created_by_user_id) REFERENCES auth.users(id);


--
-- Name: dm_document_acl dm_document_acl_document_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_acl
    ADD CONSTRAINT dm_document_acl_document_id_fkey FOREIGN KEY (document_id) REFERENCES public.dm_documents(id) ON DELETE CASCADE;


--
-- Name: dm_document_acl dm_document_acl_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_acl
    ADD CONSTRAINT dm_document_acl_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_document_acl dm_document_acl_subject_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_acl
    ADD CONSTRAINT dm_document_acl_subject_user_id_fkey FOREIGN KEY (subject_user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: dm_document_locks dm_document_locks_document_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_locks
    ADD CONSTRAINT dm_document_locks_document_id_fkey FOREIGN KEY (document_id) REFERENCES public.dm_documents(id) ON DELETE CASCADE;


--
-- Name: dm_document_locks dm_document_locks_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_locks
    ADD CONSTRAINT dm_document_locks_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_document_locks dm_document_locks_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_locks
    ADD CONSTRAINT dm_document_locks_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: dm_document_sequences dm_document_sequences_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_sequences
    ADD CONSTRAINT dm_document_sequences_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_document_templates dm_document_templates_created_by_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_templates
    ADD CONSTRAINT dm_document_templates_created_by_user_id_fkey FOREIGN KEY (created_by_user_id) REFERENCES auth.users(id);


--
-- Name: dm_document_templates dm_document_templates_document_type_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_templates
    ADD CONSTRAINT dm_document_templates_document_type_id_fkey FOREIGN KEY (document_type_id) REFERENCES public.dm_document_types(id);


--
-- Name: dm_document_templates dm_document_templates_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_document_templates
    ADD CONSTRAINT dm_document_templates_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_documents dm_documents_department_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_documents
    ADD CONSTRAINT dm_documents_department_id_fkey FOREIGN KEY (department_id) REFERENCES public.dm_departments(id) ON DELETE RESTRICT;


--
-- Name: dm_documents dm_documents_document_type_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_documents
    ADD CONSTRAINT dm_documents_document_type_id_fkey FOREIGN KEY (document_type_id) REFERENCES public.dm_document_types(id);


--
-- Name: dm_documents dm_documents_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_documents
    ADD CONSTRAINT dm_documents_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_documents dm_documents_owner_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_documents
    ADD CONSTRAINT dm_documents_owner_user_id_fkey FOREIGN KEY (owner_user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: dm_documents dm_documents_source_request_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_documents
    ADD CONSTRAINT dm_documents_source_request_id_fkey FOREIGN KEY (source_request_id) REFERENCES public.dm_change_requests(id) ON DELETE SET NULL;


--
-- Name: dm_documents dm_documents_standard_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_documents
    ADD CONSTRAINT dm_documents_standard_id_fkey FOREIGN KEY (standard_id) REFERENCES public.dm_standards(id);


--
-- Name: dm_documents dm_documents_superseded_by_document_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_documents
    ADD CONSTRAINT dm_documents_superseded_by_document_id_fkey FOREIGN KEY (superseded_by_document_id) REFERENCES public.dm_documents(id) ON DELETE SET NULL;


--
-- Name: dm_exports dm_exports_created_by_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_exports
    ADD CONSTRAINT dm_exports_created_by_user_id_fkey FOREIGN KEY (created_by_user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: dm_exports dm_exports_document_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_exports
    ADD CONSTRAINT dm_exports_document_id_fkey FOREIGN KEY (document_id) REFERENCES public.dm_documents(id) ON DELETE CASCADE;


--
-- Name: dm_exports dm_exports_file_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_exports
    ADD CONSTRAINT dm_exports_file_id_fkey FOREIGN KEY (file_id) REFERENCES public.dm_stored_files(id) ON DELETE SET NULL;


--
-- Name: dm_exports dm_exports_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_exports
    ADD CONSTRAINT dm_exports_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_generation_jobs dm_generation_jobs_created_by_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_generation_jobs
    ADD CONSTRAINT dm_generation_jobs_created_by_user_id_fkey FOREIGN KEY (created_by_user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: dm_generation_jobs dm_generation_jobs_document_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_generation_jobs
    ADD CONSTRAINT dm_generation_jobs_document_id_fkey FOREIGN KEY (document_id) REFERENCES public.dm_documents(id) ON DELETE CASCADE;


--
-- Name: dm_generation_jobs dm_generation_jobs_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_generation_jobs
    ADD CONSTRAINT dm_generation_jobs_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_invitations dm_invitations_invited_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_invitations
    ADD CONSTRAINT dm_invitations_invited_by_fkey FOREIGN KEY (invited_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: dm_invitations dm_invitations_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_invitations
    ADD CONSTRAINT dm_invitations_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_memberships dm_memberships_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_memberships
    ADD CONSTRAINT dm_memberships_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_memberships dm_memberships_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_memberships
    ADD CONSTRAINT dm_memberships_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: dm_notifications dm_notifications_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_notifications
    ADD CONSTRAINT dm_notifications_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_notifications dm_notifications_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_notifications
    ADD CONSTRAINT dm_notifications_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: dm_organizations dm_organizations_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_organizations
    ADD CONSTRAINT dm_organizations_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: dm_platform_admins dm_platform_admins_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_platform_admins
    ADD CONSTRAINT dm_platform_admins_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: dm_prompt_templates dm_prompt_templates_document_type_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_prompt_templates
    ADD CONSTRAINT dm_prompt_templates_document_type_id_fkey FOREIGN KEY (document_type_id) REFERENCES public.dm_document_types(id) ON DELETE CASCADE;


--
-- Name: dm_prompt_templates dm_prompt_templates_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_prompt_templates
    ADD CONSTRAINT dm_prompt_templates_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_prompt_templates dm_prompt_templates_standard_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_prompt_templates
    ADD CONSTRAINT dm_prompt_templates_standard_id_fkey FOREIGN KEY (standard_id) REFERENCES public.dm_standards(id) ON DELETE CASCADE;


--
-- Name: dm_quota_claims dm_quota_claims_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_quota_claims
    ADD CONSTRAINT dm_quota_claims_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: dm_revisions dm_revisions_created_by_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_revisions
    ADD CONSTRAINT dm_revisions_created_by_user_id_fkey FOREIGN KEY (created_by_user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: dm_revisions dm_revisions_document_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_revisions
    ADD CONSTRAINT dm_revisions_document_id_fkey FOREIGN KEY (document_id) REFERENCES public.dm_documents(id) ON DELETE CASCADE;


--
-- Name: dm_revisions dm_revisions_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_revisions
    ADD CONSTRAINT dm_revisions_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_standard_clause_translations dm_standard_clause_translations_clause_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_standard_clause_translations
    ADD CONSTRAINT dm_standard_clause_translations_clause_id_fkey FOREIGN KEY (clause_id) REFERENCES public.dm_standard_clauses(id) ON DELETE CASCADE;


--
-- Name: dm_standard_clauses dm_standard_clauses_standard_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_standard_clauses
    ADD CONSTRAINT dm_standard_clauses_standard_id_fkey FOREIGN KEY (standard_id) REFERENCES public.dm_standards(id) ON DELETE CASCADE;


--
-- Name: dm_stored_files dm_stored_files_created_by_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_stored_files
    ADD CONSTRAINT dm_stored_files_created_by_user_id_fkey FOREIGN KEY (created_by_user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: dm_stored_files dm_stored_files_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_stored_files
    ADD CONSTRAINT dm_stored_files_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_usage_records dm_usage_records_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_usage_records
    ADD CONSTRAINT dm_usage_records_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: dm_user_profiles dm_user_profiles_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_user_profiles
    ADD CONSTRAINT dm_user_profiles_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: dm_workflow_defaults dm_workflow_defaults_document_type_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_workflow_defaults
    ADD CONSTRAINT dm_workflow_defaults_document_type_id_fkey FOREIGN KEY (document_type_id) REFERENCES public.dm_document_types(id);


--
-- Name: dm_workflow_defaults dm_workflow_defaults_organization_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dm_workflow_defaults
    ADD CONSTRAINT dm_workflow_defaults_organization_id_fkey FOREIGN KEY (organization_id) REFERENCES public.dm_organizations(id) ON DELETE CASCADE;


--
-- Name: translation_audits translation_audits_job_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.translation_audits
    ADD CONSTRAINT translation_audits_job_id_fkey FOREIGN KEY (job_id) REFERENCES public.translation_jobs(id) ON DELETE SET NULL;


--
-- Name: translation_items translation_items_job_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.translation_items
    ADD CONSTRAINT translation_items_job_id_fkey FOREIGN KEY (job_id) REFERENCES public.translation_jobs(id) ON DELETE CASCADE;


--
-- Name: seo_revisions admin_delete_seo_revisions; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY admin_delete_seo_revisions ON public.seo_revisions FOR DELETE TO authenticated USING (public.is_admin());


--
-- Name: seo_revisions admin_insert_seo_revisions; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY admin_insert_seo_revisions ON public.seo_revisions FOR INSERT TO authenticated WITH CHECK (public.is_admin());


--
-- Name: translation_glossaries admin_manage_glossaries; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY admin_manage_glossaries ON public.translation_glossaries TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: translation_audits admin_manage_translation_audits; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY admin_manage_translation_audits ON public.translation_audits TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: translation_items admin_manage_translation_items; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY admin_manage_translation_items ON public.translation_items TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: translation_jobs admin_manage_translation_jobs; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY admin_manage_translation_jobs ON public.translation_jobs TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: ui_string_translations admin_manage_ui_strings; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY admin_manage_ui_strings ON public.ui_string_translations TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: seo_revisions admin_read_seo_revisions; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY admin_read_seo_revisions ON public.seo_revisions FOR SELECT TO authenticated USING (public.is_admin());


--
-- Name: seo_revisions admin_update_seo_revisions; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY admin_update_seo_revisions ON public.seo_revisions FOR UPDATE TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: seo_metadata admin_write_seo_metadata; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY admin_write_seo_metadata ON public.seo_metadata TO authenticated USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: dm_approval_steps; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_approval_steps ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_audit_logs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_audit_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_audit_logs dm_audit_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_audit_select ON public.dm_audit_logs FOR SELECT TO authenticated USING ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]) OR public.dm_is_platform_admin()));


--
-- Name: dm_change_requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_change_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_change_requests dm_change_requests_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_change_requests_delete ON public.dm_change_requests FOR DELETE TO authenticated USING (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]));


--
-- Name: dm_change_requests dm_change_requests_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_change_requests_insert ON public.dm_change_requests FOR INSERT TO authenticated WITH CHECK ((public.dm_is_member(organization_id) AND (requested_by_user_id = ( SELECT auth.uid() AS uid)) AND ((document_id IS NULL) OR (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE ((d.id = dm_change_requests.document_id) AND (d.organization_id = dm_change_requests.organization_id)))))));


--
-- Name: dm_change_requests dm_change_requests_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_change_requests_select ON public.dm_change_requests FOR SELECT TO authenticated USING ((public.dm_is_member(organization_id) AND ((document_id IS NULL) OR (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE ((d.id = dm_change_requests.document_id) AND (d.organization_id = dm_change_requests.organization_id)))))));


--
-- Name: dm_change_requests dm_change_requests_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_change_requests_update ON public.dm_change_requests FOR UPDATE TO authenticated USING ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND ((document_id IS NULL) OR public.dm_can_edit_document(organization_id, document_id)))) WITH CHECK ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND ((document_id IS NULL) OR public.dm_can_edit_document(organization_id, document_id))));


--
-- Name: dm_comments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_comments ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_comments dm_comments_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_comments_insert ON public.dm_comments FOR INSERT TO authenticated WITH CHECK ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text, 'Reviewer'::text, 'Approver'::text]) AND (user_id = ( SELECT auth.uid() AS uid)) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE ((d.id = dm_comments.document_id) AND (d.organization_id = dm_comments.organization_id))))));


--
-- Name: dm_comments dm_comments_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_comments_select ON public.dm_comments FOR SELECT TO authenticated USING ((public.dm_is_member(organization_id) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE (d.id = dm_comments.document_id)))));


--
-- Name: dm_comments dm_comments_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_comments_update ON public.dm_comments FOR UPDATE TO authenticated USING ((public.dm_is_member(organization_id) AND ((user_id = ( SELECT auth.uid() AS uid)) OR public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text])) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE ((d.id = dm_comments.document_id) AND (d.organization_id = dm_comments.organization_id)))))) WITH CHECK ((public.dm_is_member(organization_id) AND ((user_id = ( SELECT auth.uid() AS uid)) OR public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text])) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE ((d.id = dm_comments.document_id) AND (d.organization_id = dm_comments.organization_id))))));


--
-- Name: dm_departments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_departments ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_departments dm_departments_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_departments_select ON public.dm_departments FOR SELECT TO authenticated USING (public.dm_is_member(organization_id));


--
-- Name: dm_departments dm_departments_write; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_departments_write ON public.dm_departments TO authenticated USING (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text])) WITH CHECK (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]));


--
-- Name: dm_distribution_acks; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_distribution_acks ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_distribution_acks dm_distribution_acks_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_distribution_acks_insert ON public.dm_distribution_acks FOR INSERT TO authenticated WITH CHECK ((public.dm_is_member(organization_id) AND (user_id = ( SELECT auth.uid() AS uid)) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE (d.id = dm_distribution_acks.document_id)))));


--
-- Name: dm_distribution_acks dm_distribution_acks_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_distribution_acks_select ON public.dm_distribution_acks FOR SELECT TO authenticated USING ((public.dm_is_member(organization_id) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE (d.id = dm_distribution_acks.document_id)))));


--
-- Name: dm_distribution_acks dm_distribution_acks_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_distribution_acks_update ON public.dm_distribution_acks FOR UPDATE TO authenticated USING ((public.dm_is_member(organization_id) AND (user_id = ( SELECT auth.uid() AS uid)))) WITH CHECK ((public.dm_is_member(organization_id) AND (user_id = ( SELECT auth.uid() AS uid))));


--
-- Name: dm_distribution_rules; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_distribution_rules ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_distribution_rules dm_distribution_rules_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_distribution_rules_delete ON public.dm_distribution_rules FOR DELETE TO authenticated USING ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE (d.id = dm_distribution_rules.document_id)))));


--
-- Name: dm_distribution_rules dm_distribution_rules_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_distribution_rules_insert ON public.dm_distribution_rules FOR INSERT TO authenticated WITH CHECK ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND (created_by_user_id = ( SELECT auth.uid() AS uid)) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE (d.id = dm_distribution_rules.document_id)))));


--
-- Name: dm_distribution_rules dm_distribution_rules_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_distribution_rules_select ON public.dm_distribution_rules FOR SELECT TO authenticated USING ((public.dm_is_member(organization_id) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE (d.id = dm_distribution_rules.document_id)))));


--
-- Name: dm_distribution_rules dm_distribution_rules_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_distribution_rules_update ON public.dm_distribution_rules FOR UPDATE TO authenticated USING ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE (d.id = dm_distribution_rules.document_id))))) WITH CHECK ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE (d.id = dm_distribution_rules.document_id)))));


--
-- Name: dm_document_acl; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_document_acl ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_document_acl dm_document_acl_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_acl_delete ON public.dm_document_acl FOR DELETE TO authenticated USING (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]));


--
-- Name: dm_document_acl dm_document_acl_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_acl_insert ON public.dm_document_acl FOR INSERT TO authenticated WITH CHECK (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]));


--
-- Name: dm_document_acl dm_document_acl_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_acl_select ON public.dm_document_acl FOR SELECT TO authenticated USING ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]) OR (public.dm_is_member(organization_id) AND (((subject_type = 'user'::text) AND (subject_user_id = ( SELECT auth.uid() AS uid))) OR ((subject_type = 'role'::text) AND public.dm_has_role(organization_id, ARRAY[subject_role]))))));


--
-- Name: dm_document_acl dm_document_acl_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_acl_update ON public.dm_document_acl FOR UPDATE TO authenticated USING (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text])) WITH CHECK (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]));


--
-- Name: dm_document_locks; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_document_locks ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_document_locks dm_document_locks_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_locks_delete ON public.dm_document_locks FOR DELETE TO authenticated USING ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]) OR (public.dm_has_role(organization_id, ARRAY['Editor'::text]) AND public.dm_can_edit_document(organization_id, document_id) AND ((user_id = ( SELECT auth.uid() AS uid)) OR (expires_at <= now())))));


--
-- Name: dm_document_locks dm_document_locks_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_locks_insert ON public.dm_document_locks FOR INSERT TO authenticated WITH CHECK ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND public.dm_can_edit_document(organization_id, document_id) AND (user_id = ( SELECT auth.uid() AS uid))));


--
-- Name: dm_document_locks dm_document_locks_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_locks_select ON public.dm_document_locks FOR SELECT TO authenticated USING ((public.dm_is_member(organization_id) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE (d.id = dm_document_locks.document_id)))));


--
-- Name: dm_document_locks dm_document_locks_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_locks_update ON public.dm_document_locks FOR UPDATE TO authenticated USING ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND public.dm_can_edit_document(organization_id, document_id) AND ((user_id = ( SELECT auth.uid() AS uid)) OR (expires_at <= now())))) WITH CHECK ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND public.dm_can_edit_document(organization_id, document_id) AND (user_id = ( SELECT auth.uid() AS uid))));


--
-- Name: dm_document_sequences; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_document_sequences ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_document_sequences dm_document_sequences_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_sequences_select ON public.dm_document_sequences FOR SELECT TO authenticated USING (public.dm_is_member(organization_id));


--
-- Name: dm_document_templates; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_document_templates ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_document_templates dm_document_templates_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_templates_delete ON public.dm_document_templates FOR DELETE TO authenticated USING (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]));


--
-- Name: dm_document_templates dm_document_templates_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_templates_insert ON public.dm_document_templates FOR INSERT TO authenticated WITH CHECK ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND (created_by_user_id = ( SELECT auth.uid() AS uid))));


--
-- Name: dm_document_templates dm_document_templates_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_templates_select ON public.dm_document_templates FOR SELECT TO authenticated USING (public.dm_is_member(organization_id));


--
-- Name: dm_document_templates dm_document_templates_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_templates_update ON public.dm_document_templates FOR UPDATE TO authenticated USING (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text])) WITH CHECK (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]));


--
-- Name: dm_document_types; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_document_types ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_document_types dm_document_types_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_types_admin ON public.dm_document_types TO authenticated USING (public.dm_is_platform_admin()) WITH CHECK (public.dm_is_platform_admin());


--
-- Name: dm_document_types dm_document_types_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_document_types_read ON public.dm_document_types FOR SELECT TO authenticated USING (true);


--
-- Name: dm_documents; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_documents ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_documents dm_documents_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_documents_delete ON public.dm_documents FOR DELETE TO authenticated USING ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]) AND (status = 'Draft'::text)));


--
-- Name: dm_documents dm_documents_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_documents_insert ON public.dm_documents FOR INSERT TO authenticated WITH CHECK (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]));


--
-- Name: dm_documents dm_documents_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_documents_select ON public.dm_documents FOR SELECT TO authenticated USING ((public.dm_is_member(organization_id) AND ((NOT confidential) OR public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]) OR (EXISTS ( SELECT 1
   FROM public.dm_document_acl a
  WHERE ((a.document_id = dm_documents.id) AND (((a.subject_type = 'user'::text) AND (a.subject_user_id = ( SELECT auth.uid() AS uid))) OR ((a.subject_type = 'role'::text) AND public.dm_has_role(a.organization_id, ARRAY[a.subject_role])))))))));


--
-- Name: dm_documents dm_documents_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_documents_update ON public.dm_documents FOR UPDATE TO authenticated USING ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text, 'Reviewer'::text, 'Approver'::text]) AND (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]) OR (((NOT confidential) OR (EXISTS ( SELECT 1
   FROM public.dm_document_acl a
  WHERE ((a.document_id = dm_documents.id) AND (a.access = 'edit'::text) AND (((a.subject_type = 'user'::text) AND (a.subject_user_id = ( SELECT auth.uid() AS uid))) OR ((a.subject_type = 'role'::text) AND public.dm_has_role(a.organization_id, ARRAY[a.subject_role]))))))) AND ((NOT public.dm_document_has_any_acl(organization_id, id)) OR (EXISTS ( SELECT 1
   FROM public.dm_document_acl a
  WHERE ((a.document_id = dm_documents.id) AND (a.access = 'edit'::text) AND (((a.subject_type = 'user'::text) AND (a.subject_user_id = ( SELECT auth.uid() AS uid))) OR ((a.subject_type = 'role'::text) AND public.dm_has_role(a.organization_id, ARRAY[a.subject_role]))))))))))) WITH CHECK ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text, 'Reviewer'::text, 'Approver'::text]) AND (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]) OR (((NOT confidential) OR (EXISTS ( SELECT 1
   FROM public.dm_document_acl a
  WHERE ((a.document_id = dm_documents.id) AND (a.access = 'edit'::text) AND (((a.subject_type = 'user'::text) AND (a.subject_user_id = ( SELECT auth.uid() AS uid))) OR ((a.subject_type = 'role'::text) AND public.dm_has_role(a.organization_id, ARRAY[a.subject_role]))))))) AND ((NOT public.dm_document_has_any_acl(organization_id, id)) OR (EXISTS ( SELECT 1
   FROM public.dm_document_acl a
  WHERE ((a.document_id = dm_documents.id) AND (a.access = 'edit'::text) AND (((a.subject_type = 'user'::text) AND (a.subject_user_id = ( SELECT auth.uid() AS uid))) OR ((a.subject_type = 'role'::text) AND public.dm_has_role(a.organization_id, ARRAY[a.subject_role])))))))))));


--
-- Name: dm_export_labels; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_export_labels ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_export_labels dm_export_labels_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_export_labels_admin ON public.dm_export_labels TO authenticated USING (public.dm_is_platform_admin()) WITH CHECK (public.dm_is_platform_admin());


--
-- Name: dm_export_labels dm_export_labels_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_export_labels_read ON public.dm_export_labels FOR SELECT TO authenticated USING (true);


--
-- Name: dm_exports; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_exports ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_exports dm_exports_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_exports_insert ON public.dm_exports FOR INSERT TO authenticated WITH CHECK ((public.dm_is_member(organization_id) AND (created_by_user_id = ( SELECT auth.uid() AS uid)) AND ((document_id IS NULL) OR (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE ((d.id = dm_exports.document_id) AND (d.organization_id = dm_exports.organization_id)))))));


--
-- Name: dm_exports dm_exports_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_exports_select ON public.dm_exports FOR SELECT TO authenticated USING ((public.dm_is_member(organization_id) AND (((document_id IS NOT NULL) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE ((d.id = dm_exports.document_id) AND (d.organization_id = dm_exports.organization_id))))) OR ((document_id IS NULL) AND (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]) OR (created_by_user_id = ( SELECT auth.uid() AS uid)))))));


--
-- Name: dm_stored_files dm_files_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_files_insert ON public.dm_stored_files FOR INSERT TO authenticated WITH CHECK ((public.dm_is_member(organization_id) AND ((created_by_user_id IS NULL) OR (created_by_user_id = ( SELECT auth.uid() AS uid))) AND ((public.dm_export_document_id(storage_key) IS NULL) OR (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE ((d.id = public.dm_export_document_id(dm_stored_files.storage_key)) AND (d.organization_id = dm_stored_files.organization_id)))))));


--
-- Name: dm_stored_files dm_files_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_files_select ON public.dm_stored_files FOR SELECT TO authenticated USING ((public.dm_is_member(organization_id) AND
CASE
    WHEN (public.dm_export_document_id(storage_key) IS NOT NULL) THEN (EXISTS ( SELECT 1
       FROM public.dm_documents d
      WHERE ((d.id = public.dm_export_document_id(dm_stored_files.storage_key)) AND (d.organization_id = dm_stored_files.organization_id))))
    WHEN ((storage.foldername(storage_key))[2] = 'exports'::text) THEN (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]) OR (created_by_user_id = ( SELECT auth.uid() AS uid)))
    ELSE true
END));


--
-- Name: dm_generation_jobs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_generation_jobs ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_invitations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_invitations ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_invitations dm_invitations_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_invitations_admin ON public.dm_invitations TO authenticated USING (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text])) WITH CHECK ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]) AND ((NOT ('Owner'::text = ANY (roles))) OR public.dm_has_role(organization_id, ARRAY['Owner'::text]))));


--
-- Name: dm_generation_jobs dm_jobs_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_jobs_select ON public.dm_generation_jobs FOR SELECT TO authenticated USING (((public.dm_is_member(organization_id) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE ((d.id = dm_generation_jobs.document_id) AND (d.organization_id = dm_generation_jobs.organization_id))))) OR public.dm_is_platform_admin()));


--
-- Name: dm_generation_jobs dm_jobs_write; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_jobs_write ON public.dm_generation_jobs TO authenticated USING ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND public.dm_can_edit_document(organization_id, document_id))) WITH CHECK ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND public.dm_can_edit_document(organization_id, document_id)));


--
-- Name: dm_long_jobs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_long_jobs ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_memberships; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_memberships ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_memberships dm_memberships_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_memberships_delete ON public.dm_memberships FOR DELETE TO authenticated USING (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]));


--
-- Name: dm_memberships dm_memberships_manage; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_memberships_manage ON public.dm_memberships FOR UPDATE TO authenticated USING ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]) OR (user_id = ( SELECT auth.uid() AS uid)))) WITH CHECK ((public.dm_is_member(organization_id) AND (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]) OR (user_id = ( SELECT auth.uid() AS uid)))));


--
-- Name: dm_memberships dm_memberships_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_memberships_select ON public.dm_memberships FOR SELECT TO authenticated USING (((user_id = auth.uid()) OR public.dm_is_member(organization_id) OR public.dm_is_platform_admin()));


--
-- Name: dm_notifications; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_notifications ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_notifications dm_notifications_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_notifications_own ON public.dm_notifications FOR SELECT TO authenticated USING ((user_id = auth.uid()));


--
-- Name: dm_notifications dm_notifications_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_notifications_read ON public.dm_notifications FOR UPDATE TO authenticated USING ((user_id = auth.uid())) WITH CHECK ((user_id = auth.uid()));


--
-- Name: dm_organizations dm_org_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_org_select ON public.dm_organizations FOR SELECT TO authenticated USING ((public.dm_is_member(id) OR public.dm_is_platform_admin()));


--
-- Name: dm_organizations dm_org_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_org_update ON public.dm_organizations FOR UPDATE TO authenticated USING ((public.dm_has_role(id, ARRAY['Owner'::text, 'Admin'::text]) OR public.dm_is_platform_admin())) WITH CHECK ((public.dm_has_role(id, ARRAY['Owner'::text, 'Admin'::text]) OR public.dm_is_platform_admin()));


--
-- Name: dm_organizations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_organizations ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_platform_admins; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_platform_admins ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_platform_admins dm_platform_admins_self; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_platform_admins_self ON public.dm_platform_admins FOR SELECT TO authenticated USING (((user_id = auth.uid()) OR public.dm_is_platform_admin()));


--
-- Name: dm_prompt_templates; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_prompt_templates ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_prompt_templates dm_prompt_templates_org_write; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_prompt_templates_org_write ON public.dm_prompt_templates TO authenticated USING ((((organization_id IS NOT NULL) AND public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text])) OR ((organization_id IS NULL) AND public.dm_is_platform_admin()))) WITH CHECK ((((organization_id IS NOT NULL) AND public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text])) OR ((organization_id IS NULL) AND public.dm_is_platform_admin())));


--
-- Name: dm_prompt_templates dm_prompt_templates_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_prompt_templates_read ON public.dm_prompt_templates FOR SELECT TO authenticated USING (((organization_id IS NULL) OR public.dm_is_member(organization_id) OR public.dm_is_platform_admin()));


--
-- Name: dm_quota_claims; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_quota_claims ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_revisions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_revisions ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_revisions dm_revisions_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_revisions_insert ON public.dm_revisions FOR INSERT TO authenticated WITH CHECK ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND (created_by_user_id = ( SELECT auth.uid() AS uid)) AND public.dm_can_edit_document(organization_id, document_id)));


--
-- Name: dm_revisions dm_revisions_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_revisions_select ON public.dm_revisions FOR SELECT TO authenticated USING ((public.dm_is_member(organization_id) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE (d.id = dm_revisions.document_id)))));


--
-- Name: dm_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_standard_clause_translations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_standard_clause_translations ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_standard_clause_translations dm_standard_clause_translations_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_standard_clause_translations_admin ON public.dm_standard_clause_translations TO authenticated USING (public.dm_is_platform_admin()) WITH CHECK (public.dm_is_platform_admin());


--
-- Name: dm_standard_clause_translations dm_standard_clause_translations_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_standard_clause_translations_read ON public.dm_standard_clause_translations FOR SELECT TO authenticated USING (true);


--
-- Name: dm_standard_clauses; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_standard_clauses ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_standard_clauses dm_standard_clauses_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_standard_clauses_admin ON public.dm_standard_clauses TO authenticated USING (public.dm_is_platform_admin()) WITH CHECK (public.dm_is_platform_admin());


--
-- Name: dm_standard_clauses dm_standard_clauses_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_standard_clauses_read ON public.dm_standard_clauses FOR SELECT TO authenticated USING (true);


--
-- Name: dm_standards; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_standards ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_standards dm_standards_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_standards_admin ON public.dm_standards TO authenticated USING (public.dm_is_platform_admin()) WITH CHECK (public.dm_is_platform_admin());


--
-- Name: dm_standards dm_standards_read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_standards_read ON public.dm_standards FOR SELECT TO authenticated USING (true);


--
-- Name: dm_approval_steps dm_steps_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_steps_insert ON public.dm_approval_steps FOR INSERT TO authenticated WITH CHECK ((public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text, 'Editor'::text]) AND public.dm_can_edit_document(organization_id, document_id)));


--
-- Name: dm_approval_steps dm_steps_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_steps_select ON public.dm_approval_steps FOR SELECT TO authenticated USING ((public.dm_is_member(organization_id) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE ((d.id = dm_approval_steps.document_id) AND (d.organization_id = dm_approval_steps.organization_id))))));


--
-- Name: dm_approval_steps dm_steps_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_steps_update ON public.dm_approval_steps FOR UPDATE TO authenticated USING ((((assigned_user_id = ( SELECT auth.uid() AS uid)) OR public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text])) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE ((d.id = dm_approval_steps.document_id) AND (d.organization_id = dm_approval_steps.organization_id)))))) WITH CHECK ((((assigned_user_id = ( SELECT auth.uid() AS uid)) OR public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text])) AND (EXISTS ( SELECT 1
   FROM public.dm_documents d
  WHERE ((d.id = dm_approval_steps.document_id) AND (d.organization_id = dm_approval_steps.organization_id))))));


--
-- Name: dm_stored_files; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_stored_files ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_usage_records; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_usage_records ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_usage_records dm_usage_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_usage_select ON public.dm_usage_records FOR SELECT TO authenticated USING ((public.dm_is_member(organization_id) OR public.dm_is_platform_admin()));


--
-- Name: dm_user_profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_user_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_user_profiles dm_user_profiles_insert_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_user_profiles_insert_own ON public.dm_user_profiles FOR INSERT TO authenticated WITH CHECK (((user_id = ( SELECT auth.uid() AS uid)) AND (deleted_at IS NULL)));


--
-- Name: dm_user_profiles dm_user_profiles_select_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_user_profiles_select_own ON public.dm_user_profiles FOR SELECT TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) OR public.dm_is_platform_admin()));


--
-- Name: dm_user_profiles dm_user_profiles_update_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_user_profiles_update_own ON public.dm_user_profiles FOR UPDATE TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) AND (deleted_at IS NULL))) WITH CHECK (((user_id = ( SELECT auth.uid() AS uid)) AND (NOT (deleted_at IS DISTINCT FROM ( SELECT p.deleted_at
   FROM public.dm_user_profiles p
  WHERE (p.user_id = ( SELECT auth.uid() AS uid)))))));


--
-- Name: dm_workflow_defaults; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dm_workflow_defaults ENABLE ROW LEVEL SECURITY;

--
-- Name: dm_workflow_defaults dm_workflow_defaults_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_workflow_defaults_delete ON public.dm_workflow_defaults FOR DELETE TO authenticated USING (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]));


--
-- Name: dm_workflow_defaults dm_workflow_defaults_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_workflow_defaults_insert ON public.dm_workflow_defaults FOR INSERT TO authenticated WITH CHECK (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]));


--
-- Name: dm_workflow_defaults dm_workflow_defaults_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_workflow_defaults_select ON public.dm_workflow_defaults FOR SELECT TO authenticated USING (public.dm_is_member(organization_id));


--
-- Name: dm_workflow_defaults dm_workflow_defaults_update; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY dm_workflow_defaults_update ON public.dm_workflow_defaults FOR UPDATE TO authenticated USING (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text])) WITH CHECK (public.dm_has_role(organization_id, ARRAY['Owner'::text, 'Admin'::text]));


--
-- Name: seo_metadata public_read_seo_metadata; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY public_read_seo_metadata ON public.seo_metadata FOR SELECT USING (true);


--
-- Name: ui_string_translations public_view_published_ui_strings; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY public_view_published_ui_strings ON public.ui_string_translations FOR SELECT USING ((status = 'published'::text));


--
-- Name: rate_limit_counters; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rate_limit_counters ENABLE ROW LEVEL SECURITY;

--
-- Name: seo_metadata; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.seo_metadata ENABLE ROW LEVEL SECURITY;

--
-- Name: seo_revisions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.seo_revisions ENABLE ROW LEVEL SECURITY;

--
-- Name: translation_audits; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.translation_audits ENABLE ROW LEVEL SECURITY;

--
-- Name: translation_glossaries; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.translation_glossaries ENABLE ROW LEVEL SECURITY;

--
-- Name: translation_items; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.translation_items ENABLE ROW LEVEL SECURITY;

--
-- Name: translation_jobs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.translation_jobs ENABLE ROW LEVEL SECURITY;

--
-- Name: ui_string_translations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ui_string_translations ENABLE ROW LEVEL SECURITY;

--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: FUNCTION claim_translation_job(p_worker text, p_stale_before timestamp with time zone); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.claim_translation_job(p_worker text, p_stale_before timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION public.claim_translation_job(p_worker text, p_stale_before timestamp with time zone) TO service_role;


--
-- Name: FUNCTION delete_my_account(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.delete_my_account() FROM PUBLIC;
GRANT ALL ON FUNCTION public.delete_my_account() TO authenticated;
GRANT ALL ON FUNCTION public.delete_my_account() TO service_role;


--
-- Name: FUNCTION dm_accept_invitation(p_token_hash text, p_display_name text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_accept_invitation(p_token_hash text, p_display_name text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_accept_invitation(p_token_hash text, p_display_name text) TO authenticated;


--
-- Name: FUNCTION dm_audit_block_deletes(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_audit_block_deletes() FROM PUBLIC;


--
-- Name: FUNCTION dm_audit_block_edits(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_audit_block_edits() FROM PUBLIC;


--
-- Name: FUNCTION dm_audit_chain_before_insert(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_audit_chain_before_insert() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_audit_chain_before_insert() TO service_role;


--
-- Name: FUNCTION dm_audit_document_delete(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_audit_document_delete() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_audit_document_delete() TO service_role;


--
-- Name: FUNCTION dm_audit_row_hash(p_prev text, p_id uuid, p_org uuid, p_entity_name text, p_entity_id uuid, p_action text, p_details jsonb, p_created_at timestamp with time zone); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_audit_row_hash(p_prev text, p_id uuid, p_org uuid, p_entity_name text, p_entity_id uuid, p_action text, p_details jsonb, p_created_at timestamp with time zone) FROM PUBLIC;


--
-- Name: FUNCTION dm_can_edit_document(p_org uuid, p_doc uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_can_edit_document(p_org uuid, p_doc uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_can_edit_document(p_org uuid, p_doc uuid) TO authenticated;


--
-- Name: FUNCTION dm_check_approval_step_immutable(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_check_approval_step_immutable() FROM PUBLIC;


--
-- Name: FUNCTION dm_check_notification_immutable(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_check_notification_immutable() FROM PUBLIC;


--
-- Name: FUNCTION dm_consume_quota(p_user uuid, p_kind text, p_period text, p_limit integer, p_floor integer, p_tool text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_consume_quota(p_user uuid, p_kind text, p_period text, p_limit integer, p_floor integer, p_tool text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_consume_quota(p_user uuid, p_kind text, p_period text, p_limit integer, p_floor integer, p_tool text) TO service_role;


--
-- Name: FUNCTION dm_create_organization(p_name text, p_sector text, p_country text, p_employee_count integer, p_default_language text, p_primary_standard_code text, p_display_name text, p_email text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_create_organization(p_name text, p_sector text, p_country text, p_employee_count integer, p_default_language text, p_primary_standard_code text, p_display_name text, p_email text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_create_organization(p_name text, p_sector text, p_country text, p_employee_count integer, p_default_language text, p_primary_standard_code text, p_display_name text, p_email text) TO authenticated;


--
-- Name: FUNCTION dm_document_has_any_acl(p_org uuid, p_doc uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_document_has_any_acl(p_org uuid, p_doc uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_document_has_any_acl(p_org uuid, p_doc uuid) TO authenticated;


--
-- Name: FUNCTION dm_execute_retention_purge(p_category text, p_days integer, p_confirm boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_execute_retention_purge(p_category text, p_days integer, p_confirm boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_execute_retention_purge(p_category text, p_days integer, p_confirm boolean) TO service_role;


--
-- Name: FUNCTION dm_export_document_id(p_key text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_export_document_id(p_key text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_export_document_id(p_key text) TO authenticated;


--
-- Name: FUNCTION dm_guard_membership_mutation(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_guard_membership_mutation() FROM PUBLIC;


--
-- Name: FUNCTION dm_has_other_owner(p_org uuid, p_exclude_user uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_has_other_owner(p_org uuid, p_exclude_user uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_has_other_owner(p_org uuid, p_exclude_user uuid) TO authenticated;


--
-- Name: FUNCTION dm_has_role(p_org uuid, p_roles text[]); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_has_role(p_org uuid, p_roles text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_has_role(p_org uuid, p_roles text[]) TO authenticated;


--
-- Name: FUNCTION dm_is_member(p_org uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_is_member(p_org uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_is_member(p_org uuid) TO authenticated;


--
-- Name: FUNCTION dm_is_platform_admin(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_is_platform_admin() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_is_platform_admin() TO authenticated;
GRANT ALL ON FUNCTION public.dm_is_platform_admin() TO service_role;


--
-- Name: FUNCTION dm_next_document_sequence(p_org uuid, p_type text, p_department text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_next_document_sequence(p_org uuid, p_type text, p_department text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_next_document_sequence(p_org uuid, p_type text, p_department text) TO authenticated;


--
-- Name: FUNCTION dm_notify(p_org uuid, p_user uuid, p_type text, p_payload jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_notify(p_org uuid, p_user uuid, p_type text, p_payload jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_notify(p_org uuid, p_user uuid, p_type text, p_payload jsonb) TO authenticated;


--
-- Name: FUNCTION dm_preview_retention_purge(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_preview_retention_purge() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_preview_retention_purge() TO service_role;


--
-- Name: FUNCTION dm_prune_rate_limits(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_prune_rate_limits() FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_prune_rate_limits() TO service_role;


--
-- Name: FUNCTION dm_record_generation(p_org uuid, p_prompt_tokens integer, p_completion_tokens integer, p_cost numeric); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_record_generation(p_org uuid, p_prompt_tokens integer, p_completion_tokens integer, p_cost numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_record_generation(p_org uuid, p_prompt_tokens integer, p_completion_tokens integer, p_cost numeric) TO authenticated;


--
-- Name: FUNCTION dm_release_quota(p_user uuid, p_kind text, p_period text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_release_quota(p_user uuid, p_kind text, p_period text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_release_quota(p_user uuid, p_kind text, p_period text) TO service_role;


--
-- Name: FUNCTION dm_storage_org_id(p_name text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_storage_org_id(p_name text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_storage_org_id(p_name text) TO authenticated;


--
-- Name: FUNCTION dm_verify_audit_chain(p_org uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.dm_verify_audit_chain(p_org uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.dm_verify_audit_chain(p_org uuid) TO authenticated;


--
-- Name: FUNCTION handle_new_user(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC;
GRANT ALL ON FUNCTION public.handle_new_user() TO service_role;


--
-- Name: FUNCTION is_admin(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.is_admin() FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_admin() TO anon;
GRANT ALL ON FUNCTION public.is_admin() TO authenticated;
GRANT ALL ON FUNCTION public.is_admin() TO service_role;


--
-- Name: TABLE seo_metadata; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.seo_metadata TO anon;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.seo_metadata TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.seo_metadata TO service_role;


--
-- Name: FUNCTION promote_seo_revision(p_revision_id uuid, p_rollback boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.promote_seo_revision(p_revision_id uuid, p_rollback boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.promote_seo_revision(p_revision_id uuid, p_rollback boolean) TO authenticated;
GRANT ALL ON FUNCTION public.promote_seo_revision(p_revision_id uuid, p_rollback boolean) TO service_role;


--
-- Name: FUNCTION rate_limit_hit(p_key text, p_limit integer, p_window_ms integer); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.rate_limit_hit(p_key text, p_limit integer, p_window_ms integer) FROM PUBLIC;
GRANT ALL ON FUNCTION public.rate_limit_hit(p_key text, p_limit integer, p_window_ms integer) TO service_role;


--
-- Name: FUNCTION sync_profile_email(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.sync_profile_email() FROM PUBLIC;
GRANT ALL ON FUNCTION public.sync_profile_email() TO service_role;


--
-- Name: FUNCTION touch_seo_metadata_updated_at(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.touch_seo_metadata_updated_at() FROM PUBLIC;


--
-- Name: FUNCTION trg_dm_revision_content_hash(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.trg_dm_revision_content_hash() FROM PUBLIC;


--
-- Name: TABLE dm_approval_steps; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_approval_steps TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_approval_steps TO service_role;


--
-- Name: TABLE dm_audit_logs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.dm_audit_logs TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_audit_logs TO service_role;


--
-- Name: TABLE dm_change_requests; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_change_requests TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_change_requests TO service_role;


--
-- Name: TABLE dm_comments; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_comments TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_comments TO service_role;


--
-- Name: TABLE dm_departments; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_departments TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_departments TO service_role;


--
-- Name: TABLE dm_distribution_acks; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_distribution_acks TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_distribution_acks TO service_role;


--
-- Name: TABLE dm_distribution_rules; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_distribution_rules TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_distribution_rules TO service_role;


--
-- Name: TABLE dm_document_acl; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_document_acl TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_document_acl TO service_role;


--
-- Name: TABLE dm_document_locks; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_document_locks TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_document_locks TO service_role;


--
-- Name: TABLE dm_document_sequences; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_document_sequences TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_document_sequences TO service_role;


--
-- Name: TABLE dm_document_templates; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_document_templates TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_document_templates TO service_role;


--
-- Name: TABLE dm_document_types; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_document_types TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_document_types TO service_role;


--
-- Name: TABLE dm_documents; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_documents TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_documents TO service_role;


--
-- Name: TABLE dm_export_labels; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_export_labels TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_export_labels TO service_role;


--
-- Name: TABLE dm_exports; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_exports TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_exports TO service_role;


--
-- Name: TABLE dm_generation_jobs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_generation_jobs TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_generation_jobs TO service_role;


--
-- Name: TABLE dm_invitations; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_invitations TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_invitations TO service_role;


--
-- Name: TABLE dm_long_jobs; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.dm_long_jobs TO service_role;


--
-- Name: TABLE dm_memberships; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_memberships TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_memberships TO service_role;


--
-- Name: TABLE dm_notifications; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_notifications TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_notifications TO service_role;


--
-- Name: TABLE dm_organizations; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_organizations TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_organizations TO service_role;


--
-- Name: TABLE dm_platform_admins; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_platform_admins TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_platform_admins TO service_role;


--
-- Name: TABLE dm_prompt_templates; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_prompt_templates TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_prompt_templates TO service_role;


--
-- Name: TABLE dm_quota_claims; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.dm_quota_claims TO service_role;


--
-- Name: TABLE dm_revisions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_revisions TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_revisions TO service_role;


--
-- Name: TABLE dm_settings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_settings TO service_role;


--
-- Name: TABLE dm_standard_clause_translations; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_standard_clause_translations TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_standard_clause_translations TO service_role;


--
-- Name: TABLE dm_standard_clauses; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_standard_clauses TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_standard_clauses TO service_role;


--
-- Name: TABLE dm_standards; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_standards TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_standards TO service_role;


--
-- Name: TABLE dm_stored_files; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_stored_files TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_stored_files TO service_role;


--
-- Name: TABLE dm_usage_records; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_usage_records TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_usage_records TO service_role;


--
-- Name: TABLE dm_user_profiles; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_user_profiles TO service_role;
GRANT SELECT,INSERT,UPDATE ON TABLE public.dm_user_profiles TO authenticated;


--
-- Name: TABLE dm_workflow_defaults; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_workflow_defaults TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.dm_workflow_defaults TO service_role;


--
-- Name: TABLE rate_limit_counters; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.rate_limit_counters TO anon;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.rate_limit_counters TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.rate_limit_counters TO service_role;


--
-- Name: TABLE seo_revisions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.seo_revisions TO anon;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.seo_revisions TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.seo_revisions TO service_role;


--
-- Name: TABLE translation_audits; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.translation_audits TO anon;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.translation_audits TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.translation_audits TO service_role;


--
-- Name: TABLE translation_glossaries; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.translation_glossaries TO anon;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.translation_glossaries TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.translation_glossaries TO service_role;


--
-- Name: TABLE translation_items; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.translation_items TO anon;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.translation_items TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.translation_items TO service_role;


--
-- Name: TABLE translation_jobs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.translation_jobs TO anon;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.translation_jobs TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.translation_jobs TO service_role;


--
-- Name: TABLE ui_string_translations; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.ui_string_translations TO anon;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.ui_string_translations TO authenticated;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.ui_string_translations TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--



--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--



--
-- PostgreSQL database dump complete
--





-- ============================================================================
-- Storage bucket ('documatic') & storage.objects RLS policies
-- ============================================================================
DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NOT NULL THEN
    ALTER TABLE storage.buckets
      ADD COLUMN IF NOT EXISTS file_size_limit bigint,
      ADD COLUMN IF NOT EXISTS allowed_mime_types text[];

    INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    VALUES (
      'documatic',
      'documatic',
      false,
      26214400,
      ARRAY[
        'application/pdf',
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        'application/zip',
        'text/csv',
        'text/plain',
        'image/png',
        'image/jpeg',
        'image/webp',
        'audio/webm',
        'audio/wav',
        'audio/x-wav',
        'audio/mpeg',
        'audio/mp4',
        'audio/ogg',
        'video/mp4',
        'video/webm'
      ]
    )
    ON CONFLICT (id) DO UPDATE
      SET public = false,
          file_size_limit = EXCLUDED.file_size_limit,
          allowed_mime_types = EXCLUDED.allowed_mime_types;
  END IF;

  IF to_regclass('storage.objects') IS NOT NULL THEN
    DROP POLICY IF EXISTS dm_storage_select ON storage.objects;
    CREATE POLICY dm_storage_select ON storage.objects
      FOR SELECT TO authenticated
      USING (
        bucket_id = 'documatic'
        AND public.dm_is_member(public.dm_storage_org_id(name))
        AND (
          CASE
            WHEN public.dm_export_document_id(name) IS NOT NULL THEN
              EXISTS (
                SELECT 1 FROM public.dm_documents d
                WHERE d.id = public.dm_export_document_id(name)
                  AND d.organization_id = public.dm_storage_org_id(name)
              )
            WHEN (storage.foldername(name))[2] = 'exports' THEN
              public.dm_has_role(public.dm_storage_org_id(name), ARRAY['Owner', 'Admin'])
              OR EXISTS (
                SELECT 1 FROM public.dm_stored_files f
                WHERE f.storage_key = storage.objects.name
                  AND f.organization_id = public.dm_storage_org_id(name)
                  AND f.created_by_user_id = (SELECT auth.uid())
              )
            ELSE true
          END
        )
      );

    DROP POLICY IF EXISTS dm_storage_insert ON storage.objects;
    CREATE POLICY dm_storage_insert ON storage.objects
      FOR INSERT TO authenticated
      WITH CHECK (
        bucket_id = 'documatic'
        AND public.dm_is_member(public.dm_storage_org_id(name))
      );

    DROP POLICY IF EXISTS dm_storage_update ON storage.objects;
    CREATE POLICY dm_storage_update ON storage.objects
      FOR UPDATE TO authenticated
      USING (
        bucket_id = 'documatic'
        AND public.dm_has_role(public.dm_storage_org_id(name), ARRAY['Owner', 'Admin', 'Editor'])
      )
      WITH CHECK (
        bucket_id = 'documatic'
        AND public.dm_has_role(public.dm_storage_org_id(name), ARRAY['Owner', 'Admin', 'Editor'])
      );

    DROP POLICY IF EXISTS dm_storage_delete ON storage.objects;
    CREATE POLICY dm_storage_delete ON storage.objects
      FOR DELETE TO authenticated
      USING (
        bucket_id = 'documatic'
        AND public.dm_has_role(public.dm_storage_org_id(name), ARRAY['Owner', 'Admin'])
      );
  END IF;
END $$;

-- Re-assert default privilege lockdown in public
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM public, anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON SEQUENCES FROM public, anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON FUNCTIONS FROM public, anon, authenticated;


-- ============================================================================
-- Reference Seed Data (Standards, Clauses, Document Types, Export Labels, Prompt Templates, Settings)
-- ============================================================================
--
-- PostgreSQL database dump
--


-- Dumped from database version 17.12 (Homebrew)
-- Dumped by pg_dump version 17.12 (Homebrew)

SET check_function_bodies = false;

--
-- Data for Name: dm_document_types; Type: TABLE DATA; Schema: public; Owner: -
--



--
-- Data for Name: dm_export_labels; Type: TABLE DATA; Schema: public; Owner: -
--



--
-- Data for Name: dm_standards; Type: TABLE DATA; Schema: public; Owner: -
--



--
-- Data for Name: dm_prompt_templates; Type: TABLE DATA; Schema: public; Owner: -
--



--
-- Data for Name: dm_settings; Type: TABLE DATA; Schema: public; Owner: -
--



--
-- Data for Name: dm_standard_clauses; Type: TABLE DATA; Schema: public; Owner: -
--



--
-- Data for Name: dm_standard_clause_translations; Type: TABLE DATA; Schema: public; Owner: -
--



--
-- PostgreSQL database dump complete
--

SET search_path = public;
