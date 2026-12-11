# psql client pod

Run `psql` from inside a Kubernetes/OpenShift namespace when the database is only reachable from the cluster (firewall rule from the namespace, nothing open from your laptop).

The pod only sleeps. You `exec` into it, run psql, and delete it when you're done. No database server starts and nothing is stored.

## Placeholders

| Placeholder | Meaning |
|---|---|
| `<registry>/<project>/postgres:17` | A PostgreSQL image your cluster can pull. Any major version ≥ the server's works for psql |
| `<namespace>` | Namespace that has network access to the database |
| `<db-host>`, `<port>`, `<db>`, `<role>` | Connection details |

## 1. Start the pod

```bash
oc apply -f psql-client.yaml -n <namespace>
oc wait --for=condition=Ready pod/psql-client -n <namespace> --timeout=120s
```

With plain Kubernetes, use `kubectl` with the same arguments.

## 2. Check the network first

```bash
oc exec psql-client -n <namespace> -- pg_isready -h <db-host> -p <port>
```

Expected: `<db-host>:<port> - accepting connections`. If you get `no response`, the namespace cannot reach the database (firewall, egress or DNS), and psql will not work either.

## 3. Open psql

```bash
oc exec -it psql-client -n <namespace> -- psql "host=<db-host> port=<port> dbname=<db> user=<role>"
```

psql asks for the password, so it doesn't end up in your shell history or in the pod spec. SSL is required by default (`PGSSLMODE=require` in the YAML).

Useful commands once inside:

| Command | What it does |
|---|---|
| `\conninfo` | Who and where you are connected as, and whether SSL is on |
| `\dn+` | Schemas and their privileges |
| `\dt <schema>.*` | Tables in a schema |
| `\du` | Roles |
| `\x auto` | Expanded output for wide rows |
| `SET ROLE <other_role>;` / `RESET ROLE;` | Act as another role you are a member of |
| `\q` | Exit |

## 4. Run a SQL file

Copy the file into the pod, then run it with `-f` (stops on the first error):

```bash
oc cp ../n8n-pgvector-node-demo/sql/01_inspect_vector_store.sql <namespace>/psql-client:/tmp/q.sql
oc exec -it psql-client -n <namespace> -- psql "host=<db-host> port=<port> dbname=<db> user=<role>" -v ON_ERROR_STOP=1 -f /tmp/q.sql
```

Or from inside an open psql session: `\i /tmp/q.sql`.

Replace the `<placeholders>` inside the SQL file before copying it. Unlike the n8n Postgres node, psql shows `NOTICE` messages and the result of every statement.

## 5. Clean up

```bash
oc delete pod psql-client -n <namespace>
```

If you forget, the pod stops by itself after 4 hours (`activeDeadlineSeconds`).

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `ErrImagePull` / `ImagePullBackOff` | The cluster can't pull the image | Use an image from a registry the cluster trusts; mirror it if needed |
| Pod rejected: `must specify limits` | Cluster policy requires resources | Already set in the YAML; raise them if your quota has minimums |
| Pod rejected by the security policy | Restricted SCC / Pod Security | Keep the `securityContext` block; don't set `runAsUser` on OpenShift, the platform assigns one |
| `could not translate host name` | DNS from the namespace | Use the FQDN, or test with `getent hosts <db-host>` in the pod |
| `no pg_hba.conf entry ... no encryption` | Server requires SSL and the client didn't use it | Keep `PGSSLMODE=require` |
| `SSL error: certificate verify failed` | Only with `sslmode=verify-ca/verify-full` and no CA in the pod | Use `require`, or mount the CA and set `PGSSLROOTCERT` |
| `could not open file ".psql_history"` | Read-only home under a random UID | `HOME=/tmp` is set in the YAML |
