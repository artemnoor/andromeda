-- Compute temporal eligibility over whole histories. The scope filter
-- constrains subject keys only, never individual versions or evidence.
-- Keep one selector for point reads, historical queries and releases.
CREATE FUNCTION pub._limited_versions(v date,k timestamptz,with_domains boolean,
                                    only_kind text,only_id uuid,selected_org uuid)
RETURNS TABLE(kind text,version_id uuid,entity_id uuid,root_org uuid,channel text,state text)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET jit=off AS $$
 WITH RECURSIVE versions AS MATERIALIZED (
    SELECT a.kind,a.version_id,a.entity_id,a.supersedes_version_id,
           NULL::uuid AS root_org,'academic'::text AS channel,
           pub._period_state(a.valid_from,a.valid_to,a.valid_from_open,a.valid_to_open,v) AS state
      FROM pub.academic_period a
     WHERE a.recorded_at<=k AND (only_kind IS NULL OR only_kind=a.kind)
       AND (only_id IS NULL OR only_id=a.entity_id)
       AND (selected_org IS NULL OR (a.kind,a.entity_id) IN (
            SELECT p.kind,p.subject FROM pub._academic_scope(selected_org,v,k) p
       ))
    UNION ALL
    SELECT d.kind,d.version_id,d.entity_id,d.supersedes_version_id,d.root_org,d.channel,
           pub._period_state(d.valid_from,d.valid_to,d.valid_from_open,d.valid_to_open,v)
      FROM pub.domain_catalog d
     WHERE with_domains AND d.recorded_at<=k AND (only_kind IS NULL OR only_kind=d.kind)
       AND (only_id IS NULL OR only_id=d.entity_id)
 ), displaced(kind,entity_id,ref) AS (
    SELECT x.kind,x.entity_id,x.supersedes_version_id FROM versions x
     WHERE x.state<>'outside' AND x.supersedes_version_id IS NOT NULL
    UNION
    SELECT p.kind,p.entity_id,p.supersedes_version_id
      FROM displaced s JOIN versions p ON p.kind=s.kind AND p.entity_id=s.entity_id AND p.version_id=s.ref
     WHERE p.supersedes_version_id IS NOT NULL
 ), eligible AS (
    SELECT x.*,bool_or(x.state='active') OVER (PARTITION BY x.kind,x.entity_id) AS definite
      FROM versions x
     WHERE x.state<>'outside' AND NOT EXISTS (
         SELECT FROM displaced s WHERE s.kind=x.kind AND s.entity_id=x.entity_id AND s.ref=x.version_id)
 )
 -- Unknown bounds cannot prove applicability against a definite version.
 -- Retain uncertainty when it is the only evidence. Multiple applicable
 -- versions are returned together, never resolved by arbitrary row order.
 SELECT e.kind,e.version_id,e.entity_id,e.root_org,e.channel,e.state
   FROM eligible e WHERE e.state='active' OR NOT e.definite
$$;
REVOKE ALL ON FUNCTION pub._limited_versions FROM PUBLIC;

CREATE OR REPLACE FUNCTION pub._visible_versions(v date,k timestamptz,with_domains boolean,
                                    only_kind text DEFAULT NULL,only_id uuid DEFAULT NULL)
RETURNS TABLE(kind text,version_id uuid,entity_id uuid,root_org uuid,channel text,state text)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET jit=off AS $$
 SELECT * FROM pub._limited_versions(v,k,with_domains,only_kind,only_id,NULL)
$$;

-- Most academic snapshots are closed within their roots. In that case
-- avoid evaluating periods in every other school. If an edge leaves the
-- initial set, start the usual recursive search at the missing subjects.
-- For other channels, use the full catalog and follow only reached edges.
-- Keep duplicates of invalid manual projections visible as ambiguities.
CREATE OR REPLACE FUNCTION pub._selection(org uuid,ch text,v date,k timestamptz)
RETURNS TABLE(component_kind text,row_version_ref uuid,entity_id uuid,period_state text)
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp SET jit=off AS $$
 WITH RECURSIVE direct AS MATERIALIZED (
    SELECT * FROM pub._limited_versions(v,k,false,NULL,NULL,org)
     WHERE ch='academic' AND org IS NOT NULL
 ), outside(kind,subject) AS MATERIALIZED (
    SELECT edge.ref_kind,edge.ref_id FROM direct c
     CROSS JOIN LATERAL pub.entry_references(c.kind,c.version_id) edge
    EXCEPT SELECT c.kind,c.entity_id FROM direct c
 ), candidates AS MATERIALIZED (
    SELECT * FROM pub._visible_versions(v,k,ch<>'academic')
     WHERE ch<>'academic' OR EXISTS (SELECT FROM outside)
 ), roots AS (
    SELECT c.kind,c.version_id FROM candidates c JOIN outside a
        ON c.kind=a.kind AND c.entity_id=a.subject
    UNION ALL SELECT c.kind,c.version_id FROM candidates c WHERE c.root_org=org AND c.channel=ch
 ), reachable(kind,ref) AS (
    SELECT kind,version_id FROM roots
    UNION
    SELECT c.kind,c.version_id FROM reachable r
     CROSS JOIN LATERAL pub.entry_references(r.kind,r.ref) edge
     JOIN candidates c ON c.kind=edge.ref_kind AND c.entity_id=edge.ref_id
 ), chosen AS (
    SELECT c.kind,c.version_id,c.entity_id,c.state FROM direct c
    UNION ALL
    SELECT c.kind,c.version_id,c.entity_id,c.state
      FROM reachable r JOIN candidates c ON c.kind=r.kind AND c.version_id=r.ref
     WHERE NOT EXISTS (SELECT FROM direct a WHERE a.kind=c.kind AND a.version_id=c.version_id)
 )
 SELECT c.kind,c.version_id,c.entity_id,
        CASE WHEN count(*) OVER (PARTITION BY c.kind,c.entity_id)>1 THEN 'ambiguous' ELSE c.state END
   FROM chosen c
$$;
