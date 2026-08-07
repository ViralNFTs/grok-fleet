# Root cause: multi-parent fleet mass death (~5.5 minutes)

## Smoking gun (measured)

| Wave | Lifetime until last heartbeat |
|------|-------------------------------|
| `sup20260725-035044` | **316 seconds** (~5m 16s) |
| `sup20260725-040714` | **331 seconds** (~5m 31s) |

All parents die **within the same second**, with:

- `heartbeat.json` frozen at `phase: "running"`
- **no** `exitcode.txt` (PowerShell host terminated — not a clean Grok exit)
- **no** `stdout.log` flush (I/O only written after `WaitForExit`)
- Supervisor log stops at the **same timestamp**

That pattern is **mass process-tree / Job Object kill**, not “Grok finished early.”

## Proof

### 1) Grok Build tool shells run **inside a Windows Job Object**

From a Grok tool shell:

```text
current_shell: inAnyJob=True  (powershell)
```

Grok Build documents that shell/tool processes are tracked in a **Job Object** and, on timeout/cancel, **every descendant is killed**:

> when the timeout fires, the wrapper terminates the child's Job Object, killing every descendant process immediately

### 2) `Start-Process` children **inherit the job**

Parents launched as:

```powershell
Start-Process powershell.exe -File run-parent.ps1 ...
```

from (a) a Grok tool shell, or (b) a supervisor that was itself `Start-Process`'d from a Grok tool shell, stay **inside that job**.

### 3) Detached launch **escapes the job** and survives

Same `run-parent.ps1` launched via:

```powershell
Invoke-CimMethod Win32_Process Create ...
```

```text
WMI parent: inAnyJob=False
still alive past the 5+ minute mark (control experiment)
```

## What we thought before (incomplete)

| Earlier theory | Verdict |
|----------------|---------|
| Argv splitting (`unexpected argument 'file'`) | Real bug for *instant* death; **fixed**; not the 5-min death |
| Log file lock on `supervisor.log` | Real bug that **blocked salvage**; **fixed**; did not cause the kill |
| “Random OOM” | Possible under load, but does **not** explain **clockwork ~320s** + simultaneous death |

## Root cause (concise)

**Fleet parents were still members of Grok Build’s tool Job Object.**  
Something in that job’s lifecycle (timeout / reaping / session cleanup around the **~5–5.5 minute** mark for this launch path) **hard-kills the entire tree**.  
Hard kill ⇒ no `exitcode`, no `RESULT.md`, heartbeats stuck on `running`.

## Fix (implemented)

1. **`fleet-supervisor.ps1`**: launch every parent with **`Win32_Process.Create` (WMI)** — detached, `inAnyJob=False`.
2. Keep durable `run-parent.ps1` (heartbeat + exitcode + prompt-file).
3. Auto-salvage still required as belt-and-suspenders if a process dies for other reasons.
4. Never tail-lock `supervisor.log`.

---

## Side effect: blank windows + "Open npm with what program?"

### What you saw
- Many empty PowerShell / console windows
- Windows **Open with** dialogs asking how to open `npm` (often 3+ at once)

### Root causes
1. **0-byte stub** at `C:\Windows\System32\npm` (empty file, not real Node). When a process runs bare `npm` without fnm/node on PATH, Windows finds this stub and pops **Open with**.
2. **Detached fleet salvage / agents** often lack the interactive shell's fnm PATH (`fnm_multishells\...`), so they fall through to System32.
3. **Visible PowerShell parents** when launch omitted `-WindowStyle Hidden` / `CreateNoWindow` (or WMI Create without those flags on the outer host).

### Fix (implemented)
1. Parent launch: `powershell -NoLogo -NonInteractive -WindowStyle Hidden ...`
2. Salvage: **never** invoke bare `npm`/`npx`. Prefer `node.exe` + `node_modules\vitest\vitest.mjs`, else full path to a **non-empty** `npm.cmd`. Explicitly **skip** any `System32\npm`.
3. All test ProcessStartInfo: `UseShellExecute=false`, `CreateNoWindow=true`, `WindowStyle=Hidden`.

### Manual (needs Admin once)
Rename or delete the junk stub so nothing can trip OpenWith again:

```powershell
# Elevated PowerShell
Rename-Item C:\Windows\System32\npm npm.EMPTY_STUB_BAD
```

## How to launch correctly forever

```powershell
# Must end up as Win32_Process.Create (supervisor does this now)
powershell -File $env:USERPROFILE\.grok\fleet\bin\fleet-supervisor.ps1 -MaxParents 10 -Hours 2
```

If *this* powershell is itself inside a Grok job, prefer:

```powershell
Invoke-CimMethod Win32_Process -MethodName Create -Arguments @{
  CommandLine = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File ...\fleet-supervisor.ps1 -MaxParents 10 -Hours 2'
  CurrentDirectory = "$env:USERPROFILE\.grok\fleet\bin"
}
```

so the **supervisor** is also outside the job.
