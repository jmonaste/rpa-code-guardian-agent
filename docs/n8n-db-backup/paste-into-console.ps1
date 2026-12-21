# Backup of an n8n instance whose PostgreSQL runs inside the same namespace (Service 'postgresql').
# Run the blocks one by one, in order. Needs: oc login with exec rights in the namespace.
# The dump and the key backup are written to a local folder on your laptop: never commit them anywhere.

$ns     = '<namespace>'
$svc    = 'postgresql'
$outDir = "$HOME\Documents\n8n-backup-$(Get-Date -Format yyyyMMdd-HHmm)"
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
"Backup folder: $outDir"

# --- Block 1. Find the PostgreSQL pod behind the Service and its volume (read-only) ----------
$sel = (oc get svc $svc -n $ns -o jsonpath='{.spec.selector}' | ConvertFrom-Json).PSObject.Properties |
       ForEach-Object { "$($_.Name)=$($_.Value)" }
$selector = $sel -join ','
$pgPod = oc get pods -n $ns -l $selector -o jsonpath='{.items[0].metadata.name}'
"Service selector: $selector"
"PostgreSQL pod : $pgPod"
oc get pod $pgPod -n $ns -o jsonpath='{range .spec.volumes[*]}{.name}{"  pvc="}{.persistentVolumeClaim.claimName}{"\n"}{end}'
oc get pvc -n $ns

# --- Block 2. Database size and n8n tables (read-only) ----------------------------------------
oc exec -n $ns $pgPod -- sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT current_database(), pg_size_pretty(pg_database_size(current_database()));"'
oc exec -n $ns $pgPod -- sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT count(*) AS workflows FROM workflow_entity;"'

# --- Block 3. Dump (custom format) inside the pod, copy it to the laptop, remove it from the pod
oc exec -n $ns $pgPod -- sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc -f /tmp/n8n-app.dump && ls -l /tmp/n8n-app.dump'
oc cp "$ns/${pgPod}:/tmp/n8n-app.dump" "$outDir\n8n-app.dump"
oc exec -n $ns $pgPod -- rm -f /tmp/n8n-app.dump
Get-Item "$outDir\n8n-app.dump" | Select-Object Name, Length

# --- Block 4. Check the dump is readable (lists its contents, restores nothing) ----------------
oc cp "$outDir\n8n-app.dump" "$ns/${pgPod}:/tmp/check.dump"
oc exec -n $ns $pgPod -- sh -c 'pg_restore -l /tmp/check.dump | grep -c "TABLE DATA"; rm -f /tmp/check.dump'

# --- Block 5. Encryption key: without it the restored credentials cannot be decrypted ----------
# Shows WHERE the key is defined (value hidden). Then export that Secret to the backup folder.
oc get deploy -n $ns -o yaml | Select-String 'N8N_ENCRYPTION_KEY' -Context 0,4 | ForEach-Object { $_.ToString() }
# If it comes from a Secret, set its name and export it:
# $keySecret = '<secret name>'
# oc get secret $keySecret -n $ns -o yaml > "$outDir\encryption-key-secret.yaml"
# If N8N_ENCRYPTION_KEY is not set at all, n8n keeps the key in its config file (~/.n8n/config) on the n8n pod:
# oc exec -n $ns deploy/<n8n deployment> -- sh -c 'cat ~/.n8n/config' > "$outDir\n8n-config.json"

"Done. Keep $outDir in a safe place (KeePass/vault for the key). Delete it after the upgrade is validated."
