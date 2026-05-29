const express = require('express');
const axios   = require('axios');
const { Pool } = require('pg');
const Docker  = require('dockerode');
const path    = require('path');

const app    = express();
const docker = new Docker({ socketPath: '/var/run/docker.sock' });

app.use(express.json());
app.use(express.static(path.join(__dirname, 'public')));

const NODES = [
  { name: 'patroni1', host: 'patroni1', apiPort: 8008 },
  { name: 'patroni2', host: 'patroni2', apiPort: 8008 },
  { name: 'patroni3', host: 'patroni3', apiPort: 8008 },
];

const writePool = new Pool({ host: 'haproxy', port: 5000, user: 'postgres', password: 'postgres', database: 'postgres', connectionTimeoutMillis: 15000, idleTimeoutMillis: 20000, max: 5 });
const readPool  = new Pool({ host: 'haproxy', port: 5001, user: 'postgres', password: 'postgres', database: 'postgres', connectionTimeoutMillis: 15000, idleTimeoutMillis: 20000, max: 5 });

// Without these, a dropped connection during failover emits an unhandled
// 'error' event and crashes the Node.js process.
writePool.on('error', err => console.error('Write pool client error:', err.message));
readPool.on('error',  err => console.error('Read pool client error:',  err.message));

const sleep = ms => new Promise(r => setTimeout(r, ms));

const ensureTable = () => writePool.query(`
  CREATE TABLE IF NOT EXISTS ha_test (
    id         SERIAL PRIMARY KEY,
    node       TEXT,
    written_at TIMESTAMPTZ DEFAULT now()
  )
`).catch(() => {});

// ── Status ────────────────────────────────────────────────────────────────────
app.get('/api/status', async (_req, res) => {
  const nodes = await Promise.all(NODES.map(async n => {
    try {
      // Check both in parallel: patroni info + master check
      const [infoResult, masterResult] = await Promise.allSettled([
        axios.get(`http://${n.host}:${n.apiPort}/patroni`, { timeout: 2000 }),
        axios.get(`http://${n.host}:${n.apiPort}/master`,  { timeout: 1000 }),
      ]);
      if (infoResult.status === 'rejected') {
        return { name: n.name, up: false, displayRole: 'down', state: 'stopped' };
      }
      const isLeader = masterResult.status === 'fulfilled' && masterResult.value.status === 200;
      return {
        name: n.name,
        up: true,
        displayRole: isLeader ? 'primary' : 'replica',
        state: infoResult.value.data.state || '',
        lag: infoResult.value.data.replication_state || '',
      };
    } catch {
      return { name: n.name, up: false, displayRole: 'down', state: 'stopped' };
    }
  }));
  res.json(nodes);
});

// ── Recent writes ─────────────────────────────────────────────────────────────
app.get('/api/writes', async (_req, res) => {
  try {
    const r = await writePool.query('SELECT * FROM ha_test ORDER BY id DESC LIMIT 10');
    res.json({ rows: r.rows });
  } catch (e) {
    res.json({ rows: [], error: e.message });
  }
});

// ── Write test ────────────────────────────────────────────────────────────────
app.post('/api/write', async (req, res) => {
  await ensureTable();
  const count = req.body.count || 3;
  const results = [];
  for (let i = 0; i < count; i++) {
    try {
      const { rows } = await writePool.query(
        'INSERT INTO ha_test (node) SELECT inet_server_addr()::text RETURNING *'
      );
      results.push({ success: true, row: rows[0] });
    } catch (e) {
      results.push({ success: false, error: e.message });
    }
    if (i < count - 1) await sleep(300);
  }
  res.json(results);
});

// ── Read test ─────────────────────────────────────────────────────────────────
app.post('/api/reads', async (req, res) => {
  const count = req.body.count || 6;
  const results = [];
  for (let i = 0; i < count; i++) {
    try {
      const { rows } = await readPool.query('SELECT inet_server_addr()::text AS node');
      results.push({ success: true, node: rows[0].node });
    } catch (e) {
      results.push({ success: false, error: e.message });
    }
    if (i < count - 1) await sleep(200);
  }
  res.json(results);
});

// ── Helpers for Docker ────────────────────────────────────────────────────────
async function findPrimary() {
  // Check all nodes in parallel — don't wait for dead nodes to time out
  const races = NODES.map(n =>
    axios.get(`http://${n.host}:${n.apiPort}/master`, { timeout: 2000 })
      .then(r => r.status === 200 ? n.name : Promise.reject())
      .catch(() => null)
  );
  const results = await Promise.all(races);
  return results.find(name => name !== null) || null;
}

async function findContainer(nodeName) {
  const list = await docker.listContainers({ all: true });
  return list.find(c => c.Names.some(name => name.toLowerCase().includes(nodeName.toLowerCase())));
}

// ── Failover ──────────────────────────────────────────────────────────────────
app.post('/api/failover', async (_req, res) => {
  const primary = await findPrimary();
  if (!primary) return res.status(400).json({ error: 'No primary found — is the cluster running?' });
  try {
    const c = await findContainer(primary);
    if (!c) return res.status(400).json({ error: `Container for ${primary} not found` });
    // Respond immediately — docker stop can take several seconds
    res.json({ stopped: primary });
    docker.getContainer(c.Id).stop({ t: 5 }).catch(e => console.error('stop error:', e.message));
  } catch (e) {
    if (!res.headersSent) res.status(500).json({ error: e.message });
  }
});

// ── Restart all stopped nodes ─────────────────────────────────────────────────
app.post('/api/restart-all', async (_req, res) => {
  const results = [];
  for (const n of NODES) {
    try {
      const c = await findContainer(n.name);
      if (!c) { results.push({ name: n.name, action: 'not found' }); continue; }
      if (c.State === 'exited' || c.State === 'stopped') {
        res.json && null; // don't close yet
        docker.getContainer(c.Id).start().catch(() => {});
        results.push({ name: n.name, action: 'started' });
      } else {
        results.push({ name: n.name, action: 'already running' });
      }
    } catch (e) {
      results.push({ name: n.name, action: 'error', error: e.message });
    }
  }
  res.json(results);
});

// ── Restart node ──────────────────────────────────────────────────────────────
app.post('/api/restart/:node', async (req, res) => {
  try {
    const c = await findContainer(req.params.node);
    if (!c) return res.status(400).json({ error: 'Container not found' });
    res.json({ started: req.params.node });
    docker.getContainer(c.Id).start().catch(e => console.error('start error:', e.message));
  } catch (e) {
    if (!res.headersSent) res.status(500).json({ error: e.message });
  }
});

// ── SSE stream ────────────────────────────────────────────────────────────────
const clients = new Set();

app.get('/api/stream', (req, res) => {
  res.setHeader('Content-Type', 'text/event-stream');
  res.setHeader('Cache-Control', 'no-cache');
  res.setHeader('Connection', 'keep-alive');
  res.flushHeaders();
  clients.add(res);
  req.on('close', () => clients.delete(res));
});

function broadcast(event, data) {
  const msg = `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`;
  for (const c of clients) c.write(msg);
}

// ── Continuous write ──────────────────────────────────────────────────────────
let writeInterval = null;

app.post('/api/continuous-write/start', async (_req, res) => {
  if (writeInterval) return res.json({ status: 'already running' });
  await ensureTable();
  let failStreak = 0;
  writeInterval = setInterval(async () => {
    try {
      const { rows } = await writePool.query(
        'INSERT INTO ha_test (node) SELECT inet_server_addr()::text RETURNING *'
      );
      if (failStreak > 0) {
        broadcast('write', { success: true, row: rows[0], recovered: true, gap: failStreak });
        failStreak = 0;
      } else {
        broadcast('write', { success: true, row: rows[0] });
      }
    } catch (e) {
      failStreak++;
      // Only broadcast the first failure and every 3rd after that to avoid log spam
      if (failStreak === 1 || failStreak % 3 === 0) {
        broadcast('write', { success: false, error: e.message, streak: failStreak });
      }
    }
  }, 1000);
  res.json({ status: 'started' });
});

app.post('/api/continuous-write/stop', (_req, res) => {
  clearInterval(writeInterval);
  writeInterval = null;
  res.json({ status: 'stopped' });
});

app.get('/api/continuous-write/status', (_req, res) => {
  res.json({ running: writeInterval !== null });
});

app.listen(3000, () => console.log('Dashboard → http://localhost:3000'));
