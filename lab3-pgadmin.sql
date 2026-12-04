-- ЛР №3. Запросы для рисунков 1–13.
-- Рисунки 1–3 предлагаются для начала отчёта. Рисунки 4–13
-- соответствуют подписям в текущей версии Word.
--
-- Откройте в pgAdmin базу dlm_lab3 под PostgreSQL-ролью postgres.
-- В Query Tool выделите один блок и нажмите F5 (Execute script).
-- В блоке с BEGIN эту транзакцию оставьте открытой до снимка.
-- ROLLBACK выделите и выполните отдельно после снимка или ошибки.
-- На снимке оставьте редактор и указанную вкладку с результатами.
--
-- Проверка подключения. Ожидается dlm_lab3, postgres.
SELECT current_database() AS database_name, session_user AS login_name;

-- Рисунок 1. Структура справочника филиалов ref.segment.
-- Data Output. Ожидаются segment_id, segment_code, segment_name.
SELECT column_name, data_type, is_nullable
FROM information_schema.columns
WHERE table_schema = 'ref' AND table_name = 'segment'
ORDER BY ordinal_position;

-- Рисунок 2. Справочник филиалов и распределение документов.
-- Data Output. Ожидается BRANCH_1 = 1200, BRANCH_2 = 10.
SELECT s.segment_id, s.segment_code, count(d.document_id) AS documents
FROM ref.segment AS s
LEFT JOIN app.documents AS d USING (segment_id)
GROUP BY s.segment_id, s.segment_code
ORDER BY s.segment_id;

-- Рисунок 3. Составные индексы и режим RLS в таблицах app.
-- Data Output. Ожидается 10 индексов, rls и force_rls равны true.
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

-- Рисунок 4. Успешная установка контекста.
-- Для снимка выполнить от BEGIN до второго SELECT. Снять Data Output:
-- usr_writer, app_writer, 2, usr_writer, 2.
BEGIN;
SET LOCAL SESSION AUTHORIZATION usr_writer;
SET LOCAL ROLE app_writer;
SELECT app.set_session_ctx(2, session_user::text);
SELECT session_user AS login_name, current_user AS active_role,
       current_setting('app.segment_id') AS ctx_segment,
       current_setting('app.actor_id') AS ctx_actor,
       app.current_segment_id() AS effective_segment;
ROLLBACK;
-- Дополнительная проверка: повторить вызов в транзакции с обычными SET,
-- завершить COMMIT, затем проверить NULLIF(current_setting('app.segment_id',
-- true), '') IS NULL и app.current_segment_id() = 2. В конце сбросить роль
-- командой RESET SESSION AUTHORIZATION. Основной снимок показывает
-- действующий контекст внутри транзакции.

-- Рисунок 5. Отказ при попытке выбрать чужой филиал.
-- Выполнить от BEGIN до SELECT. Снять Messages: SQLSTATE 42501.
BEGIN;
SET LOCAL SESSION AUTHORIZATION usr_writer;
SET LOCAL ROLE app_writer;
SELECT app.set_session_ctx(1, session_user::text);
ROLLBACK;
-- Для дополнительного кейса повторить блок, заменив 1 на 999.
-- Для проверки actor_id повторить с аргументами (2, 'usr_reader').

-- Рисунок 6. Чтение своих и чужих строк и резервное сопоставление.
-- Выполнить от BEGIN до SELECT. Снять Data Output: филиал 1 — 600,
-- филиал 2 — 0. Контекст вручную в этом блоке не устанавливается.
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

-- Рисунок 7. Корректная вставка в свой филиал.
-- Выполнить от BEGIN до RETURNING. Снять Data Output: 2, ACTIVE.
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

-- Рисунок 8. Отказ при вставке в чужой филиал.
-- Выполнить от BEGIN до INSERT включительно. Снять Messages: SQLSTATE 42501.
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

-- Рисунок 9. UPDATE в своём и чужом филиале.
-- Выполнить от BEGIN до итогового SELECT. Снять Data Output:
-- changed_in_own_branch = 1, changed_in_other_branch = 0.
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

-- Рисунок 10. Попытка перенести свою строку в чужой филиал.
-- Выполнить от BEGIN до UPDATE включительно. Снять Messages: SQLSTATE 42501.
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

-- Рисунок 11. DELETE под dml_admin.
-- Сначала выполнить подготовку от BEGIN до SET LOCAL ROLE dml_admin.
-- Затем выделить только следующий WITH ... SELECT, чтобы он был виден
-- в редакторе и на снимке. Снять Data Output: deleted_in_other_branch = 0,
-- deleted_in_own_branch = 1. ROLLBACK уберёт также тестовую роль и привязку.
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

-- Рисунок 12. Чтение всех филиалов под auditor.
-- Выполнить от BEGIN до SELECT. Снять Data Output: 1200 и 10,
-- auditor_is_superuser = false и auditor_can_bypass_rls = false.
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

-- Рисунок 13. Отказ в изменении данных под auditor.
-- Выполнить от BEGIN до UPDATE включительно. Снять Messages: отказ
-- в доступе к таблице documents, SQLSTATE 42501.
BEGIN;
SET LOCAL SESSION AUTHORIZATION usr_auditor;
SET LOCAL ROLE auditor;
UPDATE app.documents SET lifecycle_status = 'ACTIVE' WHERE segment_id = 2;
ROLLBACK;

-- Дополнительный снимок по примеру Чубреич. Владелец и режим функции.
-- Data Output. Ожидается set_session_ctx, app_owner, true.
SELECT p.proname AS function_name,
       pg_get_userbyid(p.proowner) AS owner,
       p.prosecdef AS security_definer
FROM pg_proc AS p
WHERE p.oid = 'app.set_session_ctx(integer,text)'::regprocedure;

-- Для короткого листинга в разделе о политиках.
SELECT policyname, cmd, roles, qual, with_check
FROM pg_policies
WHERE schemaname = 'app' AND tablename = 'documents'
ORDER BY cmd, policyname;
