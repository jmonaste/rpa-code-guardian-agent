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
# BLOCK 2 - Mapping file: fill in the target project of each workflow
# ============================================================
Get-ChildItem "$work\export\wf" -Filter *.json | ForEach-Object {
  $w = Get-Content $_.FullName -Raw | ConvertFrom-Json
  [pscustomobject]@{ id = $w.id; name = $w.name; owner_email = ""; target_project_id = "" }
} | Sort-Object name | Export-Csv "$work\mapping.csv" -NoTypeInformation -Encoding UTF8
"Open $work\mapping.csv, fill owner_email and target_project_id (leave target_project_id empty to skip a workflow)."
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
