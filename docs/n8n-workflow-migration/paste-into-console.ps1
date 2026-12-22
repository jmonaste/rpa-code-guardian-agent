# n8n workflow migration: source instance -> target instance (one target project per user)
# Paste ONE block at a time into PowerShell after "oc login". Nothing here deletes data in the source instance.
# Exported files can contain hardcoded secrets: keep them on your laptop, never in a repo.

# ============================================================
# BLOCK 0 - Variables (edit) and pods
# ============================================================
$srcNs  = "<source-namespace>"
$dstNs  = "<target-namespace>"
$work   = "$HOME\Documents\n8n-migration-$(Get-Date -Format yyyyMMdd)"
New-Item -ItemType Directory -Force -Path $work | Out-Null

"--- Source pods";  oc get pods -n $srcNs --no-headers
"--- Target pods";  oc get pods -n $dstNs --no-headers
# Set the n8n pod names from the lists above (target: the MAIN pod, not a worker)
$srcPod = "<source-n8n-pod>"
$dstPod = "<target-n8n-main-pod>"

# ============================================================
# BLOCK 1 - Export from the source instance (workflows + encrypted credentials as backup)
# ============================================================
oc exec -n $srcNs $srcPod -c n8n -- sh -c "rm -rf /tmp/n8n-export && mkdir -p /tmp/n8n-export/wf /tmp/n8n-export/cred && N8N_DIAGNOSTICS_ENABLED=false n8n export:workflow --all --separate --output=/tmp/n8n-export/wf/ && N8N_DIAGNOSTICS_ENABLED=false n8n export:credentials --all --separate --output=/tmp/n8n-export/cred/"
Push-Location $work
oc cp -c n8n "${srcNs}/${srcPod}:/tmp/n8n-export" ./export
Pop-Location
"Workflows exported:   " + (Get-ChildItem "$work\export\wf" -Filter *.json).Count
"Credentials exported: " + (Get-ChildItem "$work\export\cred" -Filter *.json).Count + "  (encrypted, backup only - not imported)"
# Only when both counts above are right, remove the temporary copy in the pod:
# oc exec -n $srcNs $srcPod -c n8n -- rm -rf /tmp/n8n-export

# ============================================================
# BLOCK 1b - Owner of each workflow, read from the source DB (only if Postgres runs in the source namespace)
# ============================================================
$pgPod = "<source-postgres-pod>"
# Check the variable names the Postgres container uses (POSTGRES_* or POSTGRESQL_*); adapt the psql line if needed
# (No double quotes inside sh -c: Windows PowerShell 5.1 strips them when it calls oc.)
oc exec -n $srcNs $pgPod -- env | Select-String '^POSTGRES(QL)?_(USER|USERNAME|DB|DATABASE)='
$sql = @'
COPY (
  SELECT w.id, w.name, w."isArchived" AS archived, w."updatedAt" AS updated, u.email AS owner_email, p.name AS project_name, p.type AS project_type
  FROM workflow_entity w
  JOIN shared_workflow sw ON sw."workflowId" = w.id AND sw.role = 'workflow:owner'
  JOIN project p ON p.id = sw."projectId"
  LEFT JOIN project_relation pr ON pr."projectId" = p.id AND pr.role = 'project:personalOwner'
  LEFT JOIN "user" u ON u.id = pr."userId"
  ORDER BY u.email, w.name
) TO STDOUT WITH CSV HEADER
'@
$sql | oc exec -i -n $srcNs $pgPod -- sh -c 'PGPASSWORD=$POSTGRES_PASSWORD psql -h 127.0.0.1 -U $POSTGRES_USER -d $POSTGRES_DB -q' | Out-File "$work\owners.csv" -Encoding utf8
"Rows in owners.csv: " + (Import-Csv "$work\owners.csv").Count

# ============================================================
# BLOCK 2 - Mapping file: fill in the target project of each workflow
# ============================================================
$owners = @{}
if (Test-Path "$work\owners.csv") { Import-Csv "$work\owners.csv" | ForEach-Object { $owners[$_.id] = $_ } }
Get-ChildItem "$work\export\wf" -Filter *.json | ForEach-Object {
  $w = Get-Content $_.FullName -Raw | ConvertFrom-Json
  $o = $owners[$w.id]
  [pscustomobject]@{ id = $w.id; name = $w.name; owner_email = $o.owner_email; archived = $o.archived; updated = $o.updated; target_project_id = "" }
} | Sort-Object owner_email, name | Export-Csv "$work\mapping.csv" -NoTypeInformation -Encoding UTF8
"Open $work\mapping.csv, check owner_email and fill target_project_id (leave target_project_id empty to skip a workflow)."
# The project id is in the browser URL when you open the project in the target instance: .../projects/<id>/workflows

# ============================================================
# BLOCK 3 - Check that the target CLI supports --projectId (read-only)
# ============================================================
oc exec -n $dstNs $dstPod -c n8n -- n8n import:workflow --help

# ============================================================
# BLOCK 4 - Import into the target instance, one project at a time
# ============================================================
$map = Import-Csv "$work\mapping.csv" | Where-Object { $_.target_project_id -ne "" }
foreach ($grp in ($map | Group-Object target_project_id)) {
  $pid_ = $grp.Name
  $dir  = "$work\import\$pid_"
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  foreach ($row in $grp.Group) { Copy-Item "$work\export\wf\$($row.id).json" $dir }
  "--- Project $pid_ : $($grp.Count) workflow(s)"
  oc exec -n $dstNs $dstPod -c n8n -- sh -c "rm -rf /tmp/n8n-import && mkdir -p /tmp/n8n-import"
  Push-Location "$work\import"
  oc cp -c n8n "./$pid_" "${dstNs}/${dstPod}:/tmp/n8n-import/$pid_"
  Pop-Location
  oc exec -n $dstNs $dstPod -c n8n -- sh -c "N8N_DIAGNOSTICS_ENABLED=false n8n import:workflow --separate --input=/tmp/n8n-import/$pid_/ --projectId=$pid_"
  oc exec -n $dstNs $dstPod -c n8n -- rm -rf /tmp/n8n-import
}

# ============================================================
# BLOCK 5 - Verify
# ============================================================
"Expected in target: " + $map.Count
oc exec -n $dstNs $dstPod -c n8n -- n8n list:workflow
