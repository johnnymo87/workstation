// unwired-test(workstation-k7t4): harness for test-pigeon-auth-canary.sh; same disposition as that file
import { spawn, execSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const canaryScript = path.join(__dirname, 'test-pigeon-auth-canary.sh');

function runStubServerProcess(code) {
  return new Promise((resolve, reject) => {
    const proc = spawn('node', ['-e', code], {
      stdio: ['pipe', 'pipe', 'inherit']
    });
    let output = '';
    proc.stdout.on('data', (chunk) => {
      output += chunk.toString();
      if (output.includes('READY')) {
        const match = output.match(/PIGEON:(\d+)/);
        if (match) {
          resolve({
            pigeonPort: parseInt(match[1], 10),
            kill: () => proc.kill()
          });
        }
      }
    });
    proc.on('error', reject);
    proc.on('exit', (exitCode) => {
      if (!output.includes('READY')) {
        reject(new Error(`Stub process exited prematurely with code ${exitCode}`));
      }
    });
  });
}

async function runHarness() {
  console.log("=== RUNNING PERTURBATION & PASS HARNESS FOR TEST-PIGEON-AUTH-CANARY ===");

  // --- Case 1: Perturbation - Pigeon Auth Regressed (returns 200 for anonymous GET /sessions) ---
  console.log("\n>>> CASE 1: Perturbation - Pigeon auth regressed (anonymous GET returns 200)");
  const server1Script = `
    const http = require('node:http');
    const pigeon = http.createServer((req, res) => {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: true }));
    });
    pigeon.listen(0, '127.0.0.1', () => {
      console.log(\`READY PIGEON:\${pigeon.address().port}\`);
    });
  `;
  const s1 = await runStubServerProcess(server1Script);
  try {
    const out = execSync(`PIGEON_URL=http://127.0.0.1:${s1.pigeonPort} STRICT_AUTH=1 bash "${canaryScript}"`, { encoding: 'utf-8' });
    console.log("UNEXPECTED PASS:\n" + out);
  } catch (err) {
    console.log("EXPECTED FAILURE OUTPUT (exit non-zero):\n" + err.stdout);
  } finally {
    s1.kill();
  }

  // --- Case 2: Simulated Fully-Armed Pigeon (PASS STATE) ---
  console.log("\n>>> CASE 2: Simulated fully-armed pigeon (PASS STATE)");
  const server2Script = `
    const http = require('node:http');
    const pigeon = http.createServer((req, res) => {
      if (req.url === '/health') { res.writeHead(200); res.end("OK"); }
      else { res.writeHead(401); res.end("Unauthorized"); }
    });
    pigeon.listen(0, '127.0.0.1', () => {
      console.log(\`READY PIGEON:\${pigeon.address().port}\`);
    });
  `;
  const s2 = await runStubServerProcess(server2Script);
  try {
    const out = execSync(`PIGEON_URL=http://127.0.0.1:${s2.pigeonPort} STRICT_AUTH=1 bash "${canaryScript}"`, { encoding: 'utf-8' });
    console.log("SUCCESS PASS OUTPUT:\n" + out);
  } catch (err) {
    console.log("UNEXPECTED FAILURE:\n" + err.stdout);
  } finally {
    s2.kill();
  }
}

runHarness().catch(err => {
  console.error("Harness error:", err);
  process.exit(1);
});
