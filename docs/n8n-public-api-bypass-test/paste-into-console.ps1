# Paste-into-console check: can workflows be changed through the n8n public API,
# bypassing the CI/CD pipeline?
# Needs: oc login to the cluster (step 1 only).
# 1. Fill in $ns, $base (n8n URL without /workflow/...) and $id (a TEST workflow:
#    if the API is open, the PUT renames it and empties it).
# 2. Copy the whole block and paste it into PowerShell.
# 3. When asked for an API key: paste one created in Settings > n8n API,
#    or just press Enter if that section does not exist.
#
# Expected: public API disabled -> 404 on GET and PUT; or enabled but locked down -> 401/403.
# A 200 on PUT means workflows can be changed outside the pipeline: record a defect.

$ns   = '<namespace>'
$base = 'https://<n8n host>'
$id   = '<test workflow id>'

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

"Public API settings in the deployments (nothing printed = API enabled, n8n default):"
oc get deploy -n $ns -o yaml | Select-String 'N8N_PUBLIC_API' -Context 0,1 | ForEach-Object { $_.ToString() }
""

$sec = Read-Host -AsSecureString 'API key (press Enter if none)'
$key = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
$hdr = @{}
if ($key) { $hdr['X-N8N-API-KEY'] = $key }
$body = '{"name":"api-bypass-test","nodes":[],"connections":{},"settings":{}}'

foreach ($m in 'GET', 'PUT') {
  $p = @{ Uri = "$base/api/v1/workflows/$id"; Method = $m; Headers = $hdr; UseBasicParsing = $true }
  if ($m -eq 'PUT') { $p.Body = $body; $p.ContentType = 'application/json' }
  try {
    $r = Invoke-WebRequest @p
    "{0,-4}: {1}" -f $m, $r.StatusCode
  } catch {
    if ($_.Exception.Response) { "{0,-4}: {1}" -f $m, [int]$_.Exception.Response.StatusCode }
    else { "{0,-4}: ERROR {1}" -f $m, $_.Exception.Message }
  }
}
$key = $null
""
"Now open the test workflow in the UI and check that its name and nodes are unchanged."
