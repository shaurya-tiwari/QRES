-- Run: psql -v ON_ERROR_STOP=1 -U qres -d qres_db -f backend/db/smoke_test.sql
-- Har ASSERT fail hua to script ruk jati hai. Sab pass = "SMOKE TEST PASSED".
BEGIN;

INSERT INTO users (name, email, password_hash, role) VALUES ('Admin', 'admin@x.com', 'h', 'admin');
INSERT INTO users (name, email, password_hash, role, post, department_id, availability)
SELECT v.n, lower(v.n) || '@x.com', 'h', 'employee', 'Support', d.id, v.st::availability_state
  FROM (VALUES ('Rohit','offline'), ('Neha','online'), ('Amit','online')) v(n, st)
  CROSS JOIN (SELECT id FROM departments WHERE name = 'Delivery') d;
INSERT INTO users (name, email, password_hash, role, post, department_id)
SELECT 'Pay1', 'pay1@x.com', 'h', 'employee', 'Support', id FROM departments WHERE name = 'Payment';

CREATE TEMP TABLE _r (n int, ticket bigint, outcome text);
CREATE FUNCTION pg_temp.mail(p_id text, p_from text, p_subj text, p_body text, p_dept text,
                             p_vec float DEFAULT NULL, p_reply text DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE r record; v vector;
BEGIN
  IF p_vec IS NOT NULL THEN
    v := ('[' || array_to_string(array_fill(p_vec, ARRAY[383]) || ARRAY[0.01::float], ',') || ']')::vector;
  END IF;
  SELECT * INTO r FROM ingest_email(p_id, p_reply, p_from::citext, NULL::text, p_subj, p_body, lower(p_body), now(),
        (SELECT id FROM departments WHERE name = p_dept), 0.9::real, NULL::int, v);
  INSERT INTO _r VALUES ((SELECT count(*) + 1 FROM _r), r.out_ticket_id, r.out_outcome);
  RETURN r.out_ticket_id;
END $$;

-- 1) 9 alag customers, Delivery -> 3/3/3 barabar (offline Rohit ko bhi kaam milta hai)
DO $$ DECLARE i int; BEGIN
  FOR i IN 1..9 LOOP PERFORM pg_temp.mail('m' || i, 'c' || i || '@y.com', 'Order ' || i, 'my order is late', 'Delivery'); END LOOP;
  ASSERT (SELECT max(pending) - min(pending) FROM v_employee_load WHERE department_id = (SELECT id FROM departments WHERE name='Delivery')) = 0,
         'load not balanced';
END $$;

-- 2) Duplicate message_id, repeat customer, reply-thread
DO $$ DECLARE t1 bigint; t2 bigint; BEGIN
  t1 := pg_temp.mail('m1', 'c1@y.com', 'Order 1', 'dup', 'Delivery');
  ASSERT (SELECT outcome FROM _r ORDER BY n DESC LIMIT 1) = 'duplicate', 'dup not detected';
  t2 := pg_temp.mail('m1b', 'c1@y.com', 'Re: Order 1', 'still waiting', 'Delivery');
  ASSERT (SELECT outcome FROM _r ORDER BY n DESC LIMIT 1) = 'appended' AND t1 = t2, 'repeat customer not appended';
  ASSERT (SELECT count(*) FROM ticket_messages WHERE ticket_id = t1) = 2, 'message count';
END $$;

-- 3) Priority rules (word-boundary, severe wins)
DO $$ BEGIN
  ASSERT get_priority('my account was HACKED today', (SELECT id FROM departments WHERE name='UI')) = 'P0';
  ASSERT get_priority('button colour wrong', (SELECT id FROM departments WHERE name='UI')) = 'P3';
  ASSERT get_priority('payment failed and refund pending', (SELECT id FROM departments WHERE name='Payment')) = 'P1';
END $$;

-- 4) Offline employee = orange card, unattended list
DO $$ BEGIN
  ASSERT (SELECT card_state FROM v_employee_load WHERE name = 'Rohit') = 'orange', 'orange state';
  ASSERT (SELECT count(*) FROM v_unattended_tickets) = 3, 'unattended count';
END $$;

-- 5) Status flow + bad transitions + stale version reassign
DO $$ DECLARE t bigint; neha bigint; amit bigint; v int; BEGIN
  SELECT id INTO neha FROM users WHERE name = 'Neha';  SELECT id INTO amit FROM users WHERE name = 'Amit';
  SELECT id, version INTO t, v FROM tickets WHERE assigned_to = neha ORDER BY id LIMIT 1;
  PERFORM set_ticket_status(t, 'in_progress', neha);
  PERFORM set_ticket_status(t, 'solved', neha);
  BEGIN PERFORM set_ticket_status(t, 'in_progress', neha); RAISE EXCEPTION 'should fail';
  EXCEPTION WHEN SQLSTATE 'TK005' THEN NULL; END;
  SELECT id, version INTO t, v FROM tickets WHERE assigned_to = neha AND status = 'assigned' ORDER BY id LIMIT 1;
  BEGIN PERFORM set_ticket_status(t, 'solved', amit); RAISE EXCEPTION 'should fail';
  EXCEPTION WHEN SQLSTATE 'TK004' THEN NULL; END;
  PERFORM assign_ticket(t, amit, (SELECT id FROM users WHERE role='admin'), 'manager_reassign', v);
  BEGIN PERFORM assign_ticket(t, neha, NULL, 'manager_reassign', v); RAISE EXCEPTION 'should fail';
  EXCEPTION WHEN SQLSTATE 'TK001' THEN NULL; END;
  BEGIN UPDATE tickets SET status = 'assigned', assigned_to = NULL WHERE id = t; RAISE EXCEPTION 'should fail';
  EXCEPTION WHEN check_violation THEN NULL; END;
END $$;

-- 6) Department transfer -> feedback row + naye dept ka employee
DO $$ DECLARE t bigint; neha bigint; BEGIN
  SELECT id INTO neha FROM users WHERE name = 'Neha';
  SELECT id INTO t FROM tickets WHERE assigned_to = neha AND status = 'assigned' ORDER BY id LIMIT 1;
  PERFORM transfer_department(t, (SELECT id FROM departments WHERE name = 'Payment'), neha);
  ASSERT (SELECT count(*) FROM department_corrections WHERE ticket_id = t) = 1, 'no feedback row';
  ASSERT (SELECT u.name FROM tickets x JOIN users u ON u.id = x.assigned_to WHERE x.id = t) = 'Pay1', 'not routed to Pay1';
END $$;

-- 7) Outage: 12 similar mails -> 1 incident, tickets grouped
DO $$ DECLARE i int; t bigint; inc bigint; BEGIN
  FOR i IN 1..12 LOOP
    t := pg_temp.mail('u' || i, 'upi' || i || '@y.com', 'UPI payment failed', 'upi payment failed money deducted', 'Payment', 0.5);
    inc := detect_outage(t);
  END LOOP;
  ASSERT (SELECT count(*) FROM incidents) = 1, 'expected exactly 1 incident';
  ASSERT (SELECT ticket_count FROM v_incident_summary) >= 10, 'incident ticket_count';
  ASSERT (SELECT count(*) FROM tickets WHERE status = 'grouped') >= 10, 'grouped';
  PERFORM resolve_incident((SELECT id FROM incidents), (SELECT id FROM users WHERE role='admin'));
  ASSERT (SELECT count(*) FROM tickets WHERE status = 'grouped') = 0, 'child tickets not closed';
END $$;

-- 8) Employee deactivate -> pending tickets baante; koi nahi bacha to unassigned
DO $$ DECLARE n int; BEGIN
  n := deactivate_user((SELECT id FROM users WHERE name = 'Rohit'), (SELECT id FROM users WHERE role='admin'));
  ASSERT n > 0 AND (SELECT count(*) FROM tickets WHERE assigned_to = (SELECT id FROM users WHERE name='Rohit')
                      AND status IN ('assigned','in_progress')) = 0, 'rohit still has work';
END $$;

-- 9) Audit tables append-only
DO $$ BEGIN
  BEGIN DELETE FROM ticket_events; RAISE EXCEPTION 'should fail'; EXCEPTION WHEN SQLSTATE 'TK009' THEN NULL; END;
END $$;

ROLLBACK;
SELECT 'SMOKE TEST PASSED' AS result;
