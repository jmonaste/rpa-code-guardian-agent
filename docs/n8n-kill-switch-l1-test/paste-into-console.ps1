# Paste-into-console check for kill switch level 1 (stop one workflow):
# a published workflow accepts calls; once unpublished, new calls are rejected; republished, it works again.
# 1. Import kill_switch_test.json, save and PUBLISH it. Copy the webhook Production URL.
# 2. Put it in $url, copy the whole block and paste it into PowerShell.
# 3. Follow the prompts (unpublish / publish in the n8n UI, then press Enter).
# 4. Afterwards: unpublish and delete the workflow (its webhook has no authentication).

$url = '<webhook Production URL>'

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
function Hit {
  try { [int](Invoke-WebRequest $url -Method Post -Body '{}' -ContentType 'application/json' -UseBasicParsing).StatusCode }
  catch { if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 'ERROR ' + $_.Exception.Message } }
}

$steps = @(
  @{ Step = 'a published';            Prompt = 'Workflow PUBLISHED? Press Enter';                       Expected = 200 },
  @{ Step = 'b unpublished (kill L1)'; Prompt = 'UNPUBLISH the workflow in n8n, then press Enter';       Expected = 404 },
  @{ Step = 'c published again';      Prompt = 'PUBLISH the workflow again in n8n, then press Enter';  Expected = 200 }
)
$results = foreach ($s in $steps) {
  Read-Host $s.Prompt | Out-Null
  $code = Hit
  [pscustomobject]@{
    Step     = $s.Step
    Expected = $s.Expected
    Status   = $code
    Result   = if ($code -eq $s.Expected) { 'PASS' } else { 'CHECK' }
    Time     = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  }
}
$results | Format-Table -AutoSize
"Check the workflow's Executions list: executions for steps a and c only, none for step b."
