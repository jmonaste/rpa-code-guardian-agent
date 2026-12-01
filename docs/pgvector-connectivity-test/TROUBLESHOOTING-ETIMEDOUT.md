# Troubleshooting `ETIMEDOUT`

`ETIMEDOUT` in the TCP check means the host name **was resolved**, but packets never reached the port and nothing answered, not even with a rejection.

It is a **network** problem. The database, credentials and `pg_hba` are not involved yet: those return different errors (`no pg_hba.conf entry`, `password authentication failed`).

Run the checks below from the same debug pod (see the [main procedure](README.md)), in order.

## 1. Compare with a database that works

The n8n application database is already reachable from the namespace, so use it as a control:

```bash
node -e "require('net').connect(<app-db-port>,'<app-db-host>').on('connect',()=>{console.log('APP TCP OK');process.exit(0)}).on('error',e=>{console.log('APP TCP',e.code);process.exit(1)})"
```

| Result | Meaning | Next step |
|---|---|---|
| `APP TCP OK` | The namespace has outbound access. Only the pgvector host:port is blocked | Usually a missing firewall rule for that destination and port. Rules are per destination **and** port, so a new server or a different port needs its own rule. Go to step 2 |
| `APP TCP ETIMEDOUT` too | The namespace itself cannot get out | Check the egress IP and NetworkPolicies (steps 3 and 4) |

## 2. Check which IP the name resolves to

```bash
node -e "require('dns').lookup('<db-host>',(e,a)=>console.log(e||a))"
```

Compare it with the destination in the firewall request. Common mistakes:

- The rule points to a different IP.
- The rule points to another environment's server, for example the dev/test server instead of the production one.
- The rule opens the default port 5432, but the instance runs on a non-default port.

## 3. Check egress NetworkPolicies in the namespace

```bash
oc -n <namespace> get networkpolicy
oc -n <namespace> get networkpolicy <name> -o yaml
```

If a policy has `policyTypes: [Egress]`, it must allow the DB host (`ipBlock`) and port. Tenants often cannot create NetworkPolicies themselves; ask the platform team.

## 4. Remember there can be two firewalls

| Firewall | Owner | Must allow |
|---|---|---|
| Network firewall (between the cluster and the DB network) | Network team, by firewall-rule request | Source: the namespace **egress IP**. Destination: DB host and port |
| Host firewall on the DB server (e.g. firewalld) | DB / server team | Same source and port |

The source must be the namespace's **egress IP**, not the worker node IPs. If the namespace has no dedicated egress IP, ask the platform team which source IP the rules must use.

## 5. What to put in the request

Once the layer is known, the request needs:

- **Source:** namespace name and its egress IP.
- **Destination:** DB host name, resolved IP and port.
- **Protocol:** TCP. Direction: outbound from the cluster only.
- **Evidence:** the `ETIMEDOUT` output and the `APP TCP OK` control result.
- **Approval:** the approved architecture document, if your process requires it.

After the rule is in place, run `node pg-check.js` again. The next layers to check are `pg_hba`, login, TLS and the `vector` extension.
