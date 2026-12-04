-- Структура справочника филиалов ref.segment.
SELECT column_name, data_type, is_nullable
FROM information_schema.columns
WHERE table_schema = 'ref' AND table_name = 'segment'
ORDER BY ordinal_position;

-- Справочник филиалов и распределение документов.
SELECT s.segment_id, s.segment_code, count(d.document_id) AS documents
FROM ref.segment AS s
LEFT JOIN app.documents AS d USING (segment_id)
GROUP BY s.segment_id, s.segment_code
ORDER BY s.segment_id;

-- Составные индексы и режим RLS в таблицах app.
SELECT i.indrelid::regclass AS table_name,
       pg_get_indexdef(i.indexrelid, 1, true) AS first_column,
       pg_get_indexdef(i.indexrelid, 2, true) AS second_column,
       c.relrowsecurity AS rls, c.relforcerowsecurity AS force_rls
FROM pg_index AS i
JOIN pg_class AS c ON c.oid = i.indrelid
WHERE c.relnamespace = 'app'::regnamespace
  AND i.indnkeyatts >= 2
  AND pg_get_indexdef(i.indexrelid, 1, true) = 'segment_id'
ORDER BY 1, 3;

-- Успешная установка контекста.
BEGIN;
SET LOCAL SESSION AUTHORIZATION usr_writer;
SET LOCAL ROLE app_writer;
SELECT app.set_session_ctx(2, session_user::text);
SELECT session_user AS login_name, current_user AS active_role,
       current_setting('app.segment_id') AS ctx_segment,
       current_setting('app.actor_id') AS ctx_actor,
       app.current_segment_id() AS effective_segment;
ROLLBACK;

-- Отказ при попытке выбрать чужой филиал.
BEGIN;
SET LOCAL SESSION AUTHORIZATION usr_writer;
SET LOCAL ROLE app_writer;
SELECT app.set_session_ctx(1, session_user::text);
ROLLBACK;

-- Чтение своих и чужих строк и резервное сопоставление.
BEGIN;
SET LOCAL SESSION AUTHORIZATION usr_reader;
SET LOCAL ROLE app_reader;
WITH visible_documents AS (
    SELECT segment_id, count(*) AS visible_count
    FROM app.documents
    GROUP BY segment_id
)
SELECT s.segment_id, coalesce(v.visible_count, 0) AS visible_documents
FROM ref.segment AS s
LEFT JOIN visible_documents AS v USING (segment_id)
ORDER BY s.segment_id;
ROLLBACK;

-- Корректная вставка в свой филиал.
BEGIN;
SET LOCAL SESSION AUTHORIZATION usr_writer;
SET LOCAL ROLE app_writer;
INSERT INTO app.documents (subject_id, policy_code, title, lifecycle_status, retention_deadline)
VALUES (
    (SELECT subject_id FROM app.data_subjects ORDER BY subject_id LIMIT 1),
    (SELECT policy_code FROM ref.retention_policies ORDER BY policy_code LIMIT 1),
    'ЛР №3. Проверка вставки', 'ACTIVE', now() + interval '30 days'
)
RETURNING segment_id, lifecycle_status;
ROLLBACK;

-- Отказ при вставке в чужой филиал.
BEGIN;
SET LOCAL SESSION AUTHORIZATION usr_writer;
SET LOCAL ROLE app_writer;
INSERT INTO app.documents (subject_id, policy_code, title, lifecycle_status, retention_deadline, segment_id)
VALUES (
    (SELECT subject_id FROM app.data_subjects ORDER BY subject_id LIMIT 1),
    (SELECT policy_code FROM ref.retention_policies ORDER BY policy_code LIMIT 1),
    'ЛР №3. Проверка запрета', 'ACTIVE', now() + interval '30 days', 1
);
ROLLBACK;

-- UPDATE в своём и чужом филиале.
BEGIN;
SET LOCAL SESSION AUTHORIZATION usr_writer;
SET LOCAL ROLE app_writer;
WITH own_change AS (
    UPDATE app.documents
    SET lifecycle_status = 'PENDING_ARCHIVE'
    WHERE document_id = (
        SELECT document_id FROM app.documents
        WHERE segment_id = 2 AND lifecycle_status = 'ACTIVE'
        ORDER BY document_id LIMIT 1
    )
    RETURNING document_id
), foreign_change AS (
    UPDATE app.documents
    SET lifecycle_status = 'PENDING_ARCHIVE'
    WHERE segment_id = 1
    RETURNING document_id
)
SELECT (SELECT count(*) FROM own_change) AS changed_in_own_branch,
       (SELECT count(*) FROM foreign_change) AS changed_in_other_branch;
ROLLBACK;

-- Попытка перенести свою строку в чужой филиал.
BEGIN;
SET LOCAL SESSION AUTHORIZATION usr_writer;
SET LOCAL ROLE app_writer;
UPDATE app.documents SET segment_id = 1
WHERE document_id = (
    SELECT document_id FROM app.documents
    WHERE segment_id = 2 AND lifecycle_status = 'ACTIVE'
    ORDER BY document_id LIMIT 1
);
ROLLBACK;

-- DELETE под dml_admin.
BEGIN;
CREATE ROLE lab3_pgadmin_dml NOLOGIN;
GRANT dml_admin TO lab3_pgadmin_dml;
INSERT INTO ref.segment_login (login_role, segment_id)
VALUES ('lab3_pgadmin_dml', 2);
WITH fixture AS (
    INSERT INTO app.documents (subject_id, policy_code, title, lifecycle_status, retention_deadline, segment_id)
    VALUES (
        (SELECT subject_id FROM app.data_subjects WHERE segment_id = 2 ORDER BY subject_id LIMIT 1),
        (SELECT policy_code FROM ref.retention_policies ORDER BY policy_code LIMIT 1),
        'ЛР №3. Проверка удаления', 'ACTIVE', now() + interval '30 days', 2
    )
    RETURNING document_id
)
SELECT set_config('lab3.pgadmin_fixture', document_id::text, true) FROM fixture;
SET LOCAL SESSION AUTHORIZATION lab3_pgadmin_dml;
SET LOCAL ROLE dml_admin;
WITH foreign_delete AS (
    DELETE FROM app.documents WHERE segment_id = 1 RETURNING document_id
), own_delete AS (
    DELETE FROM app.documents
    WHERE document_id = current_setting('lab3.pgadmin_fixture')::uuid
    RETURNING document_id
)
SELECT (SELECT count(*) FROM foreign_delete) AS deleted_in_other_branch,
       (SELECT count(*) FROM own_delete) AS deleted_in_own_branch;
ROLLBACK;

-- Чтение всех филиалов под auditor.
BEGIN;
SET LOCAL SESSION AUTHORIZATION usr_auditor;
SET LOCAL ROLE auditor;
SELECT d.segment_id, count(*) AS visible_documents,
       r.rolsuper AS auditor_is_superuser, r.rolbypassrls AS auditor_can_bypass_rls
FROM app.documents AS d
JOIN pg_roles AS r ON r.rolname = current_user
GROUP BY d.segment_id, r.rolsuper, r.rolbypassrls
ORDER BY d.segment_id;
ROLLBACK;

-- Отказ в изменении данных под auditor.
BEGIN;
SET LOCAL SESSION AUTHORIZATION usr_auditor;
SET LOCAL ROLE auditor;
UPDATE app.documents SET lifecycle_status = 'ACTIVE' WHERE segment_id = 2;
ROLLBACK;
