-- Lab 3 deployment for a separate, writable copy of the pre-Lab-3 DLM database.
-- Run as postgres with psql -X -v ON_ERROR_STOP=1 -d DATABASE -f lab3-deploy.sql.
-- Requires the schemas, tables and roles from Lab 1, plus the old documents
-- SELECT policy reader_active_docs_policy. Business rows are retained.
\set ON_ERROR_STOP on
BEGIN;
DO $base_check$
BEGIN
    IF to_regclass('app.documents') IS NULL OR to_regclass('ref.segment') IS NOT NULL THEN
        RAISE EXCEPTION 'Run this script on a working copy of the pre-Lab-3 DLM database';
    END IF;
END;
$base_check$;
SET LOCAL lock_timeout = '10s';

LOCK TABLE app.archive_manifests, app.archived_records, app.crypto_keys_metadata,
    app.data_subjects, app.document_payloads, app.documents IN ACCESS EXCLUSIVE MODE;

CREATE TEMP TABLE lab3_initial_counts ON COMMIT DROP AS
SELECT 'archive_manifests' AS table_name, count(*) AS row_count FROM app.archive_manifests
UNION ALL SELECT 'archived_records', count(*) FROM app.archived_records
UNION ALL SELECT 'crypto_keys_metadata', count(*) FROM app.crypto_keys_metadata
UNION ALL SELECT 'data_subjects', count(*) FROM app.data_subjects
UNION ALL SELECT 'document_payloads', count(*) FROM app.document_payloads
UNION ALL SELECT 'documents', count(*) FROM app.documents;

SET LOCAL ROLE app_owner;

CREATE TABLE ref.segment (
    segment_id integer PRIMARY KEY,
    segment_code text NOT NULL UNIQUE,
    segment_name text NOT NULL
);

INSERT INTO ref.segment (segment_id, segment_code, segment_name) VALUES
    (1, 'BRANCH_1', 'Branch 1'),
    (2, 'BRANCH_2', 'Branch 2');

CREATE TABLE ref.segment_login (
    login_role regrole PRIMARY KEY,
    segment_id integer NOT NULL REFERENCES ref.segment (segment_id)
);

INSERT INTO ref.segment_login (login_role, segment_id) VALUES
    ('usr_reader', 1),
    ('usr_writer', 2);

REVOKE ALL ON ref.segment_login FROM PUBLIC, app_reader, app_writer, dml_admin, auditor;
GRANT SELECT ON ref.segment TO app_reader, app_writer, dml_admin, auditor;
GRANT USAGE ON SCHEMA app, ref TO auditor;

CREATE FUNCTION app.current_segment_id()
RETURNS integer
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $function$
    SELECT assignment.segment_id
    FROM ref.segment_login AS assignment
    CROSS JOIN (
        SELECT NULLIF(current_setting('app.segment_id', true), '') AS segment_value,
               NULLIF(current_setting('app.actor_id', true), '') AS actor_value
    ) AS ctx
    WHERE assignment.login_role = session_user::regrole
      AND (
          (ctx.segment_value IS NULL AND ctx.actor_value IS NULL)
          OR (
              ctx.segment_value = assignment.segment_id::text
              AND ctx.actor_value = session_user::text
          )
      );
$function$;

CREATE FUNCTION app.set_session_ctx(p_segment_id integer, p_actor_id text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $function$
BEGIN
    IF p_actor_id IS DISTINCT FROM session_user::text OR NOT EXISTS (
        SELECT 1
        FROM ref.segment_login AS assignment
        WHERE assignment.login_role = session_user::regrole
          AND assignment.segment_id = p_segment_id
    ) THEN
        RAISE EXCEPTION 'Session context is not permitted for login %', session_user
            USING ERRCODE = '42501';
    END IF;

    PERFORM set_config('app.segment_id', p_segment_id::text, true);
    PERFORM set_config('app.actor_id', p_actor_id, true);
END;
$function$;

REVOKE ALL ON FUNCTION app.current_segment_id(), app.set_session_ctx(integer, text)
    FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.current_segment_id(), app.set_session_ctx(integer, text)
    TO app_reader, app_writer, dml_admin;

COMMENT ON TABLE ref.segment IS 'Branch-level isolation for DLM application records.';
COMMENT ON TABLE ref.segment_login IS 'Private mapping from authenticated database logins to branches.';
COMMENT ON FUNCTION app.current_segment_id() IS 'Resolve the login branch, and require any supplied transaction context to match it.';
COMMENT ON FUNCTION app.set_session_ctx(integer, text) IS 'Set transaction-local branch and actor after checking the authenticated login.';

RESET ROLE;

-- Keep every connected group of subjects, documents, keys and manifests together.
CREATE TEMP TABLE lab3_entities (
    kind text NOT NULL,
    entity_id uuid NOT NULL,
    group_id bigint NOT NULL,
    PRIMARY KEY (kind, entity_id)
) ON COMMIT DROP;

INSERT INTO lab3_entities
SELECT kind, entity_id, row_number() OVER (ORDER BY kind, entity_id)
FROM (
    SELECT 'subject' AS kind, subject_id AS entity_id FROM app.data_subjects
    UNION ALL SELECT 'document', document_id FROM app.documents
    UNION ALL SELECT 'key', key_id FROM app.crypto_keys_metadata
    UNION ALL SELECT 'manifest', manifest_id FROM app.archive_manifests
) AS entities;

CREATE INDEX ON lab3_entities (group_id);

CREATE TEMP TABLE lab3_groups (
    group_id bigint PRIMARY KEY,
    segment_id integer NOT NULL
) ON COMMIT DROP;

DO $backfill$
DECLARE
    link record;
    entity_group record;
    document_group bigint;
    related_group bigint;
    selected_segment integer;
    branch_documents bigint[] := ARRAY[0, 0];
    branch_entities bigint[] := ARRAY[0, 0];
BEGIN
    FOR link IN
        SELECT document_id, 'subject' AS related_kind, subject_id AS related_id
        FROM app.documents
        UNION ALL
        SELECT document_id, 'key', key_id FROM app.document_payloads
        UNION ALL
        SELECT document_id, 'manifest', manifest_id FROM app.archived_records
    LOOP
        SELECT group_id INTO STRICT document_group FROM lab3_entities
        WHERE kind = 'document' AND entity_id = link.document_id;
        SELECT group_id INTO STRICT related_group FROM lab3_entities
        WHERE kind = link.related_kind AND entity_id = link.related_id;

        IF document_group <> related_group THEN
            UPDATE lab3_entities
            SET group_id = least(document_group, related_group)
            WHERE group_id = greatest(document_group, related_group);
        END IF;
    END LOOP;

    FOR entity_group IN
        SELECT group_id, count(*) FILTER (WHERE kind = 'document') AS documents,
               count(*) AS entities
        FROM lab3_entities
        GROUP BY group_id
        ORDER BY documents DESC, entities DESC, group_id
    LOOP
        IF (branch_documents[1], branch_entities[1]) <=
           (branch_documents[2], branch_entities[2]) THEN
            selected_segment := 1;
        ELSE
            selected_segment := 2;
        END IF;

        INSERT INTO lab3_groups VALUES (entity_group.group_id, selected_segment);
        branch_documents[selected_segment] :=
            branch_documents[selected_segment] + entity_group.documents;
        branch_entities[selected_segment] :=
            branch_entities[selected_segment] + entity_group.entities;
    END LOOP;
END;
$backfill$;

DO $tables$
DECLARE
    table_name text;
BEGIN
    FOREACH table_name IN ARRAY ARRAY[
        'archive_manifests', 'archived_records', 'crypto_keys_metadata',
        'data_subjects', 'document_payloads', 'documents'
    ] LOOP
        EXECUTE format('ALTER TABLE app.%I ADD COLUMN segment_id integer', table_name);
    END LOOP;
END;
$tables$;

UPDATE app.data_subjects AS item SET segment_id = groups.segment_id
FROM lab3_entities AS entity JOIN lab3_groups AS groups USING (group_id)
WHERE entity.kind = 'subject' AND entity.entity_id = item.subject_id;

UPDATE app.documents AS item SET segment_id = groups.segment_id
FROM lab3_entities AS entity JOIN lab3_groups AS groups USING (group_id)
WHERE entity.kind = 'document' AND entity.entity_id = item.document_id;

UPDATE app.crypto_keys_metadata AS item SET segment_id = groups.segment_id
FROM lab3_entities AS entity JOIN lab3_groups AS groups USING (group_id)
WHERE entity.kind = 'key' AND entity.entity_id = item.key_id;

UPDATE app.archive_manifests AS item SET segment_id = groups.segment_id
FROM lab3_entities AS entity JOIN lab3_groups AS groups USING (group_id)
WHERE entity.kind = 'manifest' AND entity.entity_id = item.manifest_id;

UPDATE app.document_payloads AS item SET segment_id = document.segment_id
FROM app.documents AS document WHERE document.document_id = item.document_id;

UPDATE app.archived_records AS item SET segment_id = document.segment_id
FROM app.documents AS document WHERE document.document_id = item.document_id;

DO $segment_constraints$
DECLARE
    table_name text;
BEGIN
    FOREACH table_name IN ARRAY ARRAY[
        'archive_manifests', 'archived_records', 'crypto_keys_metadata',
        'data_subjects', 'document_payloads', 'documents'
    ] LOOP
        EXECUTE format(
            'ALTER TABLE app.%I
                 ALTER COLUMN segment_id SET NOT NULL,
                 ALTER COLUMN segment_id SET DEFAULT app.current_segment_id(),
                 ADD CONSTRAINT %I FOREIGN KEY (segment_id) REFERENCES ref.segment (segment_id)',
            table_name, table_name || '_segment_id_fkey'
        );
    END LOOP;
END;
$segment_constraints$;

-- These unique indexes support the cross-table foreign keys and segment lookups.
ALTER TABLE app.data_subjects ADD UNIQUE (segment_id, subject_id);
ALTER TABLE app.documents ADD UNIQUE (segment_id, document_id);
ALTER TABLE app.crypto_keys_metadata ADD UNIQUE (segment_id, key_id);
ALTER TABLE app.archive_manifests ADD UNIQUE (segment_id, manifest_id);

ALTER TABLE app.documents
    DROP CONSTRAINT documents_subject_id_fkey,
    ADD CONSTRAINT documents_subject_id_fkey FOREIGN KEY (segment_id, subject_id)
        REFERENCES app.data_subjects (segment_id, subject_id) ON DELETE RESTRICT;

ALTER TABLE app.document_payloads
    DROP CONSTRAINT document_payloads_document_id_fkey,
    DROP CONSTRAINT document_payloads_key_id_fkey,
    ADD CONSTRAINT document_payloads_document_id_fkey FOREIGN KEY (segment_id, document_id)
        REFERENCES app.documents (segment_id, document_id) ON DELETE CASCADE,
    ADD CONSTRAINT document_payloads_key_id_fkey FOREIGN KEY (segment_id, key_id)
        REFERENCES app.crypto_keys_metadata (segment_id, key_id);

ALTER TABLE app.archived_records
    DROP CONSTRAINT archived_records_document_id_fkey,
    DROP CONSTRAINT archived_records_manifest_id_fkey,
    ADD CONSTRAINT archived_records_document_id_fkey FOREIGN KEY (segment_id, document_id)
        REFERENCES app.documents (segment_id, document_id) ON DELETE RESTRICT,
    ADD CONSTRAINT archived_records_manifest_id_fkey FOREIGN KEY (segment_id, manifest_id)
        REFERENCES app.archive_manifests (segment_id, manifest_id) ON DELETE CASCADE;

CREATE INDEX idx_documents_segment_lifecycle_status
    ON app.documents (segment_id, lifecycle_status);
CREATE INDEX idx_documents_segment_subject
    ON app.documents (segment_id, subject_id);
CREATE INDEX idx_document_payloads_segment_document
    ON app.document_payloads (segment_id, document_id);
CREATE INDEX idx_document_payloads_segment_key
    ON app.document_payloads (segment_id, key_id);
CREATE INDEX idx_archived_records_segment_manifest
    ON app.archived_records (segment_id, manifest_id);
CREATE INDEX idx_archived_records_segment_document
    ON app.archived_records (segment_id, document_id);

ALTER POLICY reader_active_docs_policy ON app.documents
    USING (segment_id = (SELECT app.current_segment_id()) AND lifecycle_status = 'ACTIVE');

DO $policies$
DECLARE
    table_name text;
    read_roles text;
BEGIN
    FOREACH table_name IN ARRAY ARRAY[
        'archive_manifests', 'archived_records', 'crypto_keys_metadata',
        'data_subjects', 'document_payloads', 'documents'
    ] LOOP
        read_roles := CASE WHEN table_name IN ('documents', 'document_payloads')
            THEN 'app_writer, dml_admin' ELSE 'app_reader, app_writer, dml_admin' END;

        EXECUTE format(
            'CREATE POLICY segment_select ON app.%I FOR SELECT TO %s
                USING (segment_id = (SELECT app.current_segment_id()))',
            table_name, read_roles
        );
        EXECUTE format(
            'CREATE POLICY segment_insert ON app.%I FOR INSERT TO app_writer, dml_admin
                WITH CHECK (segment_id = (SELECT app.current_segment_id()))',
            table_name
        );
        EXECUTE format(
            'CREATE POLICY segment_update ON app.%I FOR UPDATE TO app_writer, dml_admin
                USING (segment_id = (SELECT app.current_segment_id()))
                WITH CHECK (segment_id = (SELECT app.current_segment_id()))',
            table_name
        );
        EXECUTE format(
            'CREATE POLICY segment_delete ON app.%I FOR DELETE TO dml_admin
                USING (segment_id = (SELECT app.current_segment_id()))',
            table_name
        );
        EXECUTE format(
            'CREATE POLICY auditor_read_all ON app.%I FOR SELECT TO auditor
                USING (current_user = ''auditor'')',
            table_name
        );

        EXECUTE format('GRANT SELECT ON app.%I TO auditor', table_name);
        EXECUTE format('ALTER TABLE app.%I ENABLE ROW LEVEL SECURITY', table_name);
        EXECUTE format('ALTER TABLE app.%I FORCE ROW LEVEL SECURITY', table_name);
    END LOOP;
END;
$policies$;

DO $verify_rows$
DECLARE
    original record;
    current_count bigint;
BEGIN
    FOR original IN SELECT table_name, row_count FROM lab3_initial_counts LOOP
        EXECUTE format('SELECT count(*) FROM app.%I', original.table_name)
            INTO current_count;
        IF current_count <> original.row_count THEN
            RAISE EXCEPTION 'Row count changed in app.%', original.table_name;
        END IF;
    END LOOP;
END;
$verify_rows$;

COMMIT;
