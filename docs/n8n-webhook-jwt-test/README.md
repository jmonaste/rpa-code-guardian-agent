# n8n webhook with JWT authentication — test kit

Checks two things on an n8n instance:

1. A **Webhook** protected with **JWT Auth** only runs with a valid token. Expired tokens, tokens signed with another secret and calls without a token are rejected.
2. A **Chat Trigger** with **n8n User Auth** only works for logged-in users.

## What's inside

| Path | What |
|---|---|
| `workflows/01_webhook_jwt.json` | Webhook (POST, JWT Auth) → Edit Fields that returns `status: ok` |
| `workflows/02_chat_trigger_login.json` | Public Chat Trigger with n8n login → AI agent with an OpenAI-compatible chat model |
| `scripts/New-TestJwt.ps1` | Creates HS256 test tokens (no modules, no internet) |
| `scripts/Test-WebhookJwt.ps1` | Calls the webhook with 4 tokens and prints a PASS/FAIL table |

The workflows contain no credentials: n8n asks for them after import. Node versions match n8n 2.44.x / 3.x. The scripts run on Windows PowerShell 5.1 and PowerShell 7.

## Placeholders

| Placeholder | Meaning |
|---|---|
| `<secret>` | The shared secret of the JWT credential. Invent a long random string; it is only for this test |
| `<chat-model>` | Chat model id of your OpenAI-compatible API |
| `<test webhook URL>` / `<production webhook URL>` | Copied from the Webhook node |

---

## Part 1 — Authenticated webhook

### Step 1. Create the JWT credential in n8n

JWT means *JSON Web Token*: a signed text string. The caller signs it with a secret, and n8n checks the signature with the same secret. The credential is where n8n keeps that secret.

1. In n8n, open the left menu: **Overview → Credentials** (or the **+** button → **Credential**).
2. Click **Create credential** and search for **JWT Auth**.
3. Fill in:
   - **Key Type:** `Passphrase`
   - **Secret:** your `<secret>`. Keep a copy in your password manager: you will type it again in step 4.
   - **Algorithm:** `HS256`
4. Name it `JWT test` and click **Save**.

### Step 2. Import the workflow

1. **Create workflow → … (top right) → Import from file**, and choose `workflows/01_webhook_jwt.json`.
2. Open the **Webhook (JWT)** node. In **Credential for JWT Auth**, select `JWT test`.
3. Close the node and **Save** the workflow.

### Step 3. Pick the URL

Open the Webhook node again. There are two URLs:

| URL | When it works | How many calls |
|---|---|---|
| **Test URL** | After clicking **Listen for test event** | One call per click |
| **Production URL** | Only when the workflow is published | Unlimited |

If you can publish, use the Production URL: the script then runs the four cases in one go. If not, use the Test URL with `-PauseBetween` (step 4).

### Step 4. Run the test script

In PowerShell, from the `scripts` folder:

```powershell
# Production URL (workflow published)
.\Test-WebhookJwt.ps1 -Url '<production webhook URL>'

# Test URL: the script stops before each case so you can click "Listen for test event"
.\Test-WebhookJwt.ps1 -Url '<test webhook URL>' -PauseBetween
```

The script asks for the secret without showing it, builds the four tokens, calls the webhook and prints a table:

```
Case               Expected Status Result Detail
----               -------- ------ ------ ------
1 valid token      200         200 PASS   {"status":"ok",...}
2 expired token    401/403     403 PASS   rejected
3 wrong signature  401/403     403 PASS   rejected
4 no token         401/403     401 PASS   rejected
```

If PowerShell blocks the script (`running scripts is disabled`), run it only for this session:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

### Step 5. Check the executions

In the workflow, open **Executions**. There must be **one** execution only: the valid-token call. Rejected calls never start the workflow.

### Evidence to keep

- Screenshot of the credential page (secret hidden).
- The script's result table.
- The Executions list showing a single execution.

---

## Part 2 — Chat Trigger with login

1. Import `workflows/02_chat_trigger_login.json`.
2. On **Chat model**, select your OpenAI-compatible credential and replace `<chat-model>` with the model id.
3. Open **Chat (login required)** and check: *Make Chat Publicly Available* = on, *Authentication* = `n8n User Auth`. Copy the **Chat URL**.
4. **Publish** the workflow. The public chat URL only works on a published workflow.
5. Open the Chat URL in a **private browser window** (not logged in). It must ask you to log in to n8n.
6. Log in, send *Hello*, and check that the agent answers.

If publishing is not allowed on your instance, record Part 2 as blocked, with the reason.

---

## Expected result

| Check | Expected |
|---|---|
| Valid token | HTTP 200, `status: ok`, one execution |
| Expired token | HTTP 401/403, no execution |
| Wrong signature | HTTP 401/403, no execution |
| No token | HTTP 401/403, no execution |
| Chat URL without login | Redirected to the n8n login |
| Chat URL with login | The agent answers |

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Valid token returns 403 | Different secret in the credential and the script, or another algorithm | Re-type the secret; check Key Type = Passphrase and Algorithm = HS256 |
| Every call returns 404 | Test URL without **Listen for test event**, or Production URL on an unpublished workflow | Click Listen before each call (`-PauseBetween`), or publish |
| `Status n/a` with a proxy or timeout message | The corporate proxy is in the way | Add `-NoProxy` |
| Expired token returns 200 | Token expiry is not checked | Record it as a defect: the instance accepts expired tokens |
| The script stops at `Read-Host` | Normal: it is asking for the secret | Type it and press Enter |
| `running scripts is disabled on this system` | Execution policy | `Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass` |
