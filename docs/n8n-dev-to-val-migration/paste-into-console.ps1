# n8n workflow migration: DEV/TEST instance -> VAL instance (one VAL project per user)
# Paste ONE block at a time into PowerShell after "oc login". Nothing here deletes data in DEV.
# Exported files can contain hardcoded secrets: keep them on your laptop, never in a repo.

# ============================================================
# BLOCK 0 - Variables (edit) and pods
# ============================================================
$devNs  = "<dev-namespace>"
$valNs  = "<val-namespace>"
$work   = "$HOME\Documents\n8n-migration-$(Get-Date -Format yyyyMMdd)"
New-Item -ItemType Directory -Force -Path $work | Out-Null

"--- DEV pods";  oc get pods -n $devNs --no-headers
"--- VAL pods";  oc get pods -n $valNs --no-headers
# Set the n8n pod names from the lists above (VAL: the MAIN pod, not a worker)
$devPod = "<dev-n8n-pod>"
$valPod = "<val-n8n-main-pod>"

# ============================================================
# BLOCK 1 - Export from DEV (workflows + encrypted credentials as backup)
# ============================================================
oc exec -n $devNs $devPod -- sh -c "rm -rf /tmp/n8n-export && mkdir -p /tmp/n8n-export/wf /tmp/n8n-export/cred && n8n export:workflow --all --separate --output=/tmp/n8n-export/wf/ && n8n export:credentials --all --separate --output=/tmp/n8n-export/cred/"
Push-Location $work
oc cp "${devNs}/${devPod}:/tmp/n8n-export" ./export
Pop-Location
oc exec -n $devNs $devPod -- rm -rf /tmp/n8n-export
"Workflows exported:   " + (Get-ChildItem "$work\export\wf" -Filter *.json).Count
"Credentials exported: " + (Get-ChildItem "$work\export\cred" -Filter *.json).Count + "  (encrypted, backup only - not imported)"

# ============================================================
# BLOCK 2 - Mapping file: fill in the VAL project of each workflow
# ============================================================
Get-ChildItem "$work\export\wf" -Filter *.json | ForEach-Object {
  $w = Get-Content $_.FullName -Raw | ConvertFrom-Json
  [pscustomobject]@{ id = $w.id; name = $w.name; owner_email = ""; val_project_id = "" }
} | Sort-Object name | Export-Csv "$work\mapping.csv" -NoTypeInformation -Encoding UTF8
"Open $work\mapping.csv, fill owner_email and val_project_id (leave val_project_id empty to skip a workflow)."
# The project id is in the browser URL when you open the project in VAL: .../projects/<id>/workflows

# ============================================================
# BLOCK 3 - Check that the VAL CLI supports --projectId (read-only)
# ============================================================
oc exec -n $valNs $valPod -- n8n import:workflow --help

# ============================================================
# BLOCK 4 - Import into VAL, one project at a time
# ============================================================
$map = Import-Csv "$work\mapping.csv" | Where-Object { $_.val_project_id -ne "" }
foreach ($grp in ($map | Group-Object val_project_id)) {
  $pid_ = $grp.Name
  $dir  = "$work\import\$pid_"
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  foreach ($row in $grp.Group) { Copy-Item "$work\export\wf\$($row.id).json" $dir }
  "--- Project $pid_ : $($grp.Count) workflow(s)"
  oc exec -n $valNs $valPod -- sh -c "rm -rf /tmp/n8n-import && mkdir -p /tmp/n8n-import"
  Push-Location "$work\import"
  oc cp "./$pid_" "${valNs}/${valPod}:/tmp/n8n-import/$pid_"
  Pop-Location
  oc exec -n $valNs $valPod -- n8n import:workflow --separate --input="/tmp/n8n-import/$pid_/" --projectId="$pid_"
  oc exec -n $valNs $valPod -- rm -rf /tmp/n8n-import
}

# ============================================================
# BLOCK 5 - Verify
# ============================================================
"Expected in VAL: " + $map.Count
oc exec -n $valNs $valPod -- n8n list:workflow
