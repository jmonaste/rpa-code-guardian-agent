// Connectivity check: n8n pod -> PostgreSQL with pgvector.
// Uses the "pg" driver already shipped inside the n8n image (no extra install).
//
// Usage inside a pod of the n8n image:
//   export PGMOD=$(find / -type d -path '*/node_modules/pg' 2>/dev/null | head -1)
//   export PGHOST=<db-host> PGPORT=<db-port> PGDATABASE=<db-name> PGUSER=<db-user>
//   stty -echo; read PGPASSWORD; stty echo; export PGPASSWORD
//   node pg-check.js
//
// PGSSL_VERIFY=true  -> verify the server certificate (use in production)
// PGSSL_VERIFY unset -> TLS without certificate verification (test environments
//                       with a self-signed certificate only)

const net = require('net');
const { Client } = require(process.env.PGMOD || 'pg');

const host = process.env.PGHOST;
const port = Number(process.env.PGPORT || 5432);

function tcpCheck() {
  return new Promise((resolve, reject) => {
    const s = net.connect(port, host);
    s.setTimeout(8000);
    s.on('connect', () => { console.log(`TCP OK ${host}:${port}`); s.end(); resolve(); });
    s.on('timeout', () => { s.destroy(); reject(Object.assign(new Error('TCP timeout'), { code: 'ETIMEDOUT' })); });
    s.on('error', reject);
  });
}

async function sqlChecks() {
  const c = new Client({
    host, port,
    database: process.env.PGDATABASE,
    user: process.env.PGUSER,
    password: process.env.PGPASSWORD,
    ssl: { rejectUnauthorized: process.env.PGSSL_VERIFY === 'true' },
    connectionTimeoutMillis: 8000,
  });
  await c.connect();
  const queries = {
    identity: 'select current_user, current_database()',
    tls: 'select ssl, version from pg_stat_ssl where pid = pg_backend_pid()',
    pgvector: "select extversion from pg_extension where extname = 'vector'",
    vector_math: "select '[1,2,3]'::vector <-> '[1,2,4]'::vector as dist",
  };
  for (const [name, q] of Object.entries(queries)) {
    const r = await c.query(q);
    console.log(name.padEnd(12), JSON.stringify(r.rows));
  }
  await c.end();
}

(async () => {
  try {
    await tcpCheck();
    await sqlChecks();
    console.log('ALL CHECKS PASSED');
  } catch (e) {
    console.error('ERROR', e.code || '', e.message);
    process.exit(1);
  }
})();
