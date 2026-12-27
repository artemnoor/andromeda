-- Pin displayed elective names to the same curriculum release as the
-- selectable items. Existing receipts without group observations stay
-- byte-compatible. Historical reads never consult the current edition.
CREATE OR REPLACE FUNCTION portal.derive_route(c portal.card) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path=pg_catalog,pg_temp SET timezone='UTC' AS $$
DECLARE snap jsonb; edition_data jsonb; labels jsonb; route jsonb;
BEGIN
    snap:=cur.snapshot(c.organization_id,c.curriculum_release,c.program_key||':plan',NULL);
    SELECT value INTO edition_data FROM jsonb_array_elements(snap->'editions')
        WHERE value->>'id'=c.edition_id::text;
    PERFORM cur.check(edition_data IS NOT NULL AND snap->>'status'='ready','missing_edition');
    route:=jsonb_build_object('edition',edition_data,'requirements',snap->'requirements');
    SELECT cur.choice_details(d.organization_id,d.edition_id,d.observation_id) INTO labels
      FROM cur.edition_detail d
     WHERE (d.organization_id,d.edition_id,d.kind)=(c.organization_id,c.edition_id,'snapshot')
       AND d.at_revision<=(snap->>'revision')::bigint
     ORDER BY d.at_revision DESC LIMIT 1;
    IF jsonb_array_length(labels)>0 THEN
        route:=route||jsonb_build_object('group_details',labels);
    END IF;
    RETURN route;
END $$;
REVOKE ALL ON FUNCTION portal.derive_route FROM PUBLIC;
