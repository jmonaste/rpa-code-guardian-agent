# n8n database disruption test

Checks what happens when the database connection drops while an n8n workflow is writing:

- the workflow fails with a clear error instead of hanging or reporting success;
- no partial data is left behind (the write is all or nothing);
- the n8n pods keep running and the next run works normally.

It uses only your own Postgres credential. No admin rights, no NetworkPolicy changes: a database role can always end its own sessions, which looks to n8n exactly like a dropped connection.

## What's inside

| Path | What |
|---|---|
| `workflows/01_long_atomic_write.json` | Creates a test table if missing, then inserts 200 rows in **one** statement that takes about 20 s (`pg_sleep` per row), then counts the rows of this run |
| `workflows/02_kill_the_write.json` | Ends the session running that insert (`pg_terminate_backend`), waits 3 s and lists the rows per run |

Both use the Postgres node (n8n 2.44.x / 3.x) and contain no credentials.

## Steps

1. Import both workflows. On every Postgres node select the **same** Postgres credential (your project role). Save both.
2. **Baseline:** execute workflow 01 and let it finish (~20 s). The last node must show `rows_written = 200`.
3. Optional: note the n8n pod restarts before the test:
   ```powershell
   oc get pods -n <namespace>
   ```
4. **Disruption:** open workflow 02 in a second browser tab. Execute workflow 01, wait about 5 s, then execute workflow 02.
5. Check workflow 01: the slow insert node fails with an error such as *terminating connection due to administrator command*, and the execution is marked as failed.
6. Check workflow 02:
   - *Terminate the running insert* shows one row with `terminated = true`;
   - *Rows per run* lists the baseline run with 200 rows. The interrupted run does **not** appear, because it wrote 0 rows.
7. **Recovery:** execute workflow 01 again without interrupting it: 200 rows again.
8. Check the pods again (`RESTARTS` unchanged) and the execution list (the failed execution is kept with its error).

## Expected result

| Check | Expected |
|---|---|
| Interrupted workflow | Fails with a clear database error |
| Partial data | None: 0 rows for the interrupted run |
| n8n pods | No restart |
| Next run | 200 rows, success |

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Workflow 02 terminates nothing (`No output` or no row with `terminated = true`) | Workflow 01 had already finished, or uses another credential | Start 02 earlier; use the same credential on both |
| `permission denied for schema public` on create | The role's `search_path` does not point to its own schema | Write the table as `<schema>.db_disruption_test` in all queries |
| The insert finishes too fast | `pg_sleep` was changed | Keep `pg_sleep(0.1 ...)`: 200 × 0.1 s ≈ 20 s |
| Wait node missing | Not on the instance's node allowlist | Delete it; run *Rows per run* a few seconds later by executing the workflow again |

## Clean up

Run this as a query in a Postgres node with the same credential:

```sql
DROP TABLE IF EXISTS db_disruption_test;
```

## Limits

This simulates a dropped connection to a **workflow's** database. A real outage of n8n's **own** database (where it stores workflows and executions) needs the database or platform team.
