# Paste-into-console burst test: 50 concurrent calls to a published webhook.
# Reuses kill_switch_test.json (published). Works on Windows PowerShell 5.1 and PowerShell 7.
# 1. Put the webhook Production URL in $url (and the namespace in $ns for the pod snapshot).
# 2. Copy the whole block and paste it into PowerShell.
# Expected: 50 x HTTP 200, 50 new executions, no pod restarts.

$url = '<webhook Production URL>'
$ns  = '<namespace>'
$n   = 50

"Pods before:"
oc get pods -n $ns
oc get hpa -n $ns 2>$null

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Add-Type -AssemblyName System.Net.Http
$client = New-Object System.Net.Http.HttpClient
$client.Timeout = [TimeSpan]::FromSeconds(120)

$sw = [Diagnostics.Stopwatch]::StartNew()
$tasks = 1..$n | ForEach-Object {
  $body = New-Object System.Net.Http.StringContent(('{"n":' + $_ + '}'), [Text.Encoding]::UTF8, 'application/json')
  $client.PostAsync($url, $body)
}
try { [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]$tasks) } catch { }
$sw.Stop()

$codes = $tasks | ForEach-Object { if ($_.Status -eq 'RanToCompletion') { [int]$_.Result.StatusCode } else { 'ERROR' } }
""
"Sent $n requests in $([math]::Round($sw.Elapsed.TotalSeconds, 2)) s"
$codes | Group-Object | Select-Object @{n='HTTP';e={$_.Name}}, Count | Format-Table -AutoSize
$client.Dispose()

"Pods after (RESTARTS must not change):"
oc get pods -n $ns
"Now check the workflow's Executions list: $n new successful executions."
