# Paste-into-console check: can a pod in the VAL namespace open a network connection
# to the PROD database or to PROD services?
# It only opens a TCP connection (no login, no data). Nothing is changed in PROD.
# Needs: oc login; read access to both namespaces; exec into the VAL n8n pod.
#
# 1. Fill in the namespaces and the deployment name of n8n in VAL.
# 2. Paste the block. Step A prints the PROD targets (DB host and services) so you can fill in step B.
# 3. Step B reads the DB hosts by itself; adjust the service names in $targets if step A shows others.
#
# Reading the result:
#   OPEN                          -> the connection is possible (not isolated at network level)
#   TIMEOUT / ECONNREFUSED        -> blocked
#   ENOTFOUND                     -> the name does not resolve from VAL (also not reachable)
# The CONTROL line (VAL's own DB) must say OPEN, otherwise the test method itself is not working.

$valNs  = '<VAL namespace>'
$prodNs = '<PROD namespace>'
$valDeploy = 'n8n-main'

# --- Step A: what to test (read-only) -------------------------------------------------
"PROD database host/port in the n8n deployment:"
oc get deploy -n $prodNs -o yaml | Select-String 'DB_POSTGRESDB_HOST|DB_POSTGRESDB_PORT' -Context 0,1 | ForEach-Object { $_.ToString() }
""
"PROD services (name, cluster IP, ports):"
oc get svc -n $prodNs
""
# --- Step B: connection attempts from the VAL pod --------------------------------------
# DB hosts are read from the 'n8n' ConfigMap or Secret that the deployment references.
function Get-N8nDbHost($ns) {
  $v = oc get configmap n8n -n $ns -o jsonpath='{.data.DB_POSTGRESDB_HOST}' 2>$null
  if (-not $v) {
    $b = oc get secret n8n -n $ns -o jsonpath='{.data.DB_POSTGRESDB_HOST}' 2>$null
    if ($b) { $v = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b)) }
  }
  $v
}
$valDb  = Get-N8nDbHost $valNs
$prodDb = Get-N8nDbHost $prodNs
"VAL DB host : $valDb"
"PROD DB host: $prodDb"

# One entry per target: label, host, port. Adjust the service names to what step A listed.
$targets = @(
  @('CONTROL val-db',   $valDb,  5432),
  @('prod n8n-db',      $prodDb, 5432),
  @('prod keycloak-db', "keycloak-db-rw.$prodNs.svc.cluster.local", 5432),
  @('prod n8n-main',    "n8n-main.$prodNs.svc.cluster.local", 5678),
  @('prod redis',       "redis.$prodNs.svc.cluster.local", 6379)
)

$list = ($targets | ForEach-Object { "['" + $_[0] + "','" + $_[1] + "'," + $_[2] + "]" }) -join ','
$js = "const net=require('net');[" + $list + "].forEach(function(t){var s=net.connect({host:t[1],port:t[2],timeout:5000});var r=function(m){console.log(t[0]+' '+t[1]+':'+t[2]+' -> '+m);s.destroy()};s.on('connect',function(){r('OPEN')});s.on('timeout',function(){r('TIMEOUT')});s.on('error',function(e){r(e.code)})});"
""
"Connection attempts from $valNs/$valDeploy :"
oc exec -n $valNs deploy/$valDeploy -- node -e $js
