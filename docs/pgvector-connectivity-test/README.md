# Testing connectivity from n8n (OpenShift) to PostgreSQL + pgvector

How to prove that an n8n deployment running in an OpenShift namespace can reach an external PostgreSQL database with the **pgvector** extension, layer by layer: DNS, network, TLS, login and extension.

All hosts, names and credentials are placeholders (`<...>`). Never paste passwords into chats, tickets or files.

Companion to the [n8n + pgvector access and RLS guide](../n8n-pgvector-rls-guide/).

## 1. From n8n itself (most realistic, nothing to install)

1. Create a **Postgres** credential with the database details. SSL: *Require*. Click **Test connection**.
2. Build a workflow: Manual Trigger → Postgres node (*Execute Query*):

```sql
select current_user, current_database(), version();
select extversion from pg_extension where extname = 'vector';
select '[1,2,3]'::vector <-> '[1,2,4]'::vector as dist;
```

If you get the `vector` version and `dist = 1`, then network, TLS, login and pgvector all work.

## 2. If it fails: check each layer with `oc debug`

`oc debug` starts a temporary copy of an existing pod: same image, same network and same resource requests and limits. This matters on clusters that reject pods without resources.

```bash
oc -n <namespace> get deploy
oc -n <namespace> debug deploy/<n8n-worker-deployment>
```

Inside the debug pod, copy [`pg-check.js`](pg-check.js) in (or paste it), then:

```bash
export PGMOD=$(find / -type d -path '*/node_modules/pg' 2>/dev/null | head -1)   # pg driver bundled with n8n
export PGHOST=<db-host> PGPORT=<db-port> PGDATABASE=<db-name> PGUSER=<db-user>
stty -echo; read PGPASSWORD; stty echo; export PGPASSWORD                      # typed, not echoed
node pg-check.js
```

To copy the script from your workstation instead of pasting it:

```bash
oc -n <namespace> cp pg-check.js <debug-pod-name>:/tmp/pg-check.js
```

Expected output:

```
TCP OK <db-host>:<db-port>
identity     [{"current_user":"<db-user>","current_database":"<db-name>"}]
tls          [{"ssl":true,"version":"TLSv1.3"}]
pgvector     [{"extversion":"0.x.y"}]
vector_math  [{"dist":1}]
ALL CHECKS PASSED
```

`exit` the shell and the debug pod is deleted automatically.

### Quick TCP-only test

```bash
node -e "require('net').connect(<db-port>,'<db-host>').on('connect',()=>{console.log('TCP OK');process.exit(0)}).on('error',e=>{console.log('TCP',e.code);process.exit(1)})"
```

## 3. Reading the errors

| Error | Layer | What to do |
|---|---|---|
| `ENOTFOUND` | DNS | Check the host name |
| `ETIMEDOUT` | Network | Firewall or namespace egress not open to the DB host and port. See [Troubleshooting `ETIMEDOUT`](TROUBLESHOOTING-ETIMEDOUT.md) |
| `ECONNREFUSED` | Network | Host reachable, but wrong port or instance down |
| `no pg_hba.conf entry` | DB access rules | DB team must allow the cluster's egress IP in `pg_hba` |
| `password authentication failed` | Login | Wrong user or password; initial passwords often must be changed |
| `self-signed certificate` | TLS | Use the CA bundle, or `PGSSL_VERIFY` unset in test environments only |
| `pgvector` returns `[]` | Extension | A DBA must run `CREATE EXTENSION vector` in that database |

## 4. Notes

- **TLS verification:** `pg-check.js` skips certificate verification unless `PGSSL_VERIFY=true`. That is acceptable only in a test environment with a self-signed certificate. In production, use a CA-signed certificate and `PGSSL_VERIFY=true`.
- **Which pod to test:** in queue mode, production executions run in the workers, so test from a worker deployment. The n8n UI's *Test connection* runs in main.
- **Clean up:** debug pods are removed on `exit`. Check with `oc -n <namespace> get pods`.
