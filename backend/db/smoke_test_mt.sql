-- Run: docker exec -i qres-postgres psql -v ON_ERROR_STOP=1 -U qres -d qres_db < backend/db/smoke_test_mt.sql
-- Multi-tenant 5-layer isolation + workflow smoke test (rolls back cleanly)
BEGIN;

-- 1) Signup 2 separate workspaces as app_user (no tenant context yet)
SET LOCAL ROLE app_user;
DO $$ DECLARE r1 record; r2 record; v_uid bigint; BEGIN
  SELECT * INTO r1 FROM signup_workspace('Acme Corp', 'acme-corp', 'Alice Admin', 'alice@acme.com', 'hash1', '\x010203'::bytea);
  SELECT * INTO r2 FROM signup_workspace('Beta Fin', 'beta-fin', 'Bob Admin', 'bob@beta.com', 'hash2', '\x040506'::bytea);
  ASSERT r1.out_org_id <> r2.out_org_id, 'org ids must differ';

  v_uid := verify_email('\x010203'::bytea);
  ASSERT v_uid = r1.out_user_id, 'email verification failed';
  ASSERT verify_email('\x010203'::bytea) IS NULL, 'token reuse should fail';

  -- Fail-closed check: without app.current_org_id, app_user sees 0 rows
  ASSERT (SELECT count(*) FROM departments) = 0, 'fail-closed RLS broken';
  ASSERT (SELECT count(*) FROM users) = 0, 'users fail-closed RLS broken';

  -- L5 column-level check: app_user cannot read password_hash
  BEGIN
    PERFORM password_hash FROM users LIMIT 1;
    RAISE EXCEPTION 'app_user should not read password_hash';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;

-- 2) Set Org 1 context -> create Delivery & Payment employees, verify Org 2 isolation
DO $$ DECLARE v_org1 bigint; v_org2 bigint; v_admin1 bigint; v_dept_del int; v_rohit bigint; v_mb bigint;
BEGIN
  SELECT out_org_id, out_user_id INTO v_org1, v_admin1 FROM auth_lookup_user('alice@acme.com');
  SELECT out_org_id INTO v_org2 FROM auth_lookup_user('bob@beta.com');

  PERFORM set_config('app.current_org_id', v_org1::text, true);
  ASSERT (SELECT count(*) FROM departments) = 5, 'org1 should see 5 seeded depts';
  ASSERT (SELECT count(*) FROM users) = 1, 'org1 should see only its own admin';

  SELECT id INTO v_dept_del FROM departments WHERE name = 'Delivery';
  v_rohit := create_employee(v_admin1, 'Rohit', 'rohit@acme.com', 'h', 'Exec', v_dept_del);
  v_mb := add_mailbox(v_admin1, 'support@acme.com', 'imap.gmail.com', 993, 'support@acme.com', '\xdeadbeef'::bytea);

  -- Dashboard views readable by app_user
  ASSERT (SELECT total FROM v_manager_summary) = 0, 'summary view failed';
  ASSERT (SELECT count(*) FROM v_employee_load) = 1, 'employee load view failed';

  -- Last admin protection (TK011)
  BEGIN
    UPDATE users SET is_active = FALSE WHERE id = v_admin1;
    RAISE EXCEPTION 'last admin should not be removable';
  EXCEPTION WHEN SQLSTATE 'TK011' THEN NULL; END;

  -- Switch to Org 2 -> must see 0 of Org 1 employees/mailboxes
  PERFORM set_config('app.current_org_id', v_org2::text, true);
  ASSERT (SELECT count(*) FROM users) = 1, 'org2 saw org1 users';
  ASSERT (SELECT count(*) FROM mailboxes) = 0, 'org2 saw org1 mailbox';
END $$;

-- 3) Switch to worker_user -> claim mailbox, ingest email, release mailbox
RESET ROLE;
SET LOCAL ROLE worker_user;
DO $$ DECLARE mb record; v_dept_del int; res record; BEGIN
  SELECT * INTO mb FROM claim_mailbox('worker-1');
  ASSERT mb.out_email = 'support@acme.com', 'mailbox claim failed';

  PERFORM set_config('app.current_org_id', mb.out_org_id::text, true);
  SELECT id INTO v_dept_del FROM departments WHERE name = 'Delivery';
  SELECT * INTO res FROM ingest_email(
    mb.out_mailbox_id, 'msg-101', NULL, 'rahul@gmail.com', 'Rahul',
    'Order not delivered', '<p>Order 4521 late</p>', 'order 4521 late',
    now(), v_dept_del, 0.94, NULL, NULL
  );
  ASSERT res.out_outcome = 'created', 'ingest_email failed';
  ASSERT release_mailbox(mb.out_mailbox_id, 'worker-1', true, 1, 100), 'release_mailbox failed';
END $$;

-- 4) Verify Org 1 sees ticket & Org 2 sees 0 tickets
RESET ROLE;
SET LOCAL ROLE app_user;
DO $$ DECLARE v_org1 bigint; v_org2 bigint; BEGIN
  SELECT out_org_id INTO v_org1 FROM auth_lookup_user('alice@acme.com');
  SELECT out_org_id INTO v_org2 FROM auth_lookup_user('bob@beta.com');

  PERFORM set_config('app.current_org_id', v_org1::text, true);
  ASSERT (SELECT total FROM v_manager_summary) = 1, 'org1 should have 1 ticket';
  ASSERT (SELECT count(*) FROM v_master_feed) = 1, 'org1 master feed should have 1 row';

  PERFORM set_config('app.current_org_id', v_org2::text, true);
  ASSERT (SELECT total FROM v_manager_summary) = 0, 'org2 leaked org1 ticket';
END $$;

ROLLBACK;
SELECT 'MULTI-TENANT SMOKE TEST PASSED' AS result;
