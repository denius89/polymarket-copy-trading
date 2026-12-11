-- Install in one isolated financial database, after live_buy_core.
BEGIN;
CREATE SCHEMA pm_route;
REVOKE ALL ON SCHEMA pm_route FROM PUBLIC;

CREATE TABLE pm_route.identity (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    ledger_id uuid NOT NULL UNIQUE,
    database_name name NOT NULL DEFAULT current_database(),
    database_oid oid NOT NULL
);

CREATE FUNCTION pm_route.matches(p_ledger uuid, p_session uuid, p_owner uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
    SELECT EXISTS (
        SELECT FROM pm_route.identity i
        JOIN live_buy_core.scopes s ON s.session_id = p_session
        WHERE i.ledger_id = p_ledger AND i.database_name = current_database()
          AND i.database_oid = (SELECT oid FROM pg_database WHERE datname = current_database())
          AND s.owner_id = p_owner AND s.venue = 'polymarket'
    )
$$;

REVOKE ALL ON ALL TABLES IN SCHEMA pm_route FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA pm_route FROM PUBLIC;
COMMIT;
