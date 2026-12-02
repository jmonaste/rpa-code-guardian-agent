#!/usr/bin/env bash
# Automated checks for gate 3 (RLS) of the dataset registry.
# Run in CI against a disposable copy, and after every change to policies or functions.
#
# Needs: psql, and passwords for the three logins in ~/.pgpass (never on the command line).
# Variables:
#   PGHOST, PGPORT, DB        connection to the use-case database
#   ADMIN                     login that owns the kb schema
#   LOGIN_A, GROUP_A          a project login and its group role (project A)
#   LOGIN_B, GROUP_B          a project login and its group role (project B)
set -u
: "${PGHOST:?}" "${PGPORT:?}" "${DB:?}" "${ADMIN:?}" "${LOGIN_A:?}" "${GROUP_A:?}" "${LOGIN_B:?}" "${GROUP_B:?}"

PRIV=11111111-1111-1111-1111-1111111111a1   # A, private
SHRD=11111111-1111-1111-1111-1111111111a2   # A, will be granted to B
PUBL=11111111-1111-1111-1111-1111111111b1   # B, public
HIGH=11111111-1111-1111-1111-1111111111a3   # A, above the ceiling
pass=0; fail=0

q() { psql -h "$PGHOST" -p "$PGPORT" -d "$DB" -U "$1" -X -q -t -A -v ON_ERROR_STOP=1 -c "$2" 2>&1; }
check() {  # name, login, sql, expected (substring; prefix "=" for an exact match)
  local out ok=0; out=$(q "$2" "$3")
  if [[ "$4" == =* ]]; then [[ "$out" == "${4#=}" ]] && ok=1; else [[ "$out" == *"$4"* ]] && ok=1; fi
  if [ "$ok" -eq 1 ]; then echo "PASS  $1"; pass=$((pass+1)); else echo "FAIL  $1  -> got: $out"; fail=$((fail+1)); fi
}
row() { echo "{\"dataset_id\":\"$1\"}"; }

# Setup (as admin): test datasets
q "$ADMIN" "DELETE FROM kb.n8n_vectors WHERE metadata->>'dataset_id' IN ('$PRIV','$SHRD','$PUBL','$HIGH');
            DELETE FROM kb.datasets WHERE dataset_id IN ('$PRIV','$SHRD','$PUBL','$HIGH');
            INSERT INTO kb.datasets (dataset_id, name, owner, classification_rank, scope) VALUES
             ('$PRIV','rls-test A private','$GROUP_A',1,'private'),
             ('$SHRD','rls-test A shared','$GROUP_A',1,'private'),
             ('$PUBL','rls-test B public','$GROUP_B',1,'public'),
             ('$HIGH','rls-test A too high','$GROUP_A',999,'private');" >/dev/null

check "A loads into own dataset"            "$LOGIN_A" "INSERT INTO kb.n8n_vectors(text,metadata) VALUES ('t-priv','$(row $PRIV)'),('t-shrd','$(row $SHRD)') RETURNING text" "t-priv"
check "B loads into own public dataset"     "$LOGIN_B" "INSERT INTO kb.n8n_vectors(text,metadata) VALUES ('t-publ','$(row $PUBL)') RETURNING text" "t-publ"
check "B cannot load into A's dataset"      "$LOGIN_B" "INSERT INTO kb.n8n_vectors(text,metadata) VALUES ('x','$(row $PRIV)')" "row-level security"
check "Load above ceiling refused"          "$LOGIN_A" "INSERT INTO kb.n8n_vectors(text,metadata) VALUES ('x','$(row $HIGH)')" "row-level security"
check "Load into unregistered dataset refused" "$LOGIN_A" "INSERT INTO kb.n8n_vectors(text,metadata) VALUES ('x','{\"dataset_id\":\"11111111-1111-1111-1111-111111111199\"}')" "row-level security"
check "A sees own + public"                 "$LOGIN_A" "SELECT string_agg(text,',' ORDER BY text) FROM kb.n8n_vectors WHERE text LIKE 't-%'" "=t-priv,t-publ,t-shrd"
check "B sees only public before grant"     "$LOGIN_B" "SELECT string_agg(text,',' ORDER BY text) FROM kb.n8n_vectors WHERE text LIKE 't-%'" "=t-publ"
check "B cannot grant itself"               "$LOGIN_B" "SELECT kb.grant_dataset('$SHRD','$GROUP_B')" "only the owner"
check "B cannot write grants directly"      "$LOGIN_B" "INSERT INTO kb.grants(dataset_id,principal,granted_by) VALUES ('$SHRD','$GROUP_B','x')" "permission denied"
check "A grants shared dataset to B"        "$LOGIN_A" "SELECT kb.grant_dataset('$SHRD','$GROUP_B'); SELECT 'ok'" "ok"
check "B sees granted rows immediately"     "$LOGIN_B" "SELECT string_agg(text,',' ORDER BY text) FROM kb.n8n_vectors WHERE text LIKE 't-%'" "=t-publ,t-shrd"
check "A revokes"                           "$LOGIN_A" "SELECT kb.revoke_dataset('$SHRD','$GROUP_B'); SELECT 'ok'" "ok"
check "B loses access immediately"          "$LOGIN_B" "SELECT string_agg(text,',' ORDER BY text) FROM kb.n8n_vectors WHERE text LIKE 't-%'" "=t-publ"
check "B cannot update A's rows"            "$LOGIN_B" "WITH u AS (UPDATE kb.n8n_vectors SET text='hacked' WHERE text='t-priv' RETURNING 1) SELECT count(*) FROM u" "=0"
check "B cannot delete A's rows"            "$LOGIN_B" "WITH d AS (DELETE FROM kb.n8n_vectors WHERE text IN ('t-priv','t-shrd') RETURNING 1) SELECT count(*) FROM d" "=0"
check "A's rows are intact"                 "$LOGIN_A" "SELECT string_agg(text,',' ORDER BY text) FROM kb.n8n_vectors WHERE text IN ('t-priv','t-shrd')" "=t-priv,t-shrd"
check "Loader is stamped"                   "$LOGIN_A" "SELECT metadata->>'ingested_by' FROM kb.n8n_vectors WHERE text='t-priv'" "=$LOGIN_A"
check "No app role can bypass RLS"          "$ADMIN"   "SELECT count(*) FROM pg_roles WHERE (rolsuper OR rolbypassrls) AND rolname IN ('$LOGIN_A','$LOGIN_B','$GROUP_A','$GROUP_B')" "=0"
check "FORCE RLS is on"                     "$ADMIN"   "SELECT relrowsecurity AND relforcerowsecurity FROM pg_class WHERE oid='kb.n8n_vectors'::regclass" "=t"
check "Grant and revoke were audited"       "$ADMIN"   "SELECT count(*) >= 2 FROM kb.audit_log WHERE tbl='grants' AND (new_row->>'dataset_id' = '$SHRD' OR old_row->>'dataset_id' = '$SHRD')" "=t"
check "Project roles are not auditors/maintainers" "$ADMIN" "SELECT count(*) FROM pg_auth_members m JOIN pg_roles g ON g.oid=m.roleid JOIN pg_roles r ON r.oid=m.member WHERE g.rolname IN ('kb_auditor','kb_maintainer') AND r.rolname IN ('$LOGIN_A','$LOGIN_B','$GROUP_A','$GROUP_B')" "=0"

# Cleanup (as admin)
q "$ADMIN" "DELETE FROM kb.n8n_vectors WHERE text LIKE 't-%';
            DELETE FROM kb.grants WHERE dataset_id IN ('$PRIV','$SHRD','$PUBL','$HIGH');
            DELETE FROM kb.datasets WHERE dataset_id IN ('$PRIV','$SHRD','$PUBL','$HIGH');" >/dev/null

echo "----"; echo "passed: $pass  failed: $fail"
[ "$fail" -eq 0 ]
