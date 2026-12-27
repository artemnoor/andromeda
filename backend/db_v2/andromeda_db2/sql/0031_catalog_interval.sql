-- A cohort is known at year precision. The selected institution,
-- designation, direction, program and implementation must still share a
-- possible day. NULL bounds stay unknown, never imputed from an intake.
CREATE FUNCTION portal.require_common_period(item portal.card, owner_lo date, owner_hi date)
RETURNS daterange LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp AS $$
DECLARE span daterange;
BEGIN
    span := daterange(make_date(item.cohort,1,1),make_date(item.cohort+1,1,1))
            * daterange(owner_lo,owner_hi);
    IF item.direction_version_id IS NOT NULL THEN
        SELECT span * daterange(v.valid_from,v.valid_to) INTO span
        FROM prg.direction_version v
        WHERE v.version_id=item.direction_version_id AND v.organization_id=item.organization_id;
    END IF;
    IF item.program_version_id IS NOT NULL THEN
        SELECT span * daterange(v.valid_from,v.valid_to) INTO span
        FROM prg.program_version v
        WHERE v.version_id=item.program_version_id AND v.organization_id=item.organization_id;
    END IF;
    IF item.implementation_version_id IS NOT NULL THEN
        SELECT span * daterange(v.valid_from,v.valid_to) INTO span
        FROM prg.implementation_version v
        WHERE v.version_id=item.implementation_version_id AND v.organization_id=item.organization_id;
    END IF;
    PERFORM cur.check(span IS NOT NULL AND NOT isempty(span),'academic_scope');
    RETURN span;
END $$;
REVOKE ALL ON FUNCTION portal.require_common_period(portal.card,date,date) FROM PUBLIC;

-- Called on preflight and again by validate_card at ingestion and under
-- the activation locks. A different, expired alias cannot supply the day.
CREATE OR REPLACE FUNCTION portal.validate_owner(item portal.card) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE owner_v core.organization_version; span daterange;
BEGIN
    SELECT v.* INTO owner_v FROM core.organization_version v
    WHERE v.entity_id=item.organization_id AND v.status<>'closed'
      AND v.version_id=portal.academic_choice('organization',item.organization_id,item.organization_id,item.cohort)
      AND portal.applies(v.valid_from,v.valid_to,item.cohort);
    PERFORM cur.check(FOUND,'owner_conflict');
    span := portal.require_common_period(item,owner_v.valid_from,owner_v.valid_to);
    PERFORM cur.check(owner_v.official_name=item.university OR EXISTS (
        SELECT FROM core.entity_designation alias
        WHERE alias.subject_kind='organization' AND alias.subject_id=item.organization_id
          AND alias.organization_id=item.organization_id AND alias.status='active'
          AND alias.designation_value=item.university AND alias.designation_kind IN ('short','alternative')
          AND daterange(alias.valid_from,alias.valid_to) && span
          AND NOT EXISTS(
              WITH RECURSIVE replacements(id,lo,hi) AS (
                  SELECT n.id,n.valid_from,n.valid_to FROM core.entity_designation n
                    WHERE n.supersedes_id=alias.id
                  UNION
                  SELECT n.id,n.valid_from,n.valid_to FROM core.entity_designation n
                    JOIN replacements p ON n.supersedes_id=p.id
              )
              SELECT FROM replacements r WHERE portal.applies(r.lo,r.hi,item.cohort)
          )
    ),'owner_conflict');
END $$;

CREATE OR REPLACE FUNCTION portal.require_known(o uuid, items jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE j jsonb; item portal.card; program_id uuid; implementation_id uuid; direction_id_ uuid;
BEGIN
    PERFORM cur.check(NOT EXISTS (
        SELECT FROM portal.institution i
        WHERE (i.organization_id=o) IS DISTINCT FROM (i.slug=items#>>'{0,organization}')
    ),'owner_conflict');
    IF NOT EXISTS (SELECT FROM core.organization WHERE id=o) THEN RETURN; END IF;
    FOR j IN SELECT value FROM jsonb_array_elements(items) LOOP
        -- No previously resolved IDs may leak into the next partial chain.
        item:=NULL;
        item.organization_id:=o;
        item.university:=j->>'university';
        item.cohort:=(j->>'cohort')::integer;
        item.card_key:=j->>'id';
        item.program_key:=j->>'program';
        item.title:=j->>'name';
        item.level_code:=j->>'level';
        item.code:=j->>'code';
        item.direction:=j->>'direction';
        item.academic_key:=j#>>'{route,program}';
        item.academic_name:=j#>>'{route,name}';
        item.route_scope:=j#>>'{route,scope}';
        item.study_form:=j#>>'{route,study_form}';
        item.duration_months:=(j#>>'{route,duration_months}')::integer;
        item.delivery_mode:=j#>>'{route,delivery_mode}';
        SELECT (result_json->>'entity_id')::uuid INTO program_id
            FROM ing.idempotency_record WHERE scope='prg.create_program:'||o::text
              AND idempotency_key='rc:program:'||coalesce(item.academic_key,item.program_key)
              AND state='completed';
        SELECT (result_json->>'entity_id')::uuid INTO implementation_id
            FROM ing.idempotency_record WHERE scope='prg.create_implementation:'||o::text
              AND idempotency_key='rc:cohort:'||item.card_key AND state='completed';
        IF program_id IS NULL THEN
            PERFORM cur.check(implementation_id IS NULL,'academic_scope');
            direction_id_:=portal.intake_direction(o,item.level_code,item.code,item.direction,item.cohort);
            IF direction_id_ IS NOT NULL THEN
                item.direction_version_id:=portal.academic_choice('direction',direction_id_,o,item.cohort);
            END IF;
            PERFORM portal.validate_owner(item);
            CONTINUE;
        END IF;
        SELECT portal.academic_choice('program',pr.id,o,item.cohort),
               portal.academic_choice('direction',pr.direction_id,o,item.cohort)
            INTO item.program_version_id,item.direction_version_id
            FROM prg.program pr WHERE pr.id=program_id;
        PERFORM portal.validate_program(item);
        IF implementation_id IS NOT NULL THEN
            item.implementation_version_id:=portal.academic_choice('implementation',implementation_id,o,item.cohort);
            PERFORM portal.validate_implementation(item);
        END IF;
        PERFORM portal.validate_owner(item);
    END LOOP;
END $$;

-- An upgrade may not silently bless an incompatible current catalogue.
-- Withdraw the affected cards using the prior release and retry. Never
-- rewrite a historical delivery, decision, published answer or receipt.
LOCK TABLE portal.current_card IN SHARE MODE;
DO $$
BEGIN
    PERFORM portal.validate_owner(c)
      FROM portal.current_card a
      JOIN portal.delta d USING(card_key,revision)
      JOIN portal.card c ON (c.card_key,c.delivery_id)=(d.card_key,d.delivery_id)
     WHERE NOT d.withdrawn;
END $$;
