-- Install in the isolated control database as its owner.
BEGIN;
CREATE SCHEMA pm_route;
REVOKE ALL ON SCHEMA pm_route FROM PUBLIC;

CREATE TABLE pm_route.ledgers (
    ledger_id uuid PRIMARY KEY,
    accepts_new_sessions boolean NOT NULL DEFAULT false
);

CREATE TABLE pm_route.sessions (
    session_id uuid PRIMARY KEY,
    owner_id uuid NOT NULL,
    ledger_id uuid NOT NULL REFERENCES pm_route.ledgers
);

CREATE FUNCTION pm_route.reject_session_change() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
BEGIN
    RAISE EXCEPTION 'Polymarket ledger assignment is immutable' USING ERRCODE = '55000';
END
$$;
CREATE TRIGGER immutable_sessions
BEFORE UPDATE OR DELETE OR TRUNCATE ON pm_route.sessions
FOR EACH STATEMENT EXECUTE FUNCTION pm_route.reject_session_change();

-- Called by the trusted provisioning process with the owner from C06.
-- A retry keeps the original route, including after a ledger stops accepting new work.
CREATE FUNCTION pm_route.assign(p_session uuid, p_owner uuid, p_ledger uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE assigned pm_route.sessions%ROWTYPE;
BEGIN
    IF p_session IS NULL OR p_owner IS NULL OR p_ledger IS NULL THEN
        RAISE EXCEPTION 'Incomplete Polymarket ledger assignment' USING ERRCODE = '22004';
    END IF;
    SELECT * INTO assigned FROM pm_route.sessions WHERE session_id = p_session;
    IF NOT FOUND THEN
        PERFORM FROM pm_route.ledgers
        WHERE ledger_id = p_ledger AND accepts_new_sessions FOR SHARE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Polymarket ledger is unavailable for new sessions' USING ERRCODE = '55000';
        END IF;
        INSERT INTO pm_route.sessions VALUES (p_session, p_owner, p_ledger)
        ON CONFLICT (session_id) DO NOTHING;
        SELECT * INTO STRICT assigned FROM pm_route.sessions WHERE session_id = p_session;
    END IF;
    IF (assigned.owner_id, assigned.ledger_id) IS DISTINCT FROM (p_owner, p_ledger) THEN
        RAISE EXCEPTION 'Conflicting Polymarket ledger assignment' USING ERRCODE = '55000';
    END IF;
    RETURN assigned.ledger_id;
END
$$;

-- The caller must pass the owner resolved by Auth or the broker, never by the browser.
CREATE FUNCTION pm_route.lookup(p_session uuid, p_owner uuid)
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
    SELECT ledger_id FROM pm_route.sessions WHERE session_id = p_session AND owner_id = p_owner
$$;
REVOKE ALL ON ALL TABLES IN SCHEMA pm_route FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA pm_route FROM PUBLIC;
COMMIT;
