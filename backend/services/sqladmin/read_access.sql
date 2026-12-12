BEGIN;
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'andromeda_sqladmin') THEN
        CREATE ROLE andromeda_sqladmin LOGIN;
    END IF;
END
$$;
ALTER ROLE andromeda_sqladmin LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD NULL;
ALTER ROLE andromeda_sqladmin SET default_transaction_read_only TO on;
GRANT CONNECT ON DATABASE academic_data_2026 TO andromeda_sqladmin;
GRANT USAGE ON SCHEMA academic_read TO andromeda_sqladmin;
GRANT SELECT ON
    academic_read.active_release, academic_read.educational_programs, academic_read.directions,
    academic_read.departments, academic_read.admission_campaigns, academic_read.program_offerings,
    academic_read.admission_statistics, academic_read.place_quota_assertions, academic_read.study_plans,
    academic_read.source_artifacts
TO andromeda_sqladmin;
COMMIT;
