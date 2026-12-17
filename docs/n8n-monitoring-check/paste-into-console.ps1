# Paste-into-console check: are n8n metrics exposed and is execution data retention configured?
# Read-only. Needs: oc login; exec into the n8n main pod.
# 1. Fill in the namespace (and the deployment name if different).
# 2. Copy the whole block and paste it into PowerShell.
# Output:
#   A. Metrics and retention settings in the deployments
#   B. Live queue metrics read from the n8n /metrics endpoint inside the pod
#   C. Monitoring objects in the namespace (Prometheus scrape config, Grafana, ServiceMonitor)

$ns     = '<namespace>'
$deploy = 'n8n-main'

"A. Metrics and retention settings:"
oc get deploy -n $ns -o yaml |
  Select-String 'N8N_METRICS|EXECUTIONS_DATA_PRUNE|EXECUTIONS_DATA_MAX_AGE|EXECUTIONS_DATA_PRUNE_MAX_COUNT|EXECUTIONS_DATA_SAVE|N8N_LOG_LEVEL' -Context 0,1 |
  ForEach-Object { $_.ToString() }
""

"B. Queue metrics from $deploy /metrics (empty = metrics disabled or queue metrics not included):"
$js = "fetch('http://127.0.0.1:5678/metrics').then(function(r){return r.text()}).then(function(t){console.log(t.split('\n').filter(function(l){return /^n8n_(scaling_mode_queue|active_workflow_count|version_info)/.test(l)}).join('\n'))}).catch(function(e){console.log('ERROR '+e.message)})"
oc exec -n $ns deploy/$deploy -- node -e $js
""

"C. Monitoring objects in the namespace:"
oc get pods,svc -n $ns | Select-String -Pattern 'prometheus|grafana|NAME'
oc get servicemonitor,podmonitor -n $ns 2>$null
