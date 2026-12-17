# Paste-into-console check: can a pod in the VAL namespace open a network connection
# to the PROD database or to PROD services?
# It only opens a TCP connection (no login, no data). Nothing is changed in PROD.
# Needs: oc login; read access to both namespaces; exec into the VAL n8n pod.
#
# 1. Fill in the namespaces and the deployment name of n8n in VAL.
# 2. Paste the block. Step A prints the PROD targets (DB host and services) so you can fill in step B.
# 3. Fill in $targets with host/port pairs and paste step B.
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
"VAL database host (used as CONTROL):"
oc get deploy -n $valNs -o yaml | Select-String 'DB_POSTGRESDB_HOST' -Context 0,1 | ForEach-Object { $_.ToString() }

# --- Step B: connection attempts from the VAL pod --------------------------------------
# One pair per target: 'label','host',port . Service DNS: <service>.<PROD namespace>.svc.cluster.local
$targets = @(
  @('CONTROL val-db',  '<VAL DB host>',  5432),
  @('prod-db',         '<PROD DB host>', 5432),
  @('prod-n8n',        '<prod n8n service>.<PROD namespace>.svc.cluster.local', 5678),
  @('prod-redis',      '<prod redis service>.<PROD namespace>.svc.cluster.local', 6379)
)

$list = ($targets | ForEach-Object { "['" + $_[0] + "','" + $_[1] + "'," + $_[2] + "]" }) -join ','
$js = "const net=require('net');[" + $list + "].forEach(function(t){var s=net.connect({host:t[1],port:t[2],timeout:5000});var r=function(m){console.log(t[0]+' '+t[1]+':'+t[2]+' -> '+m);s.destroy()};s.on('connect',function(){r('OPEN')});s.on('timeout',function(){r('TIMEOUT')});s.on('error',function(e){r(e.code)})});"
""
"Connection attempts from $valNs/$valDeploy :"
oc exec -n $valNs deploy/$valDeploy -- node -e $js
