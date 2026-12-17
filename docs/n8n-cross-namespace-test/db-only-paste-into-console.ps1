# Paste-into-console check (databases only): can the VAL n8n pod open a TCP connection
# to the PROD databases? Only a TCP connect: no login, no data, nothing changed.
# Needs: oc login; exec into the VAL n8n pod.
# 1. Fill in the namespace, the deployment and the DB hosts (remove lines you don't need).
# 2. Copy the whole block and paste it into PowerShell.
# Reading the result:
#   CONTROL lines must say OPEN (VAL's own DBs), otherwise the method is not working.
#   PROD lines: TIMEOUT / ECONNREFUSED / ENOTFOUND = blocked (expected); OPEN = reachable.

$valNs     = '<VAL namespace>'
$valDeploy = 'n8n-main'

$targets = @(
  @('CONTROL val app-db',      '<VAL app DB host>',       5432),
  @('CONTROL val pgvector-db', '<VAL pgvector DB host>',  5432),
  @('prod app-db',             '<PROD app DB host>',      5432),
  @('prod pgvector-db',        '<PROD pgvector DB host>', 5432)
)

$list = ($targets | ForEach-Object { "['" + $_[0] + "','" + $_[1] + "'," + $_[2] + "]" }) -join ','
$js = "const net=require('net');[" + $list + "].forEach(function(t){var s=net.connect({host:t[1],port:t[2],timeout:5000});var r=function(m){console.log(t[0]+' '+t[1]+':'+t[2]+' -> '+m);s.destroy()};s.on('connect',function(){r('OPEN')});s.on('timeout',function(){r('TIMEOUT')});s.on('error',function(e){r(e.code)})});"
"Connection attempts from $valNs/$valDeploy :"
oc exec -n $valNs deploy/$valDeploy -- node -e $js
