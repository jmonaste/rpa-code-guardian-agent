# Paste-into-console discovery (read-only): which database does this n8n instance use,
# and is it a PostgreSQL running inside the same namespace (with its own PVC)?
# Needs: oc login with read access to the namespace.
# 1. Fill in $ns with the namespace of the dev/PoC n8n instance.
# 2. Copy the whole block and paste it into PowerShell.
#
# Reading the result:
#   A. DB_TYPE / DB_POSTGRESDB_HOST tell where n8n stores its data.
#      A short host (e.g. 'postgres', 'n8n-postgresql') or '<svc>.<namespace>.svc...' = in-cluster DB.
#      A corporate DNS name (e.g. a server of the DB team) = external DB managed by the DB team.
#   B. Workloads that look like PostgreSQL in the namespace.
#   C. Services and PVCs: an in-cluster DB normally has its own PVC.
#   D. How n8n is deployed today (Helm release or plain manifests).

$ns = '<dev namespace>'

"A. n8n database settings (values may come from a Secret/ConfigMap, shown as valueFrom):"
oc get deploy,statefulset -n $ns -o yaml |
  Select-String 'DB_TYPE|DB_POSTGRESDB_HOST|DB_POSTGRESDB_PORT|DB_POSTGRESDB_DATABASE|N8N_ENCRYPTION_KEY' -Context 0,3 |
  ForEach-Object { $_.ToString() }
""

"B. PostgreSQL-looking workloads:"
oc get deploy,statefulset,pods -n $ns -o wide | Select-String -Pattern 'NAME|postgres|pgsql|psql|db'
""

"C. Services and persistent volumes:"
oc get svc -n $ns
oc get pvc -n $ns
""

"D. How n8n is deployed:"
oc get deploy,statefulset -n $ns -o jsonpath='{range .items[*]}{.kind}{"  "}{.metadata.name}{"  managed-by="}{.metadata.labels.app\.kubernetes\.io/managed-by}{"  helm-release="}{.metadata.annotations.meta\.helm\.sh/release-name}{"\n"}{end}'
oc get secret -n $ns -o name | Select-String 'sh.helm.release'
