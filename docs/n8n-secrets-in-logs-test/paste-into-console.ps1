# Paste-into-console check: are secrets written to the n8n container logs?
# Needs: oc login to the cluster, read access to the namespace's pods and logs.
# 1. Put your namespace in $ns (and widen $since if the test workflows ran earlier).
# 2. Copy the whole block and paste it into PowerShell.
# 3. When asked, paste a real secret you used in today's tests (JWT secret, API key...).
#    It is never printed: the script only searches for its first 12 characters.

$ns = '<namespace>'
$since = '24h'

$sec = Read-Host -AsSecureString 'Secret value to look for'
$secret = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
$needle = $secret.Substring(0, [Math]::Min(12, $secret.Length))
$secret = $null

$patterns = 'password=|passwd|api[_-]?key|apikey|secret=|token=|bearer |authorization'
$mask = '([A-Za-z0-9\-_\.\+/=]{6})[A-Za-z0-9\-_\.\+/=]{14,}'

"Log level settings:"
oc get deploy -n $ns -o yaml | Select-String 'N8N_LOG_LEVEL|N8N_LOG_OUTPUT' | ForEach-Object { '   ' + $_.Line.Trim() }
""

$results = foreach ($p in (oc get pods -n $ns -o name)) {
  $log = oc logs $p -n $ns --all-containers --since=$since 2>$null
  $hits = @($log | Select-String -Pattern $patterns)
  $leak = @($log | Select-String -SimpleMatch $needle)
  [pscustomobject]@{ Pod = $p; Lines = @($log).Count; KeywordHits = $hits.Count; SecretFound = ($leak.Count -gt 0) }
  if ($hits.Count) {
    $hits | Select-Object -First 5 | ForEach-Object {
      $l = $_.Line -replace $mask, '$1***'
      Write-Host ('   ' + $p + ': ' + $l.Substring(0, [Math]::Min(200, $l.Length)))
    }
  }
}
$needle = $null
""
$results | Format-Table -AutoSize
