# DC3 Control API Reference

Authenticated control plane for the Datacenter-L-III lab. Runs on `127.0.0.1:8766` beside the read-only DC3 Console (`:8765`).

---

## Authentication

### `POST /api/v1/auth/login`

Sign in with username/password. Returns session + CSRF cookies.

**Request:**
```json
{
  "username": "alice",
  "password": "correct-horse"
}
```

**Response (200):**
```json
{
  "ok": true,
  "username": "alice",
  "role": "operator"
}
```

**Cookies set:**
- `dc3_session=<token>; Path=/; HttpOnly; SameSite=Strict`
- `dc3_csrf=<token>; Path=/; SameSite=Strict`

**Errors:**
- `401` invalid credentials
- `403` origin check failed
- `429` rate limited

---

### `POST /api/v1/auth/logout`

Destroy session. Requires valid session cookie.

**Response (200):**
```json
{ "ok": true }
```

**Cookies cleared:** `dc3_session`, `dc3_csrf` (Max-Age=0)

---

### `GET /api/v1/auth/session`

Get current session info.

**Response (200, authenticated):**
```json
{
  "authenticated": true,
  "username": "alice",
  "role": "operator"
}
```

**Response (200, unauthenticated):**
```json
{ "authenticated": false }
```

---

## Snapshot & Events

### `GET /api/v1/control/snapshot`

Live snapshot (requires authentication). Same shape as DC3 Console `/api/v1/snapshot`.

### `GET /api/v1/control/events?limit=100`

Recent power events (requires authentication). Same as DC3 Console `/api/v1/events`.

---

## Actions

### `GET /api/v1/control/actions`

List all allowlisted actions with metadata.

**Response (200):**
```json
{
  "actions": [
    {
      "id": "vm.start",
      "label": "Start node",
      "description": "Start a stopped lab VM",
      "risk": "medium",
      "role": "operator",
      "confirm": true,
      "dry_run_native": false,
      "params": [
        { "name": "host", "type": "host", "required": true }
      ]
    },
    ...
  ]
}
```

---

## Preview & Execute

### `POST /api/v1/control/preview`

Preview an action without executing. Returns a one-time confirm token.

**Request:**
```json
{
  "action": "vm.start",
  "params": { "host": "srv-main-01" }
}
```

**Response (200):**
```json
{
  "action": "vm.start",
  "profile": "tier3-dc",
  "preview": {
    "mode": "simulated",
    "argv": ["lab-manager.sh", "--profile", "tier3-dc", "--host", "srv-main-01", "start"],
    "stdout": "[simulated] would run: lab-manager.sh --profile tier3-dc --host srv-main-01 start\n",
    "stderr": ""
  },
  "confirm_token": "b5cd7ce0a29c44861f53009910da7e1f92aff5e3c716c504c93af030cf5edda5",
  "confirm_expires_in": 300,
  "mutations_enabled": false
}
```

**Preview modes:**
- `dry-run` — action supports native `--dry-run` (fault actions); ran with `--dry-run`
- `simulated` — lifecycle actions; shows argv + state diff

**Errors:**
- `400` unknown action, invalid params, missing params
- `403` CSRF/origin check failed
- `503` snapshot collection failed

---

### `POST /api/v1/control/execute`

Execute a confirmed action. Requires `confirm_token` from preview.

**Request:**
```json
{
  "action": "vm.start",
  "params": { "host": "srv-main-01" },
  "confirm_token": "b5cd7ce0a29c44861f53009910da7e1f92aff5e3c716c504c93af030cf5edda5"
}
```

**Response (202):**
```json
{
  "job_id": "a1b2c3d4e5f6",
  "action": "vm.start",
  "status": "queued"
}
```

**Errors:**
- `400` missing confirm_token, token/action mismatch, token expired, token for another user
- `403` mutations disabled (start with `--enable-mutations`), CSRF/origin failed
- `403` role insufficient for action

---

## Job Queue

### `GET /api/v1/control/jobs`

List recent jobs (newest first, limit 50).

**Response (200):**
```json
{
  "jobs": [
    {
      "id": "a1b2c3d4e5f6",
      "action": "vm.start",
      "params": { "host": "srv-main-01", "profile": "tier3-dc" },
      "status": "done",
      "created_at": 1797132975.13,
      "completed_at": 1797132978.45,
      "exit_code": 0,
      "stdout": "[simulated] would run: ...\n",
      "stderr": "",
      "duration_sec": 3.32,
      "error": null
    }
  ]
}
```

### `GET /api/v1/control/jobs/<job_id>`

Get single job status/result.

---

## Audit Log

### `GET /api/v1/control/audit`

Recent audit entries (newest first, limit 200).

**Response (200):**
```json
{
  "audit": [
    {
      "ts": 1797132975.1349254,
      "actor": "alice",
      "action": "vm.start",
      "result": "preview",
      "request_id": null,
      "detail": "lab-manager.sh; --profile; tier3-dc; --host; srv-main-01; start"
    },
    {
      "ts": 1797132975.1384506,
      "actor": "alice",
      "action": "vm.start",
      "result": "ok",
      "request_id": "a1b2c3d4e5f6",
      "detail": "job a1b2c3d4e5f6: lab-manager.sh --profile tier3-dc --host srv-main-01 start"
    }
  ]
}
```

**Result types:** `ok`, `denied`, `error`, `login`, `logout`, `preview`

---

## Health Check

### `GET /api/v1/control/healthz`

Control process health (not lab health).

**Response (200):**
```json
{
  "ok": true,
  "schema_version": "1.0",
  "read_only": true,
  "mode": "live",
  "mutations": true,
  "profile": "tier3-dc",
  "fixture": null
}
```

---

## Schema

### `GET /api/v1/control/schema`

JSON Schema for the snapshot contract (same as DC3 Console).

---

## Security Headers

All responses include:
```
Content-Security-Policy: default-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'
X-Content-Type-Options: nosniff
X-Frame-Options: DENY
Referrer-Policy: no-referrer
Permissions-Policy: geolocation=(), microphone=(), camera=()
```

---

## Error Shape

```json
{
  "error": "invalid credentials",
  "collector": "auth",
  "status": 401
}
```

| Status | Meaning |
|---|---|
| `400` | Invalid action, params, confirm token, or JSON body |
| `401` | Authentication required |
| `403` | CSRF/origin failed, mutations disabled, insufficient role |
| `404` | Unknown job ID |
| `429` | Login rate limited |
| `503` | Snapshot collection failed |

---

## Rate Limits

- Login: 5 attempts per 5 minutes per client IP
- Body size: 64 KiB max
- Session idle timeout: 4 hours
- Session absolute timeout: 4 hours
- Confirm token TTL: 5 minutes (single-use)

---

## Roles & Permissions

| Action | viewer | operator | admin |
|---|---|---|---|
| Read-only console | ✓ | ✓ | ✓ |
| Job/audit view | ✓ | ✓ | ✓ |
| Preview actions | ✓ | ✓ | ✓ |
| `vm.start/stop/reboot` | | ✓ | ✓ |
| `fault.*` | | ✓ | ✓ |
| `lab.start/stop/reboot` | | ✓ | ✓ |
| `lab.provision/smoke-check` | | | ✓ |
| `lab.build-image/build` | | | ✓ |
| `lab.reset/destroy` | | | ✓ |
| `lab.net-reload` | | | ✓ |

Role checked server-side on every `POST /execute`.