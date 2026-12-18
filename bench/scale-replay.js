// A recorded Claude Code run without the model, run in a sandbox as race's agent command by bench/scale.py.
// It holds the memory the real agent held, and for each recorded turn makes one request through forkd's proxy (as the
// agent's API call did), waits out the rest of the turn's recorded model time, then does the turn's tool calls: Bash
// commands run, Read/Write/Edit act on the files. Prints one JSON line per turn and a summary.
// usage: node scale-replay.js trajectory.json
//        node scale-replay.js record OUT.jsonl COMMAND...   (runs a real agent with --output-format stream-json: each
//        output line to OUT with its arrival time in ms, then a line with the peak resident memory of the agent's
//        processes and of the whole guest)
const fs = require("node:fs");
const crypto = require("node:crypto");
const { spawn, spawnSync } = require("node:child_process");

if (process.argv[2] === "record") {
    const out = fs.openSync(process.argv[3], "w");
    const start = Date.now();
    const child = spawn(process.argv[4], process.argv.slice(5), { stdio: ["ignore", "pipe", "inherit"] });
    let peakAgent = 0, peakGuest = 0, partial = "";
    const kb = (text, key) => Number((text.match(new RegExp(`^${key}:\\s+(\\d+)`, "m")) || [0, 0])[1]);
    const descendants = (root) => {
        const parent = {};
        for (const p of fs.readdirSync("/proc").filter((d) => /^\d+$/.test(d))) {
            try { parent[p] = fs.readFileSync(`/proc/${p}/stat`, "utf8").split(") ")[1].split(" ")[1]; } catch {}
        }
        const all = new Set([String(root)]);
        for (let grew = true; grew; ) {
            grew = false;
            for (const [p, pp] of Object.entries(parent)) if (all.has(pp) && !all.has(p)) all.add(p), (grew = true);
        }
        return [...all];
    };
    const sample = setInterval(() => {
        let rss = 0;
        for (const p of descendants(child.pid)) {
            try { rss += kb(fs.readFileSync(`/proc/${p}/status`, "utf8"), "VmRSS"); } catch {}
        }
        const mem = fs.readFileSync("/proc/meminfo", "utf8");
        peakAgent = Math.max(peakAgent, rss);
        peakGuest = Math.max(peakGuest, kb(mem, "MemTotal") - kb(mem, "MemAvailable"));
    }, 250);
    child.stdout.on("data", (chunk) => {
        const lines = (partial + chunk).split("\n");
        partial = lines.pop();
        for (const line of lines) fs.writeSync(out, JSON.stringify({ t: Date.now() - start, line }) + "\n");
    });
    child.on("exit", (code) => {
        clearInterval(sample);
        fs.writeSync(out, JSON.stringify({ t: Date.now() - start, exit: code, peak_agent_kb: peakAgent, peak_guest_kb: peakGuest }) + "\n");
        process.exit(code ?? 1);
    });
    return;
}

const trajectory = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const started = Date.now();

// The agent's resident memory, filled with random bytes so the Mac's memory compressor can't shrink it: a worst case.
const held = Buffer.alloc(trajectory.rss_mb * 1024 * 1024);
for (let off = 0; off < held.length; off += 1 << 20) crypto.randomFillSync(held, off, Math.min(1 << 20, held.length - off));

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function apiCall() {
    const t = Date.now();
    try {
        const res = await fetch("https://api.anthropic.com/v1/messages", {
            method: "POST",
            headers: { "x-api-key": process.env.ANTHROPIC_API_KEY || "", "anthropic-version": "2023-06-01", "content-type": "application/json" },
            body: "{}",
        });
        await res.arrayBuffer();
        return { ms: Date.now() - t, status: res.status };
    } catch (e) {
        return { ms: Date.now() - t, status: 0, error: String(e.cause || e) };
    }
}

function tool(call) {
    const t = Date.now();
    let exit = 0;
    try {
        if (call.tool === "Bash") {
            const r = spawnSync("bash", ["-c", call.command], { stdio: "ignore", timeout: 120000 });
            exit = r.status ?? -1;
        } else if (call.tool === "Read") {
            fs.readFileSync(call.file_path);
        } else if (call.tool === "Write") {
            fs.writeFileSync(call.file_path, call.content);
        } else if (call.tool === "Edit") {
            const text = fs.readFileSync(call.file_path, "utf8");
            fs.writeFileSync(call.file_path, call.replace_all ? text.split(call.old_string).join(call.new_string) : text.replace(call.old_string, call.new_string));
        }
    } catch (e) {
        exit = -1;
    }
    return { tool: call.tool, ms: Date.now() - t, exit };
}

(async () => {
    let apiFailures = 0;
    for (const [i, turn] of trajectory.turns.entries()) {
        const api = await apiCall();
        if (api.status === 0) apiFailures++;
        await sleep(Math.max(0, turn.model_ms - api.ms));
        const tools = turn.tools.map(tool);
        console.log(JSON.stringify({ turn: i, api, tools }));
    }
    held[0] = 1; // touched at the end so the buffer stays live for the whole run
    console.log(JSON.stringify({ done: true, seconds: (Date.now() - started) / 1000, api_failures: apiFailures }));
    process.exit(apiFailures ? 3 : 0);
})();
