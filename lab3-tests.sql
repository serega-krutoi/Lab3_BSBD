\set ON_ERROR_STOP on
BEGIN;
DO $check$
BEGIN
    IF to_regclass('ref.segment_login') IS NULL OR to_regclass('audit.row_change_log') IS NOT NULL THEN
        RAISE EXCEPTION 'This test suite expects the database state after Lab 3';
    END IF;
END;
$check$;

SAVEPOINT lab3_access_tests;

CREATE SCHEMA lab3_checks;
GRANT USAGE ON SCHEMA lab3_checks TO app_reader, app_writer, dml_admin, auditor, app_owner;

CREATE FUNCTION lab3_checks.ok(condition boolean, test_case text)
RETURNS void
LANGUAGE plpgsql
AS $test$
BEGIN
    IF condition IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'FAILED %', test_case;
    END IF;
    RAISE NOTICE 'PASS %', test_case;
END;
$test$;

CREATE FUNCTION lab3_checks.expect_error(operation text, expected_state text, test_case text)
RETURNS void
LANGUAGE plpgsql
AS $test$
BEGIN
    BEGIN
        EXECUTE operation;
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> expected_state THEN
            RAISE;
        END IF;
        RAISE NOTICE 'PASS % (SQLSTATE %)', test_case, SQLSTATE;
        RETURN;
    END;
    RAISE EXCEPTION 'FAILED %: expected SQLSTATE %', test_case, expected_state;
END;
$test$;

GRANT EXECUTE ON FUNCTION lab3_checks.ok(boolean, text),
    lab3_checks.expect_error(text, text, text)
    TO app_reader, app_writer, dml_admin, auditor, app_owner;

CREATE ROLE lab3_test_dml_login NOLOGIN;
GRANT dml_admin TO lab3_test_dml_login;
INSERT INTO ref.segment_login (login_role, segment_id) VALUES ('lab3_test_dml_login', 2);

SELECT set_config('lab3.branch_1_doc', (
           SELECT document_id::text FROM app.documents
           WHERE segment_id = 1 AND lifecycle_status = 'ACTIVE' ORDER BY document_id LIMIT 1
       ), true),
       set_config('lab3.branch_2_doc', (
           SELECT document_id::text FROM app.documents
           WHERE segment_id = 2 AND lifecycle_status = 'ACTIVE' ORDER BY document_id LIMIT 1
       ), true),
       set_config('lab3.branch_1_subject', (
           SELECT subject_id::text FROM app.data_subjects
           WHERE segment_id = 1 ORDER BY subject_id LIMIT 1
       ), true),
       set_config('lab3.active_in_branch_1', (
           SELECT count(*)::text FROM app.documents WHERE segment_id = 1 AND lifecycle_status = 'ACTIVE'
       ), true),
       set_config('lab3.documents_total', (SELECT count(*)::text FROM app.documents), true),
       set_config('lab3.app_rows_total', (
           SELECT sum(n)::text
           FROM (VALUES
               ((SELECT count(*) FROM app.archive_manifests)),
               ((SELECT count(*) FROM app.archived_records)),
               ((SELECT count(*) FROM app.crypto_keys_metadata)),
               ((SELECT count(*) FROM app.data_subjects)),
               ((SELECT count(*) FROM app.document_payloads)),
               ((SELECT count(*) FROM app.documents))
           ) AS counts(n)
       ), true);

SET SESSION AUTHORIZATION usr_reader;
SET ROLE app_reader;

SELECT lab3_checks.ok(
    app.current_segment_id() = 1 AND
    EXISTS (SELECT FROM app.documents WHERE document_id = current_setting('lab3.branch_1_doc')::uuid) AND
    (SELECT count(*) FROM app.documents) = current_setting('lab3.active_in_branch_1')::bigint,
    '01 reader sees its own active documents using the login mapping'
);
SELECT lab3_checks.ok(
    NOT EXISTS (SELECT FROM app.documents WHERE document_id = current_setting('lab3.branch_2_doc')::uuid) AND
    NOT EXISTS (SELECT FROM app.documents WHERE segment_id <> 1 OR lifecycle_status <> 'ACTIVE') AND
    NOT EXISTS (SELECT FROM app.data_subjects WHERE segment_id <> 1) AND
    NOT EXISTS (SELECT FROM app.crypto_keys_metadata WHERE segment_id <> 1) AND
    NOT EXISTS (SELECT FROM app.archive_manifests WHERE segment_id <> 1) AND
    NOT EXISTS (SELECT FROM app.archived_records WHERE segment_id <> 1),
    '02 reader cannot see another branch; its existing ACTIVE filter still applies'
);
SELECT lab3_checks.expect_error('SELECT document_id FROM app.document_payloads', '42501',
    '03 reader retains its existing restriction on payloads');
SELECT lab3_checks.expect_error('SELECT login_role FROM ref.segment_login', '42501',
    '04 segment assignments are private');

SELECT app.set_session_ctx(1, session_user::text);
SELECT lab3_checks.ok(
    current_setting('app.segment_id') = '1' AND current_setting('app.actor_id') = 'usr_reader',
    '05 valid context sets branch and actor'
);
SELECT lab3_checks.expect_error('SELECT app.set_session_ctx(2, session_user::text)', '42501',
    '06 function rejects a branch outside the login assignment');
SELECT lab3_checks.expect_error('SELECT app.set_session_ctx(1, ''usr_writer'')', '42501',
    '07 function rejects a different actor');

SAVEPOINT lab3_context_lifetime;
SELECT set_config('app.segment_id', '2', true);
SELECT set_config('app.actor_id', 'usr_writer', true);
SELECT lab3_checks.ok(
    app.current_segment_id() IS NULL AND NOT EXISTS (SELECT FROM app.documents),
    '08 custom settings without the matching role assignment grant no access'
);
ROLLBACK TO SAVEPOINT lab3_context_lifetime;
SELECT lab3_checks.ok(
    current_setting('app.segment_id') = '1' AND current_setting('app.actor_id') = 'usr_reader'
    AND app.current_segment_id() = 1,
    '09 transaction-local changes reset when rolled back'
);

RESET SESSION AUTHORIZATION;
SELECT set_config('app.segment_id', '', true), set_config('app.actor_id', '', true);
SET SESSION AUTHORIZATION usr_writer;
SET ROLE app_writer;

SELECT lab3_checks.ok(
    app.current_segment_id() = 2 AND
    EXISTS (SELECT FROM app.documents WHERE document_id = current_setting('lab3.branch_2_doc')::uuid) AND
    EXISTS (SELECT FROM app.documents WHERE lifecycle_status <> 'ACTIVE') AND
    NOT EXISTS (SELECT FROM app.documents WHERE segment_id <> 2),
    '10 writer can read any lifecycle status in its own branch'
);

WITH inserted AS (
    INSERT INTO app.documents (subject_id, policy_code, title, lifecycle_status, retention_deadline)
    VALUES (
        (SELECT subject_id FROM app.data_subjects ORDER BY subject_id LIMIT 1),
        (SELECT policy_code FROM ref.retention_policies ORDER BY policy_code LIMIT 1),
        'Lab 3 transactional test', 'ACTIVE', now() + interval '30 days'
    )
    RETURNING document_id, segment_id
)
SELECT lab3_checks.ok(
    inserted.segment_id = 2 AND set_config('lab3.test_doc', inserted.document_id::text, true) IS NOT NULL,
    '11 valid insert defaults to the current branch'
) FROM inserted;

SELECT lab3_checks.expect_error(
    format(
        'INSERT INTO app.documents (subject_id, policy_code, title, lifecycle_status, retention_deadline, segment_id)
         VALUES (%L, (SELECT policy_code FROM ref.retention_policies ORDER BY policy_code LIMIT 1),
         ''Wrong branch'', ''ACTIVE'', now() + interval ''30 days'', 1)',
        current_setting('lab3.branch_1_subject')
    ), '42501', '12 RLS rejects inserting directly into a foreign branch'
);
SELECT lab3_checks.expect_error(
    format(
        'INSERT INTO app.documents (subject_id, policy_code, title, lifecycle_status, retention_deadline, segment_id)
         VALUES (%L, (SELECT policy_code FROM ref.retention_policies ORDER BY policy_code LIMIT 1),
         ''Foreign subject'', ''ACTIVE'', now() + interval ''30 days'', 2)',
        current_setting('lab3.branch_1_subject')
    ), '23503', '13 a composite foreign key blocks a cross-branch subject link'
);

WITH changed AS (
    UPDATE app.documents SET lifecycle_status = 'PENDING_ARCHIVE'
    WHERE document_id = current_setting('lab3.test_doc')::uuid
    RETURNING lifecycle_status
)
SELECT lab3_checks.ok(
    (SELECT array_agg(lifecycle_status::text) FROM changed) = ARRAY['PENDING_ARCHIVE'],
    '14 writer may update its own document'
);
SELECT lab3_checks.expect_error(
    format('UPDATE app.documents SET segment_id = 1, subject_id = %L WHERE document_id = %L',
           current_setting('lab3.branch_1_subject'), current_setting('lab3.test_doc')),
    '42501', '15 WITH CHECK rejects moving a document to another branch'
);
WITH changed AS (
    UPDATE app.documents SET lifecycle_status = 'PENDING_ARCHIVE'
    WHERE document_id = current_setting('lab3.branch_1_doc')::uuid
    RETURNING document_id
)
SELECT lab3_checks.ok(NOT EXISTS (SELECT FROM changed),
    '16 UPDATE USING hides existing rows in the other branch');
SELECT lab3_checks.expect_error(
    format('DELETE FROM app.documents WHERE document_id = %L', current_setting('lab3.test_doc')),
    '42501', '17 app_writer retains its existing restriction on DELETE'
);

RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION lab3_test_dml_login;
SET ROLE dml_admin;

WITH removed AS (
    DELETE FROM app.documents WHERE document_id = current_setting('lab3.branch_1_doc')::uuid
    RETURNING document_id
)
SELECT lab3_checks.ok(NOT EXISTS (SELECT FROM removed), '18 DELETE cannot touch a foreign row');

WITH removed AS (
    DELETE FROM app.documents WHERE document_id = current_setting('lab3.test_doc')::uuid
    RETURNING document_id
)
SELECT lab3_checks.ok((SELECT count(*) FROM removed) = 1, '19 DELETE works in the assigned branch');

RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION usr_auditor;
SET ROLE auditor;

SELECT lab3_checks.ok(
    (SELECT count(*) FROM app.documents) = current_setting('lab3.documents_total')::bigint AND
    (SELECT count(DISTINCT segment_id) FROM app.documents) = 2 AND
    (
        SELECT sum(n)
        FROM (VALUES
            ((SELECT count(*) FROM app.archive_manifests)),
            ((SELECT count(*) FROM app.archived_records)),
            ((SELECT count(*) FROM app.crypto_keys_metadata)),
            ((SELECT count(*) FROM app.data_subjects)),
            ((SELECT count(*) FROM app.document_payloads)),
            ((SELECT count(*) FROM app.documents))
        ) AS counts(n)
    ) = current_setting('lab3.app_rows_total')::bigint,
    '20 auditor reads all original rows in both branches of all six tables'
);
SELECT lab3_checks.ok(
    (SELECT NOT rolsuper AND NOT rolbypassrls FROM pg_roles WHERE rolname = current_user),
    '21 auditor has neither SUPERUSER nor BYPASSRLS'
);
SELECT lab3_checks.expect_error(
    format('UPDATE app.documents SET lifecycle_status = ''ACTIVE'' WHERE document_id = %L',
           current_setting('lab3.branch_2_doc')),
    '42501', '22 auditor is read-only'
);

RESET SESSION AUTHORIZATION;
SET ROLE app_owner;
SELECT lab3_checks.ok(NOT EXISTS (SELECT FROM app.documents),
    '23 FORCE RLS applies to the table owner');
RESET ROLE;

ROLLBACK TO SAVEPOINT lab3_access_tests;
RELEASE SAVEPOINT lab3_access_tests;
ROLLBACK;
